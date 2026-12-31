#!/bin/sh
# Builds the package and its tests, on top of what is in .build. CI puts the build of an
# earlier commit there. If that fails, it builds again from nothing: what was kept can be what
# is wrong, and a failure has to be the change's own.
set -eu

kept=false
if [ -d .build ]; then kept=true; fi
python3 Tools/ci-file-dates.py
if swift build --build-tests; then exit 0; fi
"$kept" || exit 1
echo "::notice::The build on top of an earlier one failed. Building from nothing."
rm -rf .build
swift build --build-tests
