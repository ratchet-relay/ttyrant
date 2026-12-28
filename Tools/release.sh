#!/bin/sh
# Builds the Release app, signs it with a Developer ID, has Apple notarize it and staples the
# ticket to it, leaving a disk image in dist/ whose app opens without a Gatekeeper warning.
#
#   Tools/release.sh            one app for Apple silicon and Intel: TTYrant-<version>.dmg
#   Tools/release.sh silicon    Apple silicon only: TTYrant-<version>-silicon.dmg
#   Tools/release.sh intel      Intel only: TTYrant-<version>-intel.dmg
#
# Needs, once per Mac:
# - a "Developer ID Application" certificate, with its private key, in the login keychain
#   (Xcode > Settings > Accounts > Manage Certificates > + > Developer ID Application);
# - notarytool credentials saved in the keychain under a profile, by default ttyrant-notary,
#   from an App Store Connect API key (Users and Access > Integrations > Team Keys):
#     xcrun notarytool store-credentials ttyrant-notary \
#       --key AuthKey_KEYID.p8 --key-id KEYID --issuer ISSUER-UUID
#   TTYRANT_NOTARY_PROFILE names another profile. CI gives the key itself instead:
#   TTYRANT_NOTARY_KEY (the .p8's path), TTYRANT_NOTARY_KEY_ID and TTYRANT_NOTARY_ISSUER.
#
# TTYRANT_VERSION (X.Y.Z) is the version to build; CI sets it from the tag. Without it the
# build takes the project's MARKETING_VERSION, 0.0.0, which marks a build that is not a release.
#
# TTYRANT_GITHUB_CLIENT_SECRET is the client secret of TTYrant's OAuth app on GitHub, which
# signing in to GitHub needs. A release is not built without it; another build cannot sign in.
set -eu

cd "$(dirname "$0")/.."
chip=${1:-universal}
case "$chip" in
universal) archs="arm64 x86_64"; suffix= ;;
silicon) archs=arm64; suffix=-silicon ;;
intel) archs=x86_64; suffix=-intel ;;
*) echo "usage: $0 [silicon | intel]" >&2; exit 2 ;;
esac
if [ -n "${TTYRANT_NOTARY_KEY:-}" ]; then
    set -- --key "$TTYRANT_NOTARY_KEY" --key-id "${TTYRANT_NOTARY_KEY_ID:?}" --issuer "${TTYRANT_NOTARY_ISSUER:?}"
else
    set -- --keychain-profile "${TTYRANT_NOTARY_PROFILE:-ttyrant-notary}"
fi
if [ -z "${TTYRANT_GITHUB_CLIENT_SECRET:-}" ]; then
    [ -z "${TTYRANT_VERSION:-}" ] || { echo "TTYRANT_GITHUB_CLIENT_SECRET is not set." >&2; exit 1; }
    echo "Without TTYRANT_GITHUB_CLIENT_SECRET, this build cannot sign in to GitHub." >&2
fi
# Out of the environment, so that only what writes it into the app is given it: a build can
# print its settings, and takes them from the environment too.
github_secret=${TTYRANT_GITHUB_CLIENT_SECRET:-}
unset TTYRANT_GITHUB_CLIENT_SECRET
derived=.build/release-$chip
app=$derived/Build/Products/Release/TTYrant.app

# CI keeps the certificate in a keychain of its own, named here.
keychain=${TTYRANT_KEYCHAIN:-}
identity=$(security find-identity -v -p codesigning ${keychain:+"$keychain"} | sed -n 's/.*"\(Developer ID Application: .*\)"$/\1/p' | head -1)
if [ -z "$identity" ]; then
    echo "No Developer ID Application certificate in the keychain." >&2
    exit 1
fi
team=$(printf '%s\n' "$identity" | sed -n 's/.*(\([A-Z0-9]*\))$/\1/p')
echo "Signing as $identity"

