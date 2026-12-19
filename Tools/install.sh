#!/bin/sh
# Builds the Release app and installs it over /Applications/TTYrant.app.
# Quit TTYrant first: run this from another terminal, not from one of its panes.
set -eu

cd "$(dirname "$0")/.."
app=/Applications/TTYrant.app
built=.build/xcode/Build/Products/Release/TTYrant.app

if pgrep -x TTYrant >/dev/null; then
    echo "TTYrant is running. Quit it (cmd+Q) and run this again." >&2
    exit 1
fi

xcodebuild -project TTYrant.xcodeproj -scheme TTYrant -configuration Release \
    -derivedDataPath .build/xcode build | grep -E "error:|warning: unable|BUILD" || true
[ -d "$built" ] || { echo "No build at $built" >&2; exit 1; }

rm -rf "$app"
cp -R "$built" "$app"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$app"
open "$app"
