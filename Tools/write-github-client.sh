#!/bin/sh
# Writes client.json, with the client secret of TTYrant's OAuth app on GitHub, into the folder
# of the GitHub plugin in a built app. The app has to be signed after this: its signature
# covers the file, and the plugins are not started when it does not fit.
#
#   TTYRANT_GITHUB_CLIENT_SECRET=... Tools/write-github-client.sh <app>
#
# This does not hide the secret: anybody with the app can read it. PKCE protects a sign-in.
# The secret is still kept out of the source and out of what a build prints.
set -eu

folder=$1/Contents/Resources/Plugins/github
[ -d "$folder" ] || { echo "No GitHub plugin at $folder" >&2; exit 1; }
case "${TTYRANT_GITHUB_CLIENT_SECRET:?is not set}" in
*[!A-Za-z0-9_-]*)
    echo "TTYRANT_GITHUB_CLIENT_SECRET has a character other than letters, digits, _ and -." >&2
    exit 1
    ;;
esac
# Whoever uses the Mac has to be able to read it, whatever the umask here.
umask 022
printf '{"secret": "%s"}\n' "$TTYRANT_GITHUB_CLIENT_SECRET" > "$folder/client.json"
