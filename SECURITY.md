# Security policy

## Reporting a vulnerability

Please report security problems privately, through GitHub:
[report a vulnerability](https://github.com/ratchet-relay/ttyrant/security/advisories/new).
Don't open a public issue.

Include what you found, how to reproduce it, the TTYrant version, and what an
attacker could do with it. You should get an answer within a week. Once a fix
ships, the advisory is published, with credit to you unless you'd rather not
have it.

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
