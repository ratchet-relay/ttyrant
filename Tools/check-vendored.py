#!/usr/bin/env python3
"""Fails when a library built into the app has a security release nobody has looked at.

    Tools/check-vendored.py                 the checkout this file is in
    Tools/check-vendored.py --root DIR      another checkout, such as a released tag
        --reviewed FILE                     with this list of what was reviewed, not its own
        --title TEXT                        and this name in the report
    Tools/check-vendored.py --prove         proves that it finds what it is for, offline

Users cannot update these libraries: they need a release from us (issue 700).

What we ship is read from the `Vendor/*/VERSIONS` files, the two `Package.resolved`
and the `VENDORED.md` files. LIBRARIES says where each one's security fixes are
published. Three kinds of source, because no single one knows them all:

- OSV, asked by the commit of the release's tag, which answers with what that very
  commit is open to.
- The security advisories of a repository on GitHub. All of them are listed, for
  every version: their version ranges are written by hand ("All", says one), so the
  script does not judge by them. Someone reads each new one.
- Any newer release, where no advisory feed is of use: the newest of each release
  line (3.4, 4.0), so that a fix in our line is not hidden behind a later line.

A source can go quiet and leave "nothing found" meaning nothing. So a release line
that is out of support is something found, and so is a watched repository that is
archived.

Each thing found must be in `Vendor/reviewed-advisories.txt`, with a reason. Anything
else fails the run, and so does a source that does not answer or answers in another
form, a version that cannot be read, and a library in `Vendor` or `Package.resolved`
that LIBRARIES does not name: a new one cannot be forgotten. A library of LIBRARIES
that the checkout does not have is left out and named in the report: an older
version of the app is checked with this script too.

GitHub is asked some 25 times a run and answers 60 an hour without a token. So the
script sends GITHUB_TOKEN, or else the token of `gh` if that is signed in, to
api.github.com only. `RELEASING.md` says what to do when this fails.
"""

import argparse
import datetime
import json
import os
import re
import subprocess
import sys
import tempfile
import urllib.error
import urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
REVIEWED = "Vendor/reviewed-advisories.txt"
LOCKFILES = [
    "Package.resolved",
    "TTYrant.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved",
]

# OpenSSL 3.0.0, which OSV lists many advisories for. If it ever answers with none,
# it has stopped knowing OpenSSL by commit, and "none" for our version means nothing.
OSV_CANARY = "89cd17a031e022211684eb7eb41190cf1910f9fa"

