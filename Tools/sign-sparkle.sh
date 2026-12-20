#!/bin/sh
# Signs Sparkle's helpers in a built app with the Developer ID, then the app again.
# Xcode signs Sparkle.framework when it copies it in but leaves the helpers inside it
# (Autoupdate, Updater.app and the two XPC services) with Sparkle's ad hoc signature,
# which notarization refuses. Inside out: each seal covers the code in it.
#
#   Tools/sign-sparkle.sh <app> <identity> [keychain]
set -eu

app=$1
identity=$2
keychain=${3:-}
sparkle=$app/Contents/Frameworks/Sparkle.framework
[ -d "$sparkle" ] || { echo "No Sparkle.framework in $app" >&2; exit 1; }

sign() {
    codesign --force --sign "$identity" --options runtime --timestamp ${keychain:+--keychain "$keychain"} "$@"
}
sign "$sparkle/Versions/B/XPCServices/Installer.xpc"
sign --preserve-metadata=entitlements "$sparkle/Versions/B/XPCServices/Downloader.xpc"
sign "$sparkle/Versions/B/Autoupdate"
sign "$sparkle/Versions/B/Updater.app"
sign "$sparkle"
# The app has no entitlements of its own to keep (release.sh checks get-task-allow is absent).
sign "$app"
