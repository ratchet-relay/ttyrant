#!/bin/sh
# Builds the Release app for Apple silicon and Intel, signs it with a Developer ID, has Apple
# notarize it and staples the ticket to it, leaving dist/TTYrant-<version>.zip: an app that
# opens on any Mac without a Gatekeeper warning.
#
# Needs, once per Mac:
# - a "Developer ID Application" certificate, with its private key, in the login keychain
#   (Xcode > Settings > Accounts > Manage Certificates > + > Developer ID Application);
# - notarytool credentials saved in the keychain under a profile, by default ttyrant-notary,
#   from an App Store Connect API key (Users and Access > Integrations > Team Keys):
#     xcrun notarytool store-credentials ttyrant-notary \
#       --key AuthKey_KEYID.p8 --key-id KEYID --issuer ISSUER-UUID
#   TTYRANT_NOTARY_PROFILE names another profile.
set -eu

cd "$(dirname "$0")/.."
profile=${TTYRANT_NOTARY_PROFILE:-ttyrant-notary}
derived=.build/release
app=$derived/Build/Products/Release/TTYrant.app

identity=$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application: .*\)"$/\1/p' | head -1)
if [ -z "$identity" ]; then
    echo "No Developer ID Application certificate in the keychain." >&2
    exit 1
fi
team=$(printf '%s\n' "$identity" | sed -n 's/.*(\([A-Z0-9]*\))$/\1/p')
echo "Signing as $identity"

rm -rf "$derived"
xcodebuild -project TTYrant.xcodeproj -scheme TTYrant -configuration Release \
    -destination 'generic/platform=macOS' -derivedDataPath "$derived" \
    CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="$identity" DEVELOPMENT_TEAM="$team" \
    CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO OTHER_CODE_SIGN_FLAGS=--timestamp -quiet build
[ -d "$app" ] || { echo "No build at $app" >&2; exit 1; }

archs=$(lipo -archs "$app/Contents/MacOS/TTYrant")
case "$archs" in
*arm64*x86_64* | *x86_64*arm64*) ;;
*) echo "The app is built for $archs only, not Apple silicon and Intel." >&2; exit 1 ;;
esac
codesign --verify --strict --deep "$app"
codesign -dv "$app" 2>&1 | grep -q 'flags=.*runtime' || { echo "The hardened runtime is off." >&2; exit 1; }
# Xcode adds get-task-allow, which lets a debugger attach, when it signs in a build; Apple
# refuses to notarize an app that has it. Caught here rather than after the upload.
if codesign -d --entitlements - "$app" 2>/dev/null | grep -q get-task-allow; then
    echo "The app has the get-task-allow entitlement, which notarization refuses." >&2
    exit 1
fi

version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")
mkdir -p dist
zip=dist/TTYrant-$version.zip
rm -f "$zip"
ditto -c -k --keepParent "$app" "$zip"

echo "Sending it to Apple to notarize; this takes a few minutes."
result=$(xcrun notarytool submit "$zip" --keychain-profile "$profile" --wait --output-format json)
status=$(printf '%s' "$result" | plutil -extract status raw -o - -)
if [ "$status" != Accepted ]; then
    id=$(printf '%s' "$result" | plutil -extract id raw -o - -)
    echo "Notarization: $status. Apple's log:" >&2
    xcrun notarytool log "$id" --keychain-profile "$profile" >&2 || true
    exit 1
fi

# The ticket goes into the app, so it opens offline too; the zip is made again around it.
xcrun stapler staple "$app"
rm -f "$zip"
ditto -c -k --keepParent "$app" "$zip"
spctl --assess --type execute --verbose "$app"
echo "Ready: $zip"
