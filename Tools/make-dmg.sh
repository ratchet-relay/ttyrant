#!/bin/sh
# Makes the release disk image of a built app: the app and a link to /Applications in a
# dark window with an arrow between them, and the app's icon as the volume's.
#
#   Tools/make-dmg.sh <TTYrant.app> <out.dmg> <volume name>
#
# Needs python3 (3.11 or later); installs dmgbuild by hash into .build/dmg-tools once.
set -eu

app=$1
out=$2
volume=$3
cd "$(dirname "$0")/.."

tools=.build/dmg-tools
if [ ! -x "$tools/bin/dmgbuild" ]; then
    python3 -m venv "$tools"
    "$tools/bin/pip" install --quiet --disable-pip-version-check --require-hashes --only-binary :all: --no-deps \
        -r Tools/dmg-requirements.txt
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
swift Tools/draw-dmg-background.swift "$work/background.png" 1
swift Tools/draw-dmg-background.swift "$work/background@2x.png" 2
# One TIFF with both sizes: Finder picks the 2x one on a Retina screen.
tiffutil -cathidpicheck "$work/background.png" "$work/background@2x.png" -out "$work/background.tiff" 2>/dev/null

# No macOS shapes a volume's icon, so it has the rounded one with the frame.
swift Tools/draw-icon.swift "$work/volume.png" --framed
mkdir "$work/volume.iconset"
for size in 16 32 128 256 512; do
    double=$((size * 2))
    sips -z $size $size "$work/volume.png" --out "$work/volume.iconset/icon_${size}x${size}.png" >/dev/null
    sips -z $double $double "$work/volume.png" --out "$work/volume.iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns -o "$work/volume.icns" "$work/volume.iconset"

rm -f "$out"
"$tools/bin/dmgbuild" -s Tools/dmg-settings.py \
    -D app="$app" -D background="$work/background.tiff" -D volume_icon="$work/volume.icns" \
    "$volume" "$out"