# Each library the app is built with. `file` and `pattern` say where its version is
# written; `pin` names it in Package.resolved instead. Then where to look:
#   osv         the repository whose tag (`tag`, with the version) OSV is asked about
#   advisories  repositories whose GitHub security advisories are all to be reviewed
#   releases    the repository whose tags (`release_tag`) are searched for newer versions
#   postgresql  https://www.postgresql.org/versions.json, for a newer minor and for support
#   eol         the product at endoflife.date whose release lines say if ours is supported
#   debian      the Debian package whose security tracker OSV is asked for, all of it
# `folder` is the library's folder in Vendor, which must be claimed by one of these;
# `inside` is the folder of another library that this one is part of.
LIBRARIES = [
    {
        "name": "OpenSSL",
        "folder": "openssl",
        "file": "Vendor/openssl/VERSIONS",
        "pattern": r"^OpenSSL (\d+(?:\.\d+)+)$",
        "osv": "openssl/openssl",
        "tag": "openssl-{}",
        # Advisories say nothing of a line out of support: OSV listed none for 3.6.5 while
        # 3.5.9, still supported, had 13 (2026-12-29).
        "eol": "openssl",
    },
    {
        "name": "PostgreSQL",
        "folder": "libpq",
        "file": "Vendor/libpq/VERSIONS",
        "pattern": r"^PostgreSQL \(libpq\) (\d+\.\d+)$",
        "postgresql": True,
    },
    {
        # No advisory feed of use was found (2026-12-29): OSV has nothing for it, and the
        # repository publishes none. So any newer release is to be read.
        "name": "MariaDB Connector/C",
        "folder": "mariadb",
        "file": "Vendor/mariadb/VERSIONS",
        "pattern": r"^MariaDB Connector/C (\d+(?:\.\d+)+)\b",
        "advisories": ["mariadb-corporation/mariadb-connector-c"],
        "releases": "mariadb-corporation/mariadb-connector-c",
        "release_tag": r"^v(\d+(?:\.\d+)+)$",
    },
    {
        # OSV has nothing for it (2026-12-29). A newer release is found as well: fixes have
        # come out weeks before their advisory.
        "name": "FreeTDS",
        "folder": "freetds",
        "file": "Vendor/freetds/VERSIONS",
        "pattern": r"^FreeTDS (\d+(?:\.\d+)+)\b",
        "advisories": ["FreeTDS/freetds"],
        "releases": "FreeTDS/freetds",
        "release_tag": r"^v(\d+(?:\.\d+)+)$",
    },
    {
        "name": "SwiftTerm",
        "folder": "SwiftTerm",
        "file": "Vendor/SwiftTerm/VENDORED.md",
        "pattern": r"^tag `v(\d+(?:\.\d+)+)`",
        "advisories": ["migueldeicaza/SwiftTerm"],
    },
    {
        # Our fork (Vendor/shiki-swift/VENDORED.md), so it has no version. What it was
        # forked from and what it is a port of are watched all the same.
        "name": "shiki-swift",
        "folder": "shiki-swift",
        "advisories": ["fayazara/shiki-swift", "microsoft/vscode-textmate", "microsoft/vscode-oniguruma"],
    },
    {
        # Asked by commit, OSV answers with none even for versions that have CVEs. And the
        # project ended on 2025-04-24: its repository is archived, so nothing new comes
        # from there. Debian still ships it as libonig and tracks its CVEs.
        "name": "Oniguruma",
        "inside": "shiki-swift",
        "debian": "libonig",
        "file": "Vendor/shiki-swift/VENDORED.md",
        "pattern": r"`COniguruma` is Oniguruma (\d+(?:\.\d+)+) ",
        "advisories": ["kkos/oniguruma"],
        "releases": "kkos/oniguruma",
        "release_tag": r"^v(\d+(?:\.\d+)+)$",
    },
    {
        "name": "Sparkle",
        "pin": "sparkle",
        "advisories": ["sparkle-project/Sparkle"],
    },
    {
        "name": "swift-markdown",
        "pin": "swift-markdown",
        "advisories": ["swiftlang/swift-markdown"],
    },
    {
        # A fork of cmark-gfm, which is where its advisories are published.
        "name": "swift-cmark",
        "pin": "swift-cmark",
        "advisories": ["swiftlang/swift-cmark", "github/cmark-gfm"],
    },
    {
        # Drawings, not code.
        "name": "Iconaut",
        "folder": "iconaut",
    },
]


class SourceError(Exception):
    """A source did not answer, or not in the form this script knows."""


def fetch(url, body=None):
    """The JSON at `url`, and the page after it if GitHub names one."""
    headers = {"User-Agent": "check-vendored", "Accept": "application/json"}
    token = github_token()
    if token and url.startswith("https://api.github.com/"):
        headers["Authorization"] = "Bearer " + token
    data = None
    if body is not None:
        data = json.dumps(body).encode()
        headers["Content-Type"] = "application/json"
    request = urllib.request.Request(url, data=data, headers=headers)
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            following = re.search(r'<([^>]+)>;\s*rel="next"', response.headers.get("Link") or "")
            return json.loads(response.read().decode()), following.group(1) if following else None
    except (urllib.error.URLError, OSError, ValueError) as error:
        raise SourceError(f"{url}: {error}") from error


def github_token():
    if not hasattr(github_token, "found"):
        token = os.environ.get("GITHUB_TOKEN") or os.environ.get("GH_TOKEN")
        if not token:
            try:
                token = subprocess.run(["gh", "auth", "token"], capture_output=True, text=True, timeout=10).stdout.strip()
            except (OSError, subprocess.SubprocessError):
                token = ""
        github_token.found = token
    return github_token.found


def version_key(version):
    return tuple(int(part) for part in version.split("."))


def expect(condition, source, what):
    if not condition:
        raise SourceError(f"{source} answered in another form: {what}")


