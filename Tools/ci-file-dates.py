#!/usr/bin/env python3
"""Gives each file of the repository a date made from what is in it, so that a build kept from
another run of CI can be used again.

    Tools/ci-file-dates.py

The build compiles a file again when its date is not the one it had, and a checkout gives all files
the date of the checkout. With these dates a file has the one it had for as long as its content is the
same, and another one as soon as it is not. A folder's date is made from the names in it, for a file
that was added or removed.
"""

import hashlib
import os
import subprocess
from collections import defaultdict

# From 2001 on, for some 19 years, to the nanosecond.
START = 1_000_000_000 * 10**9
SPAN = 600_000_000 * 10**9


def date(content):
    return START + int.from_bytes(hashlib.sha256(content).digest()) % SPAN


def main():
    root = subprocess.run(["git", "rev-parse", "--show-toplevel"], capture_output=True, text=True, check=True).stdout.strip()
    os.chdir(root)
    files = subprocess.run(["git", "ls-files", "-z"], capture_output=True, check=True).stdout.split(b"\0")
    names = defaultdict(set)
    for path in filter(None, files):
        if os.path.islink(path):
            content = os.readlink(path)
        else:
            with open(path, "rb") as file:
                content = file.read()
        # A file that can be run and one that cannot are not the same.
        when = date(oct(os.lstat(path).st_mode).encode() + b"\0" + content)
        os.utime(path, ns=(when, when), follow_symlinks=False)
        while path:
            path, name = os.path.split(path)
            names[path or b"."].add(name)
    for folder, inside in names.items():
        when = date(b"\0".join(sorted(inside)))
        os.utime(folder, ns=(when, when))
    print(f"{len(files) - 1} files and {len(names)} folders have the dates of their contents.")


if __name__ == "__main__":
    main()
