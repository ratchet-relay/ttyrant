import AppKit
import TTYrantKit

/// A language, as an editor of code needs it: how its text is read, and
/// objects that answer what can be written at the cursor. It is made for one
/// editor, which never asks which language it has.
@MainActor
struct EditorLanguage {
    /// The name it registers under.
    var id: String
    /// Without one the text stays plain.
    var syntax: CodeSyntax?
    /// Without one there is no list of completions.
    var completer: (any CodeCompleter)?
    /// Without one there is no hint of what a call takes.
    var hinter: (any CodeHinter)?
    /// Without one nothing is marked as wrong while the text is written.
    var checker: (any CodeChecker)?
    /// What opens and closes in it: the brackets the editor closes, steps
    /// over and deletes together, and the quotes that go around a selection.
    /// With none, the editor does nothing of the kind.
    var pairs = CodePair.standard
    /// The words that open and close a block, for indentation. Every bracket
    /// of `pairs` opens and closes one with nothing said here.
    var blocks = CodeBlocks()
    /// Tabs or spaces, and how wide: the user's setting for this language,
    /// asked at each key. The registry gives it to the languages it makes.
    var indent: () -> CodeIndent = { .standard }
    /// Whether Return writes the completion that is selected, as Tab always does.
    var returnAccepts = false
    /// Whether Tab asks for completions where none are listed.
    var tabAsks = false
    /// Whether the only completion is written at once when it was asked for.
    var fillsInOnlyOne = false
}

/// What an editor asks a language's completer.
struct CodeRequest {
    var text: String
    /// In UTF-16 units. Nothing is selected.
    var cursor: Int
    /// Of the text: an answer for another one is dropped.
    var version: Int
    /// The one character just typed. Nil after any other change to the text,
    /// and when the list is asked for.
    var typed: Character?
    /// A key asks for the list now: Option-Escape, F5 or Tab.
    var asks = false
    /// The list was asked for, now or when the one that is open was.
    var isAsked = false
    var isListOpen = false
}

enum CodeAnswer {
    /// The cursor is at nothing that is completed. The list closes, one that
    /// was sent away may come back, and a key that asked does what it does
    /// anywhere else: Tab is a tab.
    case notHere
    /// Nothing fits what is typed. The list closes.
    case nothing
    case found(CodeCompletions)
    /// It takes a while: `later` is called with it.
    case pending
    /// Not after this change: the list stays as it is.
    case unchanged
}

@MainActor
protocol CodeCompleter: AnyObject {
    /// What can be written at the cursor. `later` is for what takes long to
    /// find out, such as what is in a folder. It can be called any number of
    /// times, also after an answer was given: the editor drops what comes for
    /// a text or a cursor that has moved on.
    func complete(_ request: CodeRequest, later: @escaping @MainActor (CodeAnswer) -> Void) -> CodeAnswer
    /// The editor has the keyboard: the time to start what takes long.
    func prepare()
}

extension CodeCompleter {
    func prepare() {}
}

@MainActor
protocol CodeHinter: AnyObject {
    /// What the call around the cursor takes, or nil outside of one. It is
    /// asked for with every key, so it answers at once.
    func hint(at cursor: Int, in text: String) -> CodeHint?
}