class Check:
    def __init__(self, root, fetch, reviewed=None, today=None):
        self.root = root
        self.fetch = fetch
        # Another list than the checkout's own, for a tag that was reviewed after it was made.
        self.reviewed_path = reviewed
        self.today = today or datetime.datetime.now(datetime.timezone.utc).date()
        self.failures = []
        self.lines = []
        self.versions = {}
        self.missing = set()
        self.unchecked = False
        self.used = set()
        self.reviewed = {}

    def fail(self, text):
        self.failures.append(text)

    def read(self, path):
        try:
            with open(os.path.join(self.root, path), encoding="utf-8") as file:
                return file.read()
        except OSError as error:
            self.fail(f"{path} cannot be read: {error.strerror}")
            return None

    # What we ship

    def read_reviewed(self):
        # Absolute: a list given by hand is named from where the script runs, not from the root.
        path = os.path.abspath(self.reviewed_path or os.path.join(self.root, REVIEWED))
        if not os.path.exists(path):
            self.fail(f"{REVIEWED} is missing")
            return
        for number, line in enumerate((self.read(path) or "").splitlines(), 1):
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            identifier, _, reason = line.partition(" ")
            reason = reason.strip()
            if not reason:
                self.fail(f"{REVIEWED}, line {number}: {identifier} has no reason")
            elif identifier in self.reviewed:
                self.fail(f"{REVIEWED}, line {number}: {identifier} is there twice")
            else:
                self.reviewed[identifier] = reason

    def read_versions(self):
        """The version of each library, and a failure for each thing in the tree that
        LIBRARIES does not name."""
        vendor = os.path.join(self.root, "Vendor")
        folders = {library.get("folder") for library in LIBRARIES}
        try:
            found = sorted(name for name in os.listdir(vendor) if os.path.isdir(os.path.join(vendor, name)))
        except OSError as error:
            self.fail(f"Vendor cannot be read: {error.strerror}")
            found = []
        for name in found:
            if name not in folders:
                self.fail(f"Vendor/{name} is not known to Tools/check-vendored.py: add it to LIBRARIES, with where its security fixes are published")

        pins = {}
        for path in LOCKFILES:
            text = self.read(path)
            if text is None:
                continue
            try:
                for pin in json.loads(text)["pins"]:
                    pins.setdefault(pin["identity"], set()).add(pin["state"].get("version"))
            except (ValueError, KeyError, TypeError, AttributeError):
                self.fail(f"{path} is not in the form this script knows")
        known = {library.get("pin") for library in LIBRARIES}
        for identity in sorted(pins):
            if identity not in known:
                self.fail(f"The package {identity} is not known to Tools/check-vendored.py: add it to LIBRARIES, with where its security fixes are published")

        for library in LIBRARIES:
            name = library["name"]
            folder = library.get("folder") or library.get("inside")
            if folder and folder not in found:
                self.missing.add(name)
            elif "pin" in library:
                versions = pins.get(library["pin"])
                if not versions:
                    self.missing.add(name)
                elif len(versions) > 1 or not re.fullmatch(r"\d+(\.\d+)+", next(iter(versions)) or ""):
                    self.fail(f"{name} has no single released version in the two Package.resolved: {sorted(map(str, versions))}")
                else:
                    self.versions[name] = next(iter(versions))
            elif "file" in library:
                text = self.read(library["file"])
                if text is None:
                    continue
                match = re.search(library["pattern"], text, re.MULTILINE)
                if match:
                    self.versions[name] = match.group(1)
                else:
                    self.fail(f"{library['file']} does not say which {name} this is, in the form this script knows")

    # What is to be reviewed

    def review(self, library, identifier, what, others=()):
        """Whether the thing found is reviewed: under its own name or another of its names."""
        name = library["name"]
        for candidate in (identifier, *others):
            reason = self.reviewed.get(candidate)
            if reason is None:
                continue
            self.used.add(candidate)
            fixed = re.match(r"fixed in (.+) (\d+(?:\.\d+)+)(?=[.,;:]?(\s|$))", reason, re.IGNORECASE)
            versioned = "file" in library or "pin" in library
            if reason.lower().startswith("fixed in") and not versioned:
                self.fail(f'{REVIEWED}: {candidate} cannot say "fixed in": {name} is our own copy and has no version to hold that to. Say what our copy has.')
            elif reason.lower().startswith("fixed in") and (not fixed or fixed.group(1) != name):
                self.fail(f'{REVIEWED}: {candidate} must say "fixed in {name}" and a version, or give another reason')
            elif fixed and name not in self.versions:
                pass  # Already a failure: its version could not be read.
            elif fixed and version_key(self.versions[name]) < version_key(fixed.group(2)):
                self.fail(f"{name} {self.versions[name]}: {candidate} is fixed in {fixed.group(2)}. {what}")
            return
        ours = f" {self.versions[name]}" if name in self.versions else ""
        self.fail(f"{name}{ours}: {identifier} is not reviewed. {what}")

    def pages(self, url):
        while url:
            page, url = self.fetch(url)
            expect(isinstance(page, list), url or "GitHub", "not a list")
            yield from page

    def check_archived(self, library, repository):
        """A repository that is archived publishes nothing more: no advisory, no release."""
        url = f"https://api.github.com/repos/{repository}"
        answer, _ = self.fetch(url)
        expect(isinstance(answer, dict) and isinstance(answer.get("archived"), bool), url, "nothing on whether it is archived")
        if answer["archived"]:
            self.review(
                library,
                f"archived-{repository}",
                f"https://github.com/{repository} is archived, so nothing new will be found there. Watch a source that is still kept, or say why none is needed.",
            )

    def check_eol(self, library):
        name, version = library["name"], self.versions[library["name"]]
        url = f"https://endoflife.date/api/{library['eol']}.json"
        lines, _ = self.fetch(url)
        expect(isinstance(lines, list), url, "not a list")
        line = ".".join(version.split(".")[:2])
        ours = [entry for entry in lines if isinstance(entry, dict) and entry.get("cycle") == line]
        expect(len(ours) == 1 and "eol" in ours[0], url, f"nothing for {name} {line}")
        end = ours[0]["eol"]
        if isinstance(end, str):
            try:
                end = datetime.date.fromisoformat(end)
            except ValueError:
                end = None
        expect(isinstance(end, (bool, datetime.date)), url, f"no date for the end of {name} {line}")
        ended = end if isinstance(end, bool) else end <= self.today
        if ended:
            since = "" if isinstance(end, bool) else f" since {end}"
            self.review(
                library,
                f"{library['eol']}-{line}-unsupported",
                f"{name} {line} gets no more fixes{since}, and advisories no longer say whether it is affected. Move to a supported line ({url}).",
            )
        return "supported" if not ended else "out of support"

    def check_debian(self, library):
        package = library["debian"]
        found = self.osv({"package": {"name": package, "ecosystem": "Debian"}})
        expect(found, "OSV", f"it knows of no advisory for Debian's {package}, so it no longer knows that package")
        for advisory in found:
            others = [*(advisory.get("upstream") or []), *(advisory.get("aliases") or [])]
            self.review(
                library,
                advisory["id"],
                f"{(advisory.get('details') or advisory.get('summary') or 'No summary').strip().splitlines()[0][:160]} (https://osv.dev/vulnerability/{advisory['id']})",
                others,
            )
        return len(found)

    def check_advisories(self, library, repository):
        url = f"https://api.github.com/repos/{repository}/security-advisories?per_page=100"
        count = 0
        for advisory in self.pages(url):
            expect(isinstance(advisory, dict) and re.fullmatch(r"GHSA(-[0-9a-z]{4}){3}", str(advisory.get("ghsa_id"))), url, "an advisory without its ID")
            if advisory.get("state", "published") != "published":
                continue
            count += 1
            cve = advisory.get("cve_id")
            self.review(
                library,
                advisory["ghsa_id"],
                f"{advisory.get('summary') or 'No summary'} ({advisory.get('html_url') or repository})",
                [cve] if cve else [],
            )
        return count

    def check_osv(self, library):
        name, version = library["name"], self.versions[library["name"]]
        tag = library["tag"].format(version)
        commit, _ = self.fetch(f"https://api.github.com/repos/{library['osv']}/commits/{tag}")
        expect(isinstance(commit, dict) and re.fullmatch(r"[0-9a-f]{40}", str(commit.get("sha"))), f"GitHub, asked for the tag {tag}", "no commit")
        canary = self.osv({"commit": OSV_CANARY})
        expect(canary, "OSV", "it knows of no advisory for OpenSSL 3.0.0, so it no longer knows OpenSSL by commit")
        found = self.osv({"commit": commit["sha"]})
        for advisory in found:
            self.review(
                library,
                advisory["id"],
                f"{(advisory.get('summary') or 'No summary').strip()} (https://osv.dev/vulnerability/{advisory['id']})",
                advisory.get("aliases") or [],
            )
        return len(found)

    def osv(self, query):
        found, token = [], None
        while True:
            body = dict(query)
            if token:
                body["page_token"] = token
            answer, _ = self.fetch("https://api.osv.dev/v1/query", body)
            expect(isinstance(answer, dict) and isinstance(answer.get("vulns", []), list), "OSV", "no list of advisories")
            for advisory in answer.get("vulns", []):
                expect(isinstance(advisory, dict) and isinstance(advisory.get("id"), str), "OSV", "an advisory without its ID")
                found.append(advisory)
            token = answer.get("next_page_token")
            if not token:
                return found

    def check_releases(self, library):
        name, version = library["name"], self.versions[library["name"]]
        url = f"https://api.github.com/repos/{library['releases']}/tags?per_page=100"
        released = []
        for tag in self.pages(url):
            expect(isinstance(tag, dict) and isinstance(tag.get("name"), str), url, "a tag without its name")
            match = re.fullmatch(library["release_tag"], tag["name"])
            if match:
                released.append(match.group(1))
        expect(version in released, url, f"no tag for {name} {version}, which is ours")
        # By release line: one review of 4.0.0 must not cover a later 3.4.13.
        lines = {}
        for release in released:
            if version_key(release) > version_key(version):
                lines.setdefault(version_key(release)[:2], []).append(release)
        for line in sorted(lines):
            newer = sorted(lines[line], key=version_key)
            self.review(
                library,
                f"{name.lower().replace(' ', '-').replace('/', '-')}-{newer[-1]}",
                f"Released after ours: {', '.join(newer)} (https://github.com/{library['releases']}/releases). Read what they fix.",
            )
        return max(released, key=version_key)

    def check_postgresql(self, library):
        name, version = library["name"], self.versions[library["name"]]
        url = "https://www.postgresql.org/versions.json"
        majors, _ = self.fetch(url)
        expect(isinstance(majors, list), url, "not a list")
        major, minor = version.split(".")
        ours = [m for m in majors if isinstance(m, dict) and m.get("major") == major]
        expect(len(ours) == 1 and str(ours[0].get("latestMinor", "")).isdigit() and isinstance(ours[0].get("supported"), bool), url, f"nothing for PostgreSQL {major}")
        newest = int(ours[0]["latestMinor"])
        expect(newest >= int(minor), url, f"its newest {major} is {major}.{newest}, older than ours")
        if not ours[0]["supported"]:
            self.review(library, f"postgresql-{major}-unsupported", f"PostgreSQL {major} gets no more fixes. Move to a supported major version.")
        if newest > int(minor):
            self.review(
                library,
                f"postgresql-{major}.{newest}",
                f"{major}.{newest} is out (https://www.postgresql.org/support/security/). Read what it fixes in libpq.",
            )
        return f"{major}.{newest}"

    def run(self):
        self.read_reviewed()
        self.read_versions()
        for library in LIBRARIES:
            name = library["name"]
            if name in self.missing:
                self.lines.append(f"{name}: not in this checkout, so not checked")
                continue
            if "file" in library or "pin" in library:
                if name not in self.versions:
                    continue
                title = f"{name} {self.versions[name]}"
            else:
                title = name
            notes = []
            try:
                if "osv" in library:
                    notes.append(f"{self.check_osv(library)} open at OSV")
                if "eol" in library:
                    notes.append(self.check_eol(library))
                for repository in library.get("advisories", []):
                    notes.append(f"{self.check_advisories(library, repository)} advisories of {repository}")
                if "debian" in library:
                    notes.append(f"{self.check_debian(library)} in Debian's tracker")
                if "releases" in library:
                    notes.append(f"newest release {self.check_releases(library)}")
                if "postgresql" in library:
                    notes.append(f"newest minor {self.check_postgresql(library)}")
                watched = [library.get("osv"), library.get("releases"), *library.get("advisories", [])]
                for repository in sorted({r for r in watched if r}):
                    self.check_archived(library, repository)
            except SourceError as error:
                self.fail(f"{name} could not be checked. {error}")
                self.unchecked = True
                notes.append("not checked")
            self.lines.append(f"{title}: {', '.join(notes) or 'nothing to check'}")
        return not self.failures

    def unused(self):
        """Reviewed lines that nothing asked for, unless a source was not heard."""
        return [] if self.unchecked else sorted(set(self.reviewed) - self.used)


