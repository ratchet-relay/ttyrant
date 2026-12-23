#!/bin/sh
# Builds the Release app and installs it over /Applications/TTYrant.app.
# Quit TTYrant first: run this from another terminal, not from one of its panes.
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

# The generic destination builds for Apple silicon and Intel; without it, only for this Mac.
xcodebuild -project TTYrant.xcodeproj -scheme TTYrant -configuration Release \
    -destination 'generic/platform=macOS' -derivedDataPath .build/xcode "$@" build \
    | grep -E "error:|warning: unable|BUILD" || true
[ -d "$built" ] || { echo "No build at $built" >&2; exit 1; }
if [ -n "$identity" ]; then Tools/sign-sparkle.sh "$built" "$identity"; fi

rm -rf "$app"
cp -R "$built" "$app"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$app"
open "$app"
