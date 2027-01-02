#!/usr/bin/env python3
"""Fails when the app's own code names a platform that only a plugin may know.

    Tools/check-platform-names.py              the Swift files of Sources and App
    Tools/check-platform-names.py --prove      proves that it finds what it is for

GitHub and Jira are plugins' business (issue 601): in `Sources` and `App`, nothing
outside of comments may say `github`, `jira`, `atlassian` or the word `gh`, in
whatever case. What may is listed in ALLOWED, by the text of the line and not by
its number, which any edit above it would break.
"""

import os
import re
import shutil
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
FOLDERS = ["Sources", "App"]
NAMES = re.compile(r"github|jira|atlassian|(?<![A-Za-z0-9])gh(?![A-Za-z0-9])", re.IGNORECASE)

# A file's name alone allows all of it. Else every line that has one of the texts.
ALLOWED = {
    # The old names of what the app kept for itself, as data, to carry it over to the plugins.
    "BundledPlugins.swift": None,
    # Where the app finds its own updates and release notes.
    "Updater.swift": ["https://github.com/ratchet-relay/ttyrant/releases"],
    # Where people report the app's own bugs.
    "IssueForm.swift": ["https://github.com/ratchet-relay/ttyrant/issues/new"],
    # Sessions saved before pull requests were a plugin's.
    "TurnArchive.swift": ['== "github-issues"'],
}


def code(text):
    """The text without its comments, line for line. A comment starts only outside of a string:
    cutting at `//` would also cut "https://github.com", the very thing to find."""
    out = []
    i, n = 0, len(text)
    # What is open: ("string", hashes, is_multiline) or ("code", depth) inside an interpolation.
    stack = []

    def in_string():
        return bool(stack) and stack[-1][0] == "string"

    while i < n:
        c = text[i]
        if in_string():
            _, hashes, multiline = stack[-1]
            quote = '"""' if multiline else '"'
            if text.startswith(quote + "#" * hashes, i):
                out.append(quote + "#" * hashes)
                i += len(quote) + hashes
                stack.pop()
            elif c == "\\" and text.startswith("#" * hashes + "(", i + 1):
                out.append(text[i : i + 2 + hashes])
                i += 2 + hashes
                stack.append(["code", 1])
            elif c == "\\" and hashes == 0 and i + 1 < n:
                out.append(text[i : i + 2])
                i += 2
            elif c == "\n" and not multiline:
                # It cannot go on: whatever went wrong ends here.
                out.append(c)
                i += 1
                stack.pop()
            else:
                out.append(c)
                i += 1
            continue
        if text.startswith("//", i):
            end = text.find("\n", i)
            i = n if end < 0 else end
            continue
        if text.startswith("/*", i):
            depth, i = 1, i + 2
            while i < n and depth:
                if text.startswith("/*", i):
                    depth, i = depth + 1, i + 2
                elif text.startswith("*/", i):
                    depth, i = depth - 1, i + 2
                else:
                    if text[i] == "\n":
                        out.append("\n")
                    i += 1
            continue
        start = re.compile(r'(#*)("""|")').match(text, i)
        if start and (start.group(1) or c == '"'):
            out.append(start.group(0))
            i = start.end()
            stack.append(["string", len(start.group(1)), start.group(2) == '"""'])
            continue
        if stack and stack[-1][0] == "code":
            if c == "(":
                stack[-1][1] += 1
            elif c == ")":
                stack[-1][1] -= 1
                if stack[-1][1] == 0:
                    stack.pop()
        out.append(c)
        i += 1
    return "".join(out)


def findings(root):
    found = []
    for folder in FOLDERS:
        for path, _, files in sorted(os.walk(os.path.join(root, folder))):
            for name in sorted(files):
                if not name.endswith(".swift"):
                    continue
                allowed = ALLOWED.get(name, [])
                if allowed is None:
                    continue
                file = os.path.join(path, name)
                with open(file, encoding="utf-8") as handle:
                    text = handle.read()
                whole = text.split("\n")
                for number, line in enumerate(code(text).split("\n"), 1):
                    match = NAMES.search(line)
                    if match and not any(text in whole[number - 1] for text in allowed):
                        found.append((os.path.relpath(file, root), number, match.group(0), whole[number - 1].strip()))
    return found


def prove():
    """Plants each kind of mention in a copy, and expects it to be found; and none for what may be there."""
    planted = {
        "an import": ("import GitHubAPI\n", True),
        "an identifier": ("let jiraSite = 1\n", True),
        "an address in a string": ('let page = "https://github.com/a/b"\n', True),
        "code before a comment": ('let host = "x.atlassian.net" // where it is\n', True),
        "the word alone": ('let tool = "gh"\n', True),
        "a raw string": ('let text = #"say "github" here"#\n', True),
        "a string of several lines": ('let text = """\n    // not a comment: jira\n    """\n', True),
        "an interpolation": ('let text = "a \\(names["github"] ?? "") b"\n', True),
        "a comment alone": ("// GitHub and Jira are plugins, and gh is a tool.\n/* atlassian */\n/// github\n", False),
        "a comment after a string with slashes": ('let page = "https://example.com" // not github\n', False),
        "part of another word": ("let weight = high + right\n", False),
    }
    failures = []
    for what, (text, expected) in planted.items():
        root = tempfile.mkdtemp(prefix="platform-names-")
        try:
            os.makedirs(os.path.join(root, "Sources", "Some"))
            os.makedirs(os.path.join(root, "App"))
            with open(os.path.join(root, "Sources", "Some", "Planted.swift"), "w", encoding="utf-8") as handle:
                handle.write("import Foundation\n" + text)
            if bool(findings(root)) != expected:
                failures.append(what)
        finally:
            shutil.rmtree(root)
    # What is allowed by its text is allowed only in that file.
    root = tempfile.mkdtemp(prefix="platform-names-")
    try:
        os.makedirs(os.path.join(root, "Sources"))
        os.makedirs(os.path.join(root, "App"))
        line = 'let page = "https://github.com/ratchet-relay/ttyrant/releases"\n'
        for name in ["Updater.swift", "Other.swift", "BundledPlugins.swift"]:
            with open(os.path.join(root, "Sources", name), "w", encoding="utf-8") as handle:
                handle.write(line)
        if [found[0] for found in findings(root)] != [os.path.join("Sources", "Other.swift")]:
            failures.append("what is allowed, and where")
    finally:
        shutil.rmtree(root)
    for what in failures:
        print(f"The check got this wrong: {what}.", file=sys.stderr)
    if not failures:
        print(f"The check finds what it is for: {len(planted) + 1} examples.")
    return 1 if failures else 0


def main():
    if sys.argv[1:] == ["--prove"]:
        return prove()
    found = findings(sys.argv[1] if len(sys.argv) > 1 else ROOT)
    for file, number, name, line in found:
        print(f"{file}:{number}: \"{name}\" in: {line[:160]}", file=sys.stderr)
    if found:
        print(
            f"\n{len(found)} mentions of a platform in the app's own code. That is a plugin's to know: "
            "see Plugins, and Tools/check-platform-names.py for what is allowed.",
            file=sys.stderr,
        )
        return 1
    print("The app's own code names no platform.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
