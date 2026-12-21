# SwiftTerm, vendored

This is `Sources/SwiftTerm` from https://github.com/migueldeicaza/SwiftTerm at
tag `v1.99.6` (commit `2ac12e98beadedc67cd56e622285a38f369075b8`), under its MIT
license (`LICENSE`). It is copied here because TTYrant needs changes that
upstream has no public API for.

## What differs from upstream

- `Package.swift` is our own: the library target only, for macOS, with no
  dependencies. Upstream's build tool plugin is gone; the two files it
  generates are checked in under `Sources/SwiftTerm/Generated`.
- A block cursor can be drawn as an outline while the terminal has focus:
  `TerminalView.caretDrawsHollowBlock`. Upstream draws the outline only for a
  terminal without focus.
- The cursor style a program gets back on a cursor reset can be changed after
  the terminal is created: `TerminalView.setDefaultCursorStyle(_:)`, backed by
  `Terminal.defaultCursorStyle`. Upstream fixes it at creation.
- Bold text can be drawn in the regular font: `TerminalView.usesBoldFont`.
  Upstream has no such switch on the Mac.
- The view says whether the program has kitty keyboard reporting on:
  `TerminalView.kittyKeyboardActive`. Upstream keeps the terminal's flags
  internal to the view.
- A delegate that handles some links itself can give the rest to the
  default handling: `TerminalView.requestOpenLinkWithCheckedURL(_:delegate:)`
  is public. Upstream keeps it internal.
- The view can step between shell prompts by their OSC 133 marks:
  `TerminalView.ttyrantScrollToPrompt(forward:)`, in
  `Mac/TTYrantPrompts.swift`. Upstream marks the prompt rows but has no way
  to scroll to them.

Every changed line in the sources is marked with a `TTYrant:` comment, so
`grep -rn "TTYrant:" Sources` lists the whole patch.

## Updating

Copy the new `Sources/SwiftTerm` over this one, regenerate the two files in
`Generated` (build upstream once and take them from its plugin output), and
apply the marked changes again.
