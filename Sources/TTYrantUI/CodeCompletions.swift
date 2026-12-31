import AppKit
import TTYrantKit

/// What can be written for the word at the cursor, in any language: what the
/// list of completions shows.
struct CodeCompletions: Equatable {
    struct Item: Equatable {
        /// What the list shows.
        var title: String
        /// More about it, such as a column's type.
        var detail: String?
        /// What is written in place of what was typed.
        var text: String
        /// How far before the end of that the cursor goes, to be inside a
        /// function's parentheses.
        var caretFromEnd = 0
        /// How far after what is written the cursor goes: past a closing
        /// bracket or quote that was there already, and so is not written.
        var caretPast = 0
        var icon: CodeIcon?
        /// The kind of token its title has the color of; nil is plain text.
        var color: CodeToken.Kind?
        /// The list goes on once it is written, as with what is in a folder.
        var continues = false
        /// Return writes it only once an arrow key has moved in the list, and is a new line before. Tab writes it either way.
        var isGuess = false
    }

    /// The most that is offered; more typing finds the rest.
    static let limit = 200

    /// What was typed of the word so far, in UTF-16 units: replaced on accepting.
    var range: NSRange
    var typed: String
    var items: [Item]
    /// Whether `Home` is another word than `home`.
    var matchesCase = false

    /// Whether accepting would write what is there already.
    func isWritten(_ item: Item) -> Bool {
        matchesCase ? item.text == typed : item.text.caseInsensitiveCompare(typed) == .orderedSame
    }
}

/// The icon before a completion.
struct CodeIcon: Equatable {
    enum Tint: Equatable {
        case color(NSColor)
        /// That of a kind of token, in the theme.
        case token(CodeToken.Kind)
        /// The text's color, fainter.
        case faint
    }

    var icon: Icon
    var tint: Tint

    func color(in colors: EditorColors) -> NSColor {
        switch tint {
        case .color(let color): color
        case .token(let kind): colors.color(kind)
        case .faint: colors.text.withAlphaComponent(0.55)
        }
    }
}
