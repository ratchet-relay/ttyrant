#!/bin/sh
# Writes the Sparkle update feed for one release disk image, next to it in dist/:
# dist/appcast-silicon.xml or dist/appcast-intel.xml, with one item, this release.
# The app reads the feed of its chip from the latest release (see Updater.swift), so each
# release attaches both feeds.
#
#   Tools/appcast.sh dist/TTYrant-0.1.1-silicon.dmg v0.1.1 [notes.md]
#
# Signs the image with the Sparkle key: from TTYRANT_SPARKLE_KEY (CI gives the private key
# itself) or else from the login keychain, account ttyrant (made by generate_keys
# --account ttyrant). The notes, Markdown, are what Sparkle shows above the Install button.
set -eu

cd "$(dirname "$0")/.."
dmg=$1
tag=$2
notes=${3:-}
version=${tag#v}
case "$dmg" in
*-silicon.dmg) chip=silicon ;;
*-intel.dmg) chip=intel ;;
*) echo "$dmg is not a -silicon or -intel disk image." >&2; exit 2 ;;
esac

# Sparkle's own tool, from the package build left behind.
sign_update=$(find .build -path '*/artifacts/sparkle/Sparkle/bin/sign_update' -type f | head -1)
[ -n "$sign_update" ] || { echo "No sign_update under .build: build the app first." >&2; exit 1; }
if [ -n "${TTYRANT_SPARKLE_KEY:-}" ]; then
    signature=$(printf '%s' "$TTYRANT_SPARKLE_KEY" | "$sign_update" --ed-key-file - "$dmg")
else
    signature=$("$sign_update" --account ttyrant "$dmg")
fi
# sign_update prints: sparkle:edSignature="..." length="..."
case "$signature" in
*sparkle:edSignature=*length=*) ;;
*) echo "sign_update gave no signature: $signature" >&2; exit 1 ;;
esac

# An Apple silicon image is never offered to an Intel Mac, whatever feed it reads.
requirement=
[ "$chip" = silicon ] && requirement='
      <sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>'
description=
if [ -n "$notes" ] && [ -s "$notes" ]; then
    # Inside CDATA only "]]>" needs breaking up.
    text=$(sed 's/]]>/]]]]><![CDATA[>/g' "$notes")
    description="
      <description sparkle:format=\"markdown\"><![CDATA[$text]]></description>"
fi

url=https://github.com/ratchet-relay/ttyrant/releases/download/$tag/$(basename "$dmg")
out=dist/appcast-$chip.xml
cat > "$out" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>TTYrant</title>
    <item>
      <title>TTYrant $version</title>
      <link>https://github.com/ratchet-relay/ttyrant/releases/tag/$tag</link>
      <sparkle:version>$version</sparkle:version>
      <sparkle:shortVersionString>$version</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>$requirement
      <sparkle:fullReleaseNotesLink>https://github.com/ratchet-relay/ttyrant/releases</sparkle:fullReleaseNotesLink>
      <pubDate>$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')</pubDate>$description
      <enclosure url="$url" type="application/octet-stream" $signature/>
    </item>
  </channel>
</rss>
XML
xmllint --noout "$out"
echo "Ready: $out"
