#!/bin/sh
# Draws the app icon's artwork into App/AppIcon.icon, which Xcode builds the icon from, and
# the pictures made from that icon. To change the background, edit the file in Icon Composer
# or its icon.json, and run this again. Needs Xcode 26 or later.
set -e
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
swift Tools/draw-icon.swift App/AppIcon.icon/Assets/artwork.png

# A build with no bundle sets its own Dock icon, and nothing shapes that one: it carries the
# rounded picture that Xcode makes for macOS 15.
resources=$work/Icon.bundle/Contents/Resources
mkdir -p "$resources"
xcrun actool "$PWD/App/AppIcon.icon" --compile "$resources" --app-icon AppIcon --platform macosx \
    --minimum-deployment-target 15.0 --output-partial-info-plist "$work/info.plist" >/dev/null
# Without an Info.plist the bundle's Assets.car, which has the large sizes, is not read.
plutil -create xml1 "$work/Icon.bundle/Contents/Info.plist"
plutil -insert CFBundleIdentifier -string com.ttyrant.icon "$work/Icon.bundle/Contents/Info.plist"
cat >"$work/extract.swift" <<'SWIFT'
import AppKit
let icon = Bundle(path: CommandLine.arguments[1])!.image(forResource: "AppIcon")!
let picture = icon.representations.first { $0.pixelsWide == 512 }!
let image = picture.cgImage(forProposedRect: nil, context: nil, hints: nil)!
try! NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!
    .write(to: URL(fileURLWithPath: CommandLine.arguments[2]))
SWIFT
swift "$work/extract.swift" "$work/Icon.bundle" Sources/TTYrantUI/Resources/AppIcon.png

swift Tools/draw-plugin-logo.swift Plugins/github/mark.svg Plugins/github/logo.png
swift Tools/draw-plugin-logo.swift Plugins/jira/mark.svg Plugins/jira/logo.png 1868db
