#!/bin/bash
# Checks that a version of Claude Code works with TTYrant's hooks. It gets that version from
# npm into a temporary folder and runs LiveClaudeTests on it; the installed Claude Code is
# left alone. Build the tests first: swift build --build-tests
#
#   Tools/check-claude.sh 2.1.334
#   Tools/check-claude.sh          # the newest
set -euo pipefail

cd "$(dirname "$0")/.."
version=${1:-$(npm view @anthropic-ai/claude-code version)}
if ! [[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "Not a version: $version" >&2
    exit 2
fi
case $(uname -m) in
    arm64) chip=arm64 ;;
    *) chip=x64 ;;
esac

folder=$(mktemp -d)
trap 'rm -rf "$folder"' EXIT
# The package holds the program itself. Unpacked by hand, none of its scripts run.
package=$(cd "$folder" && npm pack --silent "@anthropic-ai/claude-code-darwin-$chip@$version")
tar -xzf "$folder/$package" -C "$folder"
claude=$folder/package/claude
codesign --verify --strict -R '=anchor apple generic and certificate leaf[subject.OU] = "Q6L2SF6YDW"' "$claude"
found=$("$claude" --version)
echo "Checking $found"
[ "${found%% *}" = "$version" ]

# A skipped test passes, so make sure this one ran.
TTYRANT_TEST_CLAUDE=$claude swift test --skip-build --filter LiveClaudeTests 2>&1 | tee "$folder/log"
grep -q 'Test claudeStartsWithoutAWarningAndItsHooksReport() passed' "$folder/log"
