#!/bin/sh
# Draws the app icon and writes every size the asset catalog wants, and the icon of macOS 15.
set -e
cd "$(dirname "$0")/.."
set_dir=App/Assets.xcassets/AppIcon.appiconset
work=$(mktemp -d)
# The app's icon fills its square; the system gives it the shape.
master=$work/icon.png
swift Tools/draw-icon.swift "$master" --full-bleed
for size in 16 32 128 256 512; do
    sips -z $size $size "$master" --out "$set_dir/icon_${size}.png" >/dev/null
    double=$((size * 2))
    sips -z $double $double "$master" --out "$set_dir/icon_${size}@2x.png" >/dev/null
done
# macOS 15 does not shape an icon, so it has a file of its own, rounded and with a white frame.
# Support/Info.plist says which system takes which.
swift Tools/draw-icon.swift "$work/framed.png" --framed
mkdir "$work/framed.iconset"
for size in 16 32 128 256 512; do
    double=$((size * 2))
    sips -z $size $size "$work/framed.png" --out "$work/framed.iconset/icon_${size}x${size}.png" >/dev/null
    sips -z $double $double "$work/framed.png" --out "$work/framed.iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns -o App/AppIconFramed.icns "$work/framed.iconset"
# A build with no bundle sets its own Dock icon, and nothing shapes that
# one: it is drawn with the rounded body.
swift Tools/draw-icon.swift "$work/shaped.png"
sips -z 512 512 "$work/shaped.png" --out Sources/TTYrantUI/Resources/AppIcon.png >/dev/null
