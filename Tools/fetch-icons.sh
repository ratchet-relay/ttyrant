#!/bin/sh
# Puts the icons Sources/TTYrantUI/Icon.swift names in
# Sources/TTYrantUI/Resources/Icons: unmodified SVGs from Iconaut, in each size
# the app uses, and the set's license in Vendor/iconaut. The result is
# committed, so this runs only after adding an icon there or to move to a newer
# set: change the version and its commit below, run it, commit what changed.
#
# usage: Tools/fetch-icons.sh
set -eu

version=2.8.0
# What the tag v$version points to. A commit names its content, a tag does not.
commit=b497fd74a2a6e89b976ba545a16552cef8a978ac
source="https://raw.githubusercontent.com/iconaut-design/icons/$commit"

root=$(cd "$(dirname "$0")/.." && pwd)
names="$root/Sources/TTYrantUI/Icon.swift"
out="$root/Sources/TTYrantUI/Resources/Icons"
vendor="$root/Vendor/iconaut"
work=$(mktemp -d "${TMPDIR:-/tmp}/ttyrant-icons.XXXXXX")
trap 'rm -rf "$work"' EXIT

mkdir "$work/out"
printf 'url = "%s/LICENSE"\noutput = "%s/LICENSE"\n' "$source" "$work" > "$work/list"
# "category/name/style" is category/name/size/style.svg there, in each of
# Icon.grids; "category/name/size/style" is that one drawing.
for icon in $(sed -n 's/^    case .* = "\([a-z0-9-]*\/[a-z0-9\/-]*\/[a-z]*\)"$/\1/p' "$names" | sort -u); do
    path=${icon%/*}
    style=${icon##*/}
    grids="16 20"
    case $path in
        */*/*) grids=${path##*/} path=${path%/*} ;;
    esac
    for grid in $grids; do
        printf 'url = "%s/icons/%s/%s/%s.svg"\noutput = "%s/out/%s_%s_%s.svg"\n' \
            "$source" "$path" "$grid" "$style" "$work" "${path##*/}" "$grid" "$style" >> "$work/list"
    done
done
curl --fail-early --fail --silent --show-error --location --retry 3 \
    --parallel --parallel-max 8 --config "$work/list"

rm -rf "$out"
mv "$work/out" "$out"
mkdir -p "$vendor"
cp "$work/LICENSE" "$vendor/LICENSE"
cp "$work/LICENSE" "$root/Sources/TTYrantUI/Resources/License-Iconaut.txt"
cat > "$vendor/VERSIONS" <<END
Fetched by Tools/fetch-icons.sh. Do not edit by hand.
Iconaut $version, commit $commit
END
echo "$(ls "$out" | wc -l | tr -d ' ') drawings in $out"
