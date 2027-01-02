#!/bin/bash
# Says which CI jobs a change needs, from the paths it touches, one a line on standard
# input: `code=` for the tests, `app=` for the Release build of the app on a pull request
# (the merge queue builds it for every change with code in it) and `sqlserver=` for the tests
# of the SQL Server driver against real servers.
#
#   git diff --name-only --no-renames main... | Tools/ci-changes.sh
#
# Only what is known not to matter is left out. A path not named here runs the tests, and
# so does an empty list. Mind LICENSE and Vendor's license files: a test compares them with
# the copies the app shows.
set -euo pipefail

code=false
app=false
sqlserver=false
count=0
while IFS= read -r path; do
    count=$((count + 1))
    case $path in
        # The driver, what it is built from and how CI tests it.
        .github/workflows/ci.yml | Tools/ci-changes.sh | Tools/test-sqlserver-linux.sh | Package.swift | Sources/SQLServerDriver/* | Sources/DatabaseDriver/* | Sources/SettingFields/* | Tests/SQLServerDriverTests/* | Tests/FreeTDSTests/* | Tests/Linux/* | Vendor/freetds/*)
            sqlserver=true
            ;;
    esac
    case $path in
        # What CI itself runs, and what most often breaks the app's build and not the package's.
        .github/workflows/ci.yml | .github/workflows/cache.yml | Tools/ci-changes.sh | Package.swift | Package.resolved | TTYrant.xcodeproj/* | Vendor/* | Plugins/* | Tools/check-plugins.sh | Tools/write-plugin-manifest.sh)
            code=true
            app=true
            ;;
        # A test compares them with the links in the Help menu.
        .github/ISSUE_TEMPLATE/*) code=true ;;
        .github/* | spikes/*) ;;
        */*) code=true ;;
        *.md) ;;
        *) code=true ;;
    esac
done
if [ "$count" -eq 0 ]; then
    code=true
    app=true
    sqlserver=true
fi
echo "code=$code"
echo "app=$app"
echo "sqlserver=$sqlserver"
