#!/usr/bin/env python3
"""Runs one part of the UI tests, so that CI can give each part a machine of its own: they all
share one main thread, and more processes on one machine would share its screen.

    swift build --build-tests
    Tools/ci-ui-tests.py 1 3

The parts come from the list of tests the build has, so a new suite is in one of them by itself.
A suite is never divided. It fails when other than the tests of its part ran.
"""

import re
import subprocess
import sys
from collections import Counter

TARGET = "TTYrantUITests"


def divide(tests, parts):
    """The suites of each part with how many tests each has, as even as whole suites allow."""
    # `Target.Suite/test()`, or `Target.test()` for one in no suite.
    suites = Counter(test.split(".", 1)[1].split("/", 1)[0] for test in tests)
    divided = [{} for _ in range(parts)]
    for suite, count in sorted(suites.items(), key=lambda item: (-item[1], item[0])):
        min(divided, key=lambda part: sum(part.values()))[suite] = count
    return divided


def main():
    part, parts = int(sys.argv[1]), int(sys.argv[2])
    if not 1 <= part <= parts:
        sys.exit(f"There is no part {part} of {parts}.")
    listed = subprocess.run(["swift", "test", "list", "--skip-build"], stdout=subprocess.PIPE, text=True, check=True)
    tests = [line for line in listed.stdout.splitlines() if line.startswith(TARGET + ".")]
    if not tests:
        sys.exit(f"The build has no tests in {TARGET}.")
    suites = divide(tests, parts)[part - 1]
    expected = sum(suites.values())
    print(f"Part {part} of {parts}: {expected} of {len(tests)} tests, in {len(suites)} suites", flush=True)

    names = "|".join(re.escape(suite) for suite in sorted(suites))
    run = subprocess.Popen(
        ["swift", "test", "--skip-build", "--filter", rf"^{TARGET}\.({names})(/|$)"],
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace")
    ran = 0
    for line in run.stdout:
        print(line, end="", flush=True)
        if found := re.search(r"Test run with (\d+) tests? in \d+ suites? (?:passed|failed)", line):
            ran += int(found[1])
    if status := run.wait():
        sys.exit(status)
    if ran != expected:
        sys.exit(f"error: {ran} tests ran, and this part has {expected}.")


if __name__ == "__main__":
    main()
