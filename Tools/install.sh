#!/bin/sh
# Builds the Release app and installs it over /Applications/TTYrant.app.
# Quit TTYrant first: run this from another terminal, not from one of its panes.
#
# With TTYRANT_GITHUB_CLIENT_SECRET set (see Tools/release.sh) and a Developer ID, the app can
# sign in to GitHub.
set -eu

cd "$(dirname "$0")/.."
app=/Applications/TTYrant.app
built=.build/xcode/Build/Products/Release/TTYrant.app

# ps, not pgrep: pgrep leaves out its own ancestors, so it misses the app
# when this runs in one of its panes.
if ps -axo comm | grep -qx "$app/Contents/MacOS/TTYrant"; then
    echo "TTYrant is running. Quit it (cmd+Q) and run this again." >&2
    exit 1
fi

# Signed with the Developer ID when there is one, so the Keychain knows the app from one
# build to the next and stops asking for its passwords after each install. Not notarized:
# that is Tools/release.sh, for a copy to give to someone else.
identity=$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application: .*\)"$/\1/p' | head -1)
# Without one the app and Sparkle are signed ad hoc and have no team, and under the hardened
# runtime the app would refuse to load Sparkle and crash at launch, so it is built without it.
set -- CODE_SIGN_IDENTITY=- ENABLE_HARDENED_RUNTIME=NO
if [ -n "$identity" ]; then
    set -- CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="$identity" \
        DEVELOPMENT_TEAM="$(printf '%s\n' "$identity" | sed -n 's/.*(\([A-Z0-9]*\))$/\1/p')"
fi

# Out of the environment, as in Tools/release.sh.
github_secret=${TTYRANT_GITHUB_CLIENT_SECRET:-}
unset TTYRANT_GITHUB_CLIENT_SECRET
if [ -z "$github_secret" ]; then
    echo "Without TTYRANT_GITHUB_CLIENT_SECRET, this build cannot sign in to GitHub." >&2
elif [ -z "$identity" ]; then
    echo "Without a Developer ID, this build cannot sign in to GitHub." >&2
fi

# X.Y.999, from the latest vX.Y.0 tag this commit has: above that version and its patches,
# which the updater would otherwise offer though they are behind main, and below the next
# minor version, which it still offers. Without a tag the build keeps the project's 0.0.0.
if tag=$(git describe --tags --abbrev=0 --match 'v[0-9]*.[0-9]*.0' 2>/dev/null); then
    version=${tag#v}
    version=${version%.0}.999
    set -- "$@" MARKETING_VERSION="$version"
    echo "Building $version"
else
    echo "No vX.Y.0 tag here (git fetch --tags), so the updater will offer the latest release." >&2
fi

# The build leaves what an earlier run wrote here, and this one may have no secret, or another.
rm -f "$built/Contents/Resources/Plugins/github/client.json"

# Not piped into anything: sh would take the pipe's status for the build's, and a failed build
# would install the app that an earlier run left here.
# The generic destination builds for Apple silicon and Intel; without it, only for this Mac.
xcodebuild -project TTYrant.xcodeproj -scheme TTYrant -configuration Release \
    -destination 'generic/platform=macOS' -derivedDataPath .build/xcode "$@" -quiet build
[ -d "$built" ] || { echo "No build at $built" >&2; exit 1; }
if [ -n "$identity" ]; then
    # Before the last signing, which covers it.
    [ -z "$github_secret" ] || TTYRANT_GITHUB_CLIENT_SECRET="$github_secret" Tools/write-github-client.sh "$built"
    Tools/sign-sparkle.sh "$built" "$identity"
fi

rm -rf "$app"
cp -R "$built" "$app"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$app"
open "$app"
