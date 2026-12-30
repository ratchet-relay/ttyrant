# Security policy

## Reporting a vulnerability

Please report security problems privately, through GitHub:
[report a vulnerability](https://github.com/ratchet-relay/ttyrant/security/advisories/new).
Don't open a public issue.

Include what you found, how to reproduce it, the TTYrant version, and what an
attacker could do with it. You should get an answer within a week. Once a fix
ships, the advisory is published, with credit to you unless you'd rather not
have it.

## Writing the advisory

We publish the advisory from the GitHub draft once the fix is out. Fill its
fields this way, so every advisory reads the same and claims only what was
checked.

- **Title** — the condition and then what happens, in one line, not "a bug in
  X". "With setting Y, the app sends Z in the clear" beats "TLS issue".
- **Summary** — a paragraph someone can act on without reading the rest: who is
  affected, under what settings, and what an attacker gets.
- **Description** — the mechanism, step by step, citing the file and line and
  the commit or tag they are from, since lines move between versions. Mark what
  was seen by running it and what was worked out by reading.
- **Proof of concept** — the smallest thing that shows it, run exactly as
  written, with its real output pasted in. Made-up credentials and a local
  listener, never a real host, account or customer's data.
- **Impact** — what an attacker can and cannot do, and the conditions they
  need. Keep what was demonstrated apart from what follows by reasoning.
- **Affected products** — ecosystem `Other`, package `TTYrant`. List only the
  versions that were run; widening the range means reading the source across the
  releases first. The patched field names the release that fixes it.
- **Severity** — a CVSS 3.1 vector that matches the impact. When the worst case
  is reasoned rather than shown, say so and give the lower, demonstrated vector
  too.
- **Weaknesses** — the CWEs that name the defect, not every one that is near it.

Two rules hold across all of them: a claim about the code names the file and
line, a claim about behavior was run; and nothing claims a version that was not
tested.

## Supported versions

Only the latest release gets security fixes. The app checks for updates and
installs them, so staying current is the fix.

## In scope

Some examples of what counts:

- the local socket that Claude Code hooks and extensions talk to: who can
  connect to it and what a connection can make the app do
- permission approval: answering a request that the user didn't approve, or a
  different one from the one shown
- saved database connections and their passwords
- the update path: feed, signature checks and installation
- escape sequences in terminal output that make the app run something, open
  something or leak something

Out of scope: problems in Claude Code, PostgreSQL servers or your shell
themselves, unless TTYrant makes them worse.