rm -rf "$derived"
xcodebuild -project TTYrant.xcodeproj -scheme TTYrant -configuration Release \
    -destination 'generic/platform=macOS' -derivedDataPath "$derived" ARCHS="$archs" ONLY_ACTIVE_ARCH=NO \
    CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="$identity" DEVELOPMENT_TEAM="$team" \
    CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO OTHER_CODE_SIGN_FLAGS="--timestamp${keychain:+ --keychain $keychain}" \
    ${TTYRANT_VERSION:+MARKETING_VERSION="$TTYRANT_VERSION"} -quiet build
[ -d "$app" ] || { echo "No build at $app" >&2; exit 1; }
if [ -n "${TTYRANT_VERSION:-}" ]; then
    for key in CFBundleShortVersionString CFBundleVersion; do
        built=$(/usr/libexec/PlistBuddy -c "Print :$key" "$app/Contents/Info.plist")
        [ "$built" = "$TTYRANT_VERSION" ] ||
            { echo "The app's $key is $built, not $TTYRANT_VERSION." >&2; exit 1; }
    done
fi
# Before the last signing, which covers it.
[ -z "$github_secret" ] || TTYRANT_GITHUB_CLIENT_SECRET="$github_secret" Tools/write-github-client.sh "$app"
Tools/sign-sparkle.sh "$app" "$identity" "$keychain"
if [ -n "$github_secret" ]; then
    client=$app/Contents/Resources/Plugins/github/client.json
    [ "$(plutil -extract secret raw -o - "$client" 2>/dev/null)" = "$github_secret" ] ||
        { echo "The app does not have the client secret for GitHub it was given." >&2; exit 1; }
fi

# lipo checks one architecture a call.
for one in $archs; do
    lipo "$app/Contents/MacOS/TTYrant" -verify_arch "$one" ||
        { echo "The app is built for $(lipo -archs "$app/Contents/MacOS/TTYrant"), not $archs." >&2; exit 1; }
done
[ "$(lipo -archs "$app/Contents/MacOS/TTYrant" | wc -w)" -eq "$(echo $archs | wc -w)" ] ||
    { echo "The app has more than $archs in it." >&2; exit 1; }
codesign --verify --strict --deep "$app"
# shellcheck disable=SC2086 # One word an architecture.
Tools/check-plugins.sh "$app" $archs
codesign -dv "$app" 2>&1 | grep -q 'flags=.*runtime' || { echo "The hardened runtime is off." >&2; exit 1; }
# Xcode adds get-task-allow, which lets a debugger attach, when it signs in a build; Apple
# refuses to notarize an app that has it. Caught here rather than after the upload.
if codesign -d --entitlements - "$app" 2>/dev/null | grep -q get-task-allow; then
    echo "The app has the get-task-allow entitlement, which notarization refuses." >&2
    exit 1
fi

version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")
mkdir -p dist
dmg=dist/TTYrant-$version$suffix.dmg
rm -f "$dmg"

# The disk image holds the app and a link to /Applications in a window of its own design
# (Tools/make-dmg.sh), and is signed too.
Tools/make-dmg.sh "$app" "$dmg" "TTYrant $version"
codesign --sign "$identity" --timestamp ${keychain:+--keychain "$keychain"} "$dmg"

# Notarizing the disk image notarizes the app in it as well.
echo "Sending it to Apple to notarize; this takes a few minutes."
result=$(xcrun notarytool submit "$dmg" "$@" --wait --output-format json)
status=$(printf '%s' "$result" | plutil -extract status raw -o - -)
if [ "$status" != Accepted ]; then
    id=$(printf '%s' "$result" | plutil -extract id raw -o - -)
    echo "Notarization: $status. Apple's log:" >&2
    xcrun notarytool log "$id" "$@" >&2 || true
    exit 1
fi

# The ticket goes into the disk image, so it opens offline too.
xcrun stapler staple "$dmg"
spctl --assess --type open --context context:primary-signature --verbose "$dmg"
echo "Ready: $dmg"
