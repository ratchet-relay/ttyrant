#!/bin/sh
# Draws the app icon and writes App/Assets.car, the asset catalog that the app ships. It is in the
# repository because Xcode cannot build it: Tools/merge-icon-catalogs.m says why.
set -e
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

compile() { # source, folder for the result, oldest macOS
    mkdir "$2"
    xcrun actool "$1" --compile "$2" --app-icon AppIcon --platform macosx --minimum-deployment-target "$3" \
        --output-partial-info-plist "$2/partial.plist" >/dev/null
}

# macOS 26 and later: the icon fills its square, and the system gives it the shape. The white
# frame follows that shape.
cp -R Tools/AppIcon.icon "$work/AppIcon.icon"
mkdir "$work/AppIcon.icon/Assets"
swift Tools/draw-icon.swift "$work/AppIcon.icon/Assets/artwork.png" --full-bleed
compile "$work/AppIcon.icon" "$work/layered" 26.0

# macOS 15 does not shape an icon, so it has one of its own, rounded and with the same frame.
swift Tools/draw-icon.swift "$work/framed.png" --framed
set_dir=$work/Framed.xcassets/AppIcon.appiconset
mkdir -p "$set_dir" "$work/framed.iconset"
images=
for size in 16 32 128 256 512; do
    for scale in 1 2; do
        pixels=$((size * scale))
        name=icon_${size}x${size}
        [ $scale = 1 ] || name=$name@2x
        sips -z $pixels $pixels "$work/framed.png" --out "$work/framed.iconset/$name.png" >/dev/null
        cp "$work/framed.iconset/$name.png" "$set_dir/"
        images="$images${images:+,}{\"idiom\":\"mac\",\"size\":\"${size}x${size}\",\"scale\":\"${scale}x\",\"filename\":\"$name.png\"}"
    done
done
info='"info":{"author":"xcode","version":1}'
echo "{\"images\":[$images],$info}" > "$set_dir/Contents.json"
echo "{$info}" > "$work/Framed.xcassets/Contents.json"
compile "$work/Framed.xcassets" "$work/framed" 15.0

clang -fobjc-arc -framework Foundation Tools/merge-icon-catalogs.m -o "$work/merge"
"$work/merge" "$work/layered/Assets.car" "$work/framed/Assets.car" App/Assets.car
# For whatever reads the icon file and not the catalog.
iconutil -c icns -o App/AppIconFramed.icns "$work/framed.iconset"

# A build with no bundle sets its own Dock icon, and nothing shapes that
# one: it is drawn with the rounded body.
swift Tools/draw-icon.swift "$work/shaped.png"
sips -z 512 512 "$work/shaped.png" --out Sources/TTYrantUI/Resources/AppIcon.png >/dev/null
