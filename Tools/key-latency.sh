#!/bin/bash
# Times a key press until its character is on screen, in two apps; see
# key-latency/main.swift. Run by hand: it needs a real screen, the keyboard,
# and the Accessibility and Screen Recording permissions.
set -euo pipefail
cd "$(dirname "$0")/.."

source=Tools/key-latency/main.swift
tool=.build/key-latency
if [[ ! -x $tool || $source -nt $tool ]]; then
    mkdir -p .build
    swiftc -O -swift-version 5 -o "$tool" "$source"
fi
exec "$tool" "$@"
