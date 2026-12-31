#!/bin/bash
# Writes, as Markdown on standard output, what failed in a CI run: each failed job, the
# steps it failed at and the lines of its log that say why. CI puts it on a pull request that
# the merge queue took out, where GitHub itself says only that a check failed.
#
#   GH_TOKEN=$(gh auth token) Tools/ci-report.sh ratchet-relay/ttyrant 51170772233
#
# The jobs' logs can be read while the run is still going, once each job is done.
set -euo pipefail

repo=$1
run=$2
limit=20

# The log of a job without its times and colors. Not through `gh api`, which refuses to
# print a log with colors in it. Tried again, as a job just done may have no log yet.
log() {
    curl -fsSL --retry 3 --retry-all-errors -H "Authorization: Bearer $GH_TOKEN" \
        "https://api.github.com/repos/$repo/actions/jobs/$1/logs" |
        LC_ALL=C sed -E $'s/\x1b\\[[0-9;]*[A-Za-z]//g; s/\r$//; s/^\xef\xbb\xbf//; s/^[0-9T:.-]+Z //'
}

echo "The merge queue took this pull request out: [CI failed](https://github.com/$repo/actions/runs/$run)."
echo
echo "If the failure has nothing to do with the change, add it to the queue again."

gh api --paginate "repos/$repo/actions/runs/$run/jobs?per_page=100" --jq '
    .jobs[] | select(.conclusion | IN("failure", "cancelled", "timed_out"))
    # These two only say that one of the others failed.
    | select(.name | IN("test", "app") | not)
    | [.id, .name, .conclusion, .html_url,
       ([.steps[]? | select(.conclusion | IN("failure", "cancelled", "timed_out")) | .name] | join(", "))]
    | join("\u001f")' |
    while IFS=$'\x1f' read -r id name conclusion url steps; do
        echo
        echo "### [$name]($url): ${conclusion/cancelled/canceled}${steps:+ at \"$steps\"}"
        echo
        if ! text=$(log "$id") || [ -z "$text" ]; then
            echo "It has no log: it may never have been given a machine."
            continue
        fi
        # A failed test is named again as it ends, and so are its suite and the run. The
        # lines under it repeat its comments, and the first ones of all say what ran it.
        why=$(grep -E '✘|↳|error:|##\[error\]' <<<"$text" |
            grep -vE '✘ .* failed after |↳ (///|Testing Library Version|Target Platform)|##\[error\]Process completed with exit code' | awk '!seen[$0]++' || true)
        if [ -z "$why" ]; then
            why=$(tail -n "$limit" <<<"$text")
        fi
        count=$(wc -l <<<"$why" | tr -d ' ')
        # Fenced with tildes: a log may hold backticks.
        echo '~~~~text'
        awk -v limit="$limit" 'NR <= limit { print substr($0, 1, 500) }' <<<"$why"
        echo '~~~~'
        if [ "$count" -gt "$limit" ]; then
            echo
            echo "And $((count - limit)) more lines in the log."
        fi
    done