def report(check, title):
    out = [f"### {title}", ""]
    out += [f"- {line}" for line in check.lines]
    if check.unused():
        out += ["", f"No longer found, and can leave {REVIEWED}: {', '.join(check.unused())}"]
    out.append("")
    if check.failures:
        out += [f"**{len(check.failures)} to look at.** RELEASING.md says what to do.", ""]
        out += [f"- {failure}" for failure in check.failures]
    else:
        out.append("Nothing new.")
    text = "\n".join(out) + "\n"
    print(text)
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary:
        with open(summary, "a", encoding="utf-8") as file:
            file.write(text)
    if os.environ.get("GITHUB_ACTIONS"):
        for failure in check.failures:
            print(f"::error title={title}::{failure}")


# The proof

def advisory(identifier, summary="A hole", cve=None):
    return {"ghsa_id": identifier, "cve_id": cve, "state": "published", "summary": summary, "html_url": "https://example.com/" + identifier}


def answers(changes=None):
    """What the sources say when nothing is new for the tree of `tree()`."""
    api = "https://api.github.com/repos/"
    canned = {
        api + "openssl/openssl/commits/openssl-3.6.5": {"sha": "a" * 40},
        ("osv", OSV_CANARY): {"vulns": [{"id": "CVE-2021-0001"}]},
        ("osv", "a" * 40): {},
        ("osv", "libonig"): {"vulns": [{"id": "DEBIAN-CVE-2019-0005", "upstream": ["CVE-2019-0005"], "details": "A hole"}]},
        "https://endoflife.date/api/openssl.json": [{"cycle": "3.6", "eol": "2026-11-01"}, {"cycle": "3.5", "eol": "2030-04-08"}],
        "https://www.postgresql.org/versions.json": [
            {"major": "17", "latestMinor": "12", "supported": True},
            {"major": "18", "latestMinor": "7", "supported": True},
        ],
        api + "mariadb-corporation/mariadb-connector-c/tags?per_page=100": [{"name": "v3.4.12"}, {"name": "v3.4.9"}, {"name": "v3.3.21"}],
        api + "kkos/oniguruma/tags?per_page=100": [{"name": "v6.9.8"}, {"name": "v6.9.7_rc1"}],
        api + "sparkle-project/Sparkle/security-advisories?per_page=100": [advisory("GHSA-aaaa-aaaa-aaaa"), advisory("GHSA-bbbb-bbbb-bbbb", cve="CVE-2026-0002")],
    }
    for library in LIBRARIES:
        for repository in library.get("advisories", []):
            canned.setdefault(api + repository + "/security-advisories?per_page=100", [])
        for repository in [library.get("osv"), library.get("releases"), *library.get("advisories", [])]:
            if repository:
                canned.setdefault(api + repository, {"archived": False})
    canned.update(changes or {})

    def fetch(url, body=None):
        key = ("osv", body.get("commit") or body["package"]["name"]) if body else url
        if key not in canned or canned[key] is None:
            raise SourceError(f"{url}: no answer")
        answer = canned[key]
        if isinstance(answer, tuple):
            return answer
        return answer, None

    return fetch


