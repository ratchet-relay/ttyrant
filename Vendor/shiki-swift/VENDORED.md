# shiki-swift, vendored

This is `Sources/ShikiCore` and `Sources/COniguruma` from
https://github.com/fayazara/shiki-swift at tag `0.1.2` (commit
`05563c884a83611bfb838a1c90550a1e8e576600`), under its MIT license (`LICENSE`).
It reads a text with a TextMate grammar. It is copied here, and not a package
the build fetches, because it is young, has one author, and holds a copy of
Oniguruma, whose upstream has ended: what the app builds is what is reviewed here.

Only the `GrammarSyntax` target may import `ShikiCore`, so that it can be replaced.

## What it holds

- `ShikiCore` is a port to Swift of `vscode-textmate` 10.0.2 and of parts of
  Shiki 4.4.3, both under the MIT license (`LICENSES/vscode-textmate.txt`,
  `LICENSES/Shiki.txt`).
- `COniguruma` is Oniguruma 6.9.8 (`08d36110c5670c815ad6d6f969e578049d209080`),
  under a 2-clause BSD license (`Sources/COniguruma/LICENSE.txt`), with
  `ShikiOnig.c` and `ShikiOnig.h` of shiki-swift, which follow
  `vscode-oniguruma` 1.7.0 (MIT, `LICENSES/vscode-oniguruma.txt`). Upstream's
  last release was after 6.9.8; this is the one VS Code uses.

## What differs from upstream

- `Package.swift` is our own: those two targets, for macOS. Upstream's other
  libraries (`Shiki` with its grammars and themes, `ShikiUI`, `ShikiDiffs`), its
  tests, scripts and demo app are not here.
- The sources are unchanged.

## What to know before using more of it

Found while it was put in, on 2026-12-26; `GrammarSyntax` guards against each,
and `GrammarSyntaxTests` has a case for each:

- A grammar in which a rule that only lists others is in its own list, by
  whatever way, overflows the stack and ends the process each time it reads
  (`IncludeOnlyRule.collectPatterns`). A grammar that includes itself by its
  own scope name at the top is one of those.
- Without a loop too: it compiles a rule inside a rule by calling itself
  (`RuleFactory.getCompiledRuleID`), so a long chain of rules uses up the
  stack. On 8 MB it gave out between 1,000 and 1,500 rules in a debug build and
  between 4,000 and 5,000 in a release build. The 260 grammars of Shiki go 41
  deep at most.
- A bad pattern throws only when a line first needs it, not when the grammar
  is added.
- A `Grammar` points weakly to its `TextMateRegistry`: once that is gone,
  includes of other grammars are silently missing.
- It stops the process (`preconditionFailure`) where it finds its own state
  wrong, and does not throw there.
