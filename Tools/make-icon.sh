#!/bin/sh
# Draws the app icon and writes every size the asset catalog wants.
set -e
cd "$(dirname "$0")/.."
set_dir=App/Assets.xcassets/AppIcon.appiconset
master=$(mktemp -d)/icon.png
swift Tools/draw-icon.swift "$master"
for size in 16 32 128 256 512; do
    sips -z $size $size "$master" --out "$set_dir/icon_${size}.png" >/dev/null
    double=$((size * 2))
    sips -z $double $double "$master" --out "$set_dir/icon_${size}@2x.png" >/dev/null
done
# The copy the app shows in the Dock while it runs, whatever build it is.
sips -z 512 512 "$master" --out Sources/TTYrantUI/Resources/AppIcon.png >/dev/null