GOOD = "# Reviewed\n\nGHSA-aaaa-aaaa-aaaa Fixed in Sparkle 2.11.1.\nCVE-2026-0002 Only for updates in a package.\nCVE-2019-0005 Fixed in Oniguruma 6.9.4.\n"
# The proof's day: OpenSSL 3.6 of its answers is supported, and ends on 2026-11-01.
DAY = datetime.date(2026, 6, 1)


def tree(folder, changes=None):
    files = {
        "Vendor/openssl/VERSIONS": "Built by Tools/build-openssl.sh. Do not edit by hand.\nOpenSSL 3.6.5\n",
        "Vendor/libpq/VERSIONS": "PostgreSQL (libpq) 18.7\nlinked with OpenSSL 3.6.5 from Vendor/openssl\n",
        "Vendor/mariadb/VERSIONS": "MariaDB Connector/C 3.4.12, changed by a patch\n",
        "Vendor/SwiftTerm/VENDORED.md": "This is `Sources/SwiftTerm` from the repository at\ntag `v1.99.6` (commit `2ac1`)\n",
        "Vendor/shiki-swift/VENDORED.md": "- `COniguruma` is Oniguruma 6.9.8 (`08d3`),\n",
        "Vendor/iconaut/VERSIONS": "Iconaut 2.8.0\n",
        REVIEWED: GOOD,
    }
    pins = {"pins": [{"identity": name, "state": {"version": version}} for name, version in
                     [("sparkle", "2.11.1"), ("swift-cmark", "0.9.0"), ("swift-markdown", "0.9.0")]]}
    for path in LOCKFILES:
        files[path] = json.dumps(pins)
    files.update(changes or {})
    for path, text in files.items():
        if text is None:
            continue
        full = os.path.join(folder, path)
        os.makedirs(os.path.dirname(full), exist_ok=True)
        with open(full, "w", encoding="utf-8") as file:
            file.write(text)


def prove():
    api = "https://api.github.com/repos/"
    sparkle = api + "sparkle-project/Sparkle/security-advisories?per_page=100"
    old_pins = json.dumps({"pins": [{"identity": name, "state": {"version": version}} for name, version in
                                    [("sparkle", "2.11.0"), ("swift-cmark", "0.9.0"), ("swift-markdown", "0.9.0")]]})
    new_pin = json.dumps({"pins": [{"identity": name, "state": {"version": "2.11.1"}} for name in
                                   ["sparkle", "swift-cmark", "swift-markdown", "swift-new"]]})
    # Each: what it shows, the files changed, the answers changed, and a text of the one failure (None: it passes).
    cases = [
        ("nothing new passes", {}, {}, None),
        ("an advisory nobody reviewed", {}, {sparkle: [advisory("GHSA-cccc-cccc-cccc")]}, "GHSA-cccc-cccc-cccc is not reviewed"),
        ("an advisory on a second page", {}, {sparkle: ([], "https://next"), "https://next": [advisory("GHSA-dddd-dddd-dddd")]}, "GHSA-dddd-dddd-dddd is not reviewed"),
        ("Sparkle older than the fix", {path: old_pins for path in LOCKFILES}, {}, "Sparkle 2.11.0: GHSA-aaaa-aaaa-aaaa is fixed in 2.11.1"),
        ("a fix said to be in another library", {REVIEWED: GOOD.replace("Sparkle 2.11.1", "OpenSSL 3.6.5")}, {}, 'must say "fixed in Sparkle"'),
        ("a review without a reason", {REVIEWED: GOOD + "CVE-2026-0004\n"}, {}, "CVE-2026-0004 has no reason"),
        ("no list of reviews", {REVIEWED: None, "Vendor/shiki-swift/VENDORED.md": None}, {sparkle: []}, "reviewed-advisories.txt is missing"),
        ("OpenSSL open to something", {}, {("osv", "a" * 40): {"vulns": [{"id": "CVE-2026-0003", "summary": "A hole"}]}}, "OpenSSL 3.6.5: CVE-2026-0003 is not reviewed"),
        ("OSV no longer knows OpenSSL", {}, {("osv", OSV_CANARY): {}}, "no longer knows OpenSSL by commit"),
        ("OSV does not answer", {}, {("osv", "a" * 40): None}, "OpenSSL could not be checked"),
        ("OSV in another form", {}, {("osv", "a" * 40): {"vulns": "none"}}, "OSV answered in another form"),
        ("GitHub in another form", {}, {sparkle: {"message": "Moved"}}, "Sparkle could not be checked"),
        ("a newer PostgreSQL minor", {}, {"https://www.postgresql.org/versions.json": [{"major": "18", "latestMinor": "8", "supported": True}]}, "postgresql-18.8 is not reviewed"),
        ("a PostgreSQL out of support", {}, {"https://www.postgresql.org/versions.json": [{"major": "18", "latestMinor": "7", "supported": False}]}, "postgresql-18-unsupported is not reviewed"),
        ("PostgreSQL without our major", {}, {"https://www.postgresql.org/versions.json": [{"major": "19", "latestMinor": "0", "supported": True}]}, "nothing for PostgreSQL 18"),
        ("a newer Connector/C", {}, {api + "mariadb-corporation/mariadb-connector-c/tags?per_page=100": [{"name": "v3.4.12"}, {"name": "v3.4.13"}]}, "mariadb-connector-c-3.4.13 is not reviewed"),
        ("a newer Oniguruma", {}, {api + "kkos/oniguruma/tags?per_page=100": [{"name": "v6.9.8"}, {"name": "v6.9.10"}, {"name": "v6.9.9"}]}, "oniguruma-6.9.10 is not reviewed"),
        ("tags without ours", {}, {api + "kkos/oniguruma/tags?per_page=100": [{"name": "6.9.8-final"}]}, "no tag for Oniguruma 6.9.8"),
        ("a fix in our line behind a reviewed later line", {REVIEWED: GOOD + "mariadb-connector-c-4.0.0 Another API.\n"}, {api + "mariadb-corporation/mariadb-connector-c/tags?per_page=100": [{"name": "v4.0.0"}, {"name": "v3.4.13"}, {"name": "v3.4.12"}]}, "mariadb-connector-c-3.4.13 is not reviewed"),
        ("a later line that was reviewed", {REVIEWED: GOOD + "mariadb-connector-c-4.0.0 Another API.\n"}, {api + "mariadb-corporation/mariadb-connector-c/tags?per_page=100": [{"name": "v4.0.0"}, {"name": "v3.4.12"}]}, None),
        ("a repository that is archived", {}, {api + "kkos/oniguruma": {"archived": True}}, "archived-kkos/oniguruma is not reviewed"),
        ("an archived repository that was reviewed", {REVIEWED: GOOD + "archived-kkos/oniguruma Debian's tracker is watched instead.\n"}, {api + "kkos/oniguruma": {"archived": True}}, None),
        ("a new CVE in Debian's tracker", {}, {("osv", "libonig"): {"vulns": [{"id": "DEBIAN-CVE-2027-0006", "upstream": ["CVE-2027-0006"]}]}}, "DEBIAN-CVE-2027-0006 is not reviewed"),
        ("Debian's tracker without the package", {}, {("osv", "libonig"): {}}, "no longer knows that package"),
        ("a fix said to be in a version of our own fork", {REVIEWED: GOOD + "GHSA-eeee-eeee-eeee Fixed in shiki-swift 9.9.9.\n"}, {api + "fayazara/shiki-swift/security-advisories?per_page=100": [advisory("GHSA-eeee-eeee-eeee")]}, "has no version to hold that to"),
        ("an OpenSSL line out of support", {}, {"https://endoflife.date/api/openssl.json": [{"cycle": "3.6", "eol": "2026-06-01"}]}, "openssl-3.6-unsupported is not reviewed"),
        ("an OpenSSL line said to have ended", {}, {"https://endoflife.date/api/openssl.json": [{"cycle": "3.6", "eol": True}]}, "openssl-3.6-unsupported is not reviewed"),
        ("no word on our OpenSSL line", {}, {"https://endoflife.date/api/openssl.json": [{"cycle": "4.0", "eol": "2027-05-14"}]}, "nothing for OpenSSL 3.6"),
        ("a library this version does not have yet", {"Vendor/libpq/VERSIONS": None, "Vendor/shiki-swift/VENDORED.md": None}, {"https://www.postgresql.org/versions.json": None, ("osv", "libonig"): None}, None),
        ("a package this version does not have yet", {path: json.dumps({"pins": [{"identity": "sparkle", "state": {"version": "2.11.1"}}]}) for path in LOCKFILES}, {}, None),
        ("a library nobody named", {"Vendor/zlib/VERSIONS": "zlib 1.3\n"}, {}, "Vendor/zlib is not known"),
        ("a package nobody named", {path: new_pin for path in LOCKFILES}, {}, "The package swift-new is not known"),
        ("a version that cannot be read", {"Vendor/openssl/VERSIONS": "OpenSSL three\n"}, {}, "does not say which OpenSSL"),
        ("two lockfiles that disagree", {LOCKFILES[1]: old_pins}, {}, "no single released version"),
    ]
    wrong = 0
    for title, files, changed, expected in cases:
        with tempfile.TemporaryDirectory() as folder:
            tree(folder, files)
            check = Check(folder, answers(changed), today=DAY)
            check.run()
        if expected is None:
            good = not check.failures
        else:
            good = len(check.failures) == 1 and expected in check.failures[0]
        if not good:
            wrong += 1
            print(f"WRONG: {title}: expected {expected!r}, got {check.failures}")
    # A tag is read with the list of what was reviewed since.
    with tempfile.TemporaryDirectory() as folder, tempfile.TemporaryDirectory() as other:
        tree(folder, {REVIEWED: None})
        tree(other)
        here = os.getcwd()
        os.chdir(other)
        try:
            check = Check(folder, answers(), reviewed=REVIEWED, today=DAY)
            passed = check.run()
        finally:
            os.chdir(here)
        if not passed:
            wrong += 1
            print(f"WRONG: a list of reviews from elsewhere: got {check.failures}")
    if wrong:
        return 1
    print(f"Proved: {len(cases) + 1} cases.")
    return 0


def main(arguments):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--prove", action="store_true")
    parser.add_argument("--root", default=ROOT)
    parser.add_argument("--reviewed")
    parser.add_argument("--title")
    options = parser.parse_args(arguments)
    if options.prove:
        return prove()
    check = Check(options.root, fetch, reviewed=options.reviewed)
    passed = check.run()
    report(check, f"Libraries built into the app, in {options.title or os.path.basename(os.path.abspath(options.root))}")
    return 0 if passed else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
