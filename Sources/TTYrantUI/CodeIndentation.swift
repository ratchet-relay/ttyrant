import AppKit
import TTYrantKit

/// The words of a language that open and close a block, for indentation.
/// They are no pairs: `then` stands between `if` and three words that close,
/// and `else` does both. The editor never types one.
@MainActor
struct CodeBlocks {
    struct Word {
        var text: String
        /// Return after it, as the last code of its line, adds one indent.
        var opens = false
        /// Finished as the first thing in a line Return indented, it takes one off.
        var closes = false
        /// It closes only when the nearest line above that is indented less
        /// ends in one of these. Nil for any.
        var after: [String]?
        /// It closes only a block that one of these opened, and lands under
        /// the line that word is in, by the language's `openers`. Nil for
        /// one that takes an indent off without a look at what opened.
        var closing: [String]?
        /// Whether it counts at a place, in UTF-16 units of the text, where
        /// its token cannot say.
        var counts: (@MainActor (_ text: String, _ at: Int) -> Bool)?
    }

    var words: [Word] = []
    var ignoresCase = false
    /// The keys that end a word in the language: before any other, a word
    /// that closes may still become something else, and keeps its indent.
    var ends = " \t;"
    /// What finds the word that opened a block, for words with `closing`.
    var openers: (@MainActor () -> any CodeOpeners)?

    func word(_ text: String) -> Word? {
        words.first { ignoresCase ? $0.text.caseInsensitiveCompare(text) == .orderedSame : $0.text == text }
    }

    /// How long the longest word that closes is, in UTF-16 units.
    var longestClosing: Int { words.lazy.filter(\.closes).map(\.text.utf16.count).max() ?? 0 }

    func isOne(of words: [String], _ text: String) -> Bool {
        words.contains { ignoresCase ? $0.caseInsensitiveCompare(text) == .orderedSame : $0 == text }
    }
}

/// Finds the word that opened the block a line is in. It is given the words
/// of code above the line, from the last back.
@MainActor
protocol CodeOpeners {
    /// How long the longest word is that it needs, in UTF-16 units.
    var longest: Int { get }
    /// Whether this word opened the block. After one that did, it is given no more.
    mutating func isOpener(_ word: String, at range: NSRange, isKeyword: Bool, in text: NSString) -> Bool
}

/// How the editor indents by the blocks of its language. What is code and
/// what is a keyword comes from the tokens: where those are not read yet, a
/// key does what it does without any of this.
extension CodeTextView {
    /// Tabs or spaces and how wide: the language's setting, or the standard
    /// with no language.
    var indent: CodeIndent { language?.indent() ?? .standard }

    private static func isOfWord(_ unit: unichar) -> Bool {
        unit == 95 || (UnicodeScalar(unit).map(CharacterSet.alphanumerics.contains) ?? true)
    }

    /// The word that ends before `end`, within its line.
    private func word(endingAt end: Int) -> NSRange? {
        let text = string as NSString
        var start = end
        while start > 0, Self.isOfWord(text.character(at: start - 1)) { start -= 1 }
        return start < end ? NSRange(location: start, length: end - start) : nil
    }

    // MARK: What opens a block

    /// Whether the last code before the cursor, in its line, opens a block:
    /// an opening bracket, or a word of the language that does. Spaces and
    /// a comment after it are passed over.
    func opensBlock(before cursor: Int) -> Bool {
        guard let language, !hasMarkedText(), case .at(let last) = coloring.document.lastCode(before: cursor) else { return false }
        let document = coloring.document
        for pair in brackets {
            let open = last + 1 - pair.open.utf16.count
            if holds(pair.open, at: open), document.place(at: open) == .code { return true }
        }
        guard let range = word(endingAt: last + 1),
            let word = language.blocks.word((string as NSString).substring(with: range)), word.opens,
            document.isKeyword(at: range.location) == true
        else { return false }
        return word.counts?(string, range.location) ?? true
    }

    // MARK: What closes a block

    /// Whether the line Return indented still starts with what Return
    /// wrote, and with no more: Return among the spaces of a line leaves
    /// some after the cursor.
    private func isStillIndentation(_ made: NSRange) -> Bool {
        let text = string as NSString
        let end = NSMaxRange(made)
        guard made.length > 0, end <= text.length,
            text.lineRange(for: NSRange(location: made.location, length: 0)).location == made.location,
            end == text.length || ![32, 9].contains(text.character(at: end))
        else { return false }
        return (made.location..<end).allSatisfy { [32, 9].contains(text.character(at: $0)) }
    }

    /// A closing bracket typed as the first thing in a line Return indented:
    /// the line loses one indent as the bracket is written, where it is code.
    /// False anywhere else, with nothing done.
    func typeClosing(_ typed: String) -> Bool {
        let selected = selectedRange()
        guard let made = indented, typed.count == 1, actsOnPairs, selected == NSRange(location: NSMaxRange(made), length: 0),
            isStillIndentation(made), let pair = brackets.first(where: { $0.close == typed }),
            coloring.document.place(of: pair.close, at: selected.location) == .code
        else { return false }
        let text = string as NSString
        let last = indent.lastIndent(of: made, in: text)
        let rest = text.substring(with: NSRange(location: made.location, length: made.length - last)) + pair.close
        return change(
            made, to: rest, selecting: NSRange(location: made.location + rest.utf16.count, length: 0), typed: pair.close.first)
    }

    /// A key follows that cannot go on with a word. When the word before the
    /// cursor closes a block and is the first thing in a line Return
    /// indented, the line loses one indent, or goes back to the line that
    /// opened the block where the language can tell, as a change of its own.
    /// `key` is what is typed, or nil for Return and Tab.
    func finishClosingWord(before key: String? = nil) {
        guard let made = indented, let blocks = language?.blocks else { return }
        // Return and Tab end a word in any language.
        if let key, key.count != 1 || !blocks.ends.contains(key) { return }
        let selected = selectedRange()
        let start = NSMaxRange(made)
        // Further on than any word is long, there is nothing to look at: most keys end here.
        guard selected.length == 0, selected.location > start,
            selected.location - start <= blocks.longestClosing, actsOnPairs, isStillIndentation(made),
            word(endingAt: selected.location) == NSRange(location: start, length: selected.location - start),
            let word = blocks.word((string as NSString).substring(with: NSRange(location: start, length: selected.location - start))),
            word.closes, coloring.document.isKeyword(at: start) == true, word.counts?(string, start) ?? true,
            word.after.map({ isBelowLine(endingIn: $0, lineAt: made.location, blocks: blocks) }) ?? true
        else { return }
        let last: Int
        if let closing = word.closing {
            guard let found = indentToOpener(among: closing, from: made, blocks: blocks) else { return }
            last = found
        } else {
            last = indent.lastIndent(of: made, in: string as NSString)
        }
        change(
            NSRange(location: start - last, length: last), to: "",
            selecting: NSRange(location: selected.location - last, length: 0), quiet: true)
    }

    /// How much of the end of `made` goes for its line to be under the one
    /// with the word that opened its block. Nil when none of `words` did, and
    /// when the line is no further in than that one.
    private func indentToOpener(among words: [String], from made: NSRange, blocks: CodeBlocks) -> Int? {
        guard var openers = blocks.openers?() else { return nil }
        let text = string as NSString
        var found: NSRange?
        coloring.document.wordsAbove(made.location, longest: openers.longest) { word, range, isKeyword in
            guard openers.isOpener(word, at: range, isKeyword: isKeyword, in: text) else { return true }
            found = range
            return false
        }
        guard let found else { return nil }
        guard blocks.isOne(of: words, text.substring(with: found)) else { return nil }
        let start = text.lineRange(for: NSRange(location: found.location, length: 0)).location
        var end = start
        while end < found.location, [32, 9].contains(text.character(at: end)) { end += 1 }
        let indent = indent
        guard indent.column(of: end, in: text) < indent.column(of: NSMaxRange(made), in: text) else { return nil }
        // Written with other spaces and tabs, the indent Return added is the one that goes.
        guard text.substring(with: made).hasPrefix(text.substring(with: NSRange(location: start, length: end - start))) else {
            return indent.lastIndent(of: made, in: text)
        }
        return made.length - (end - start)
    }

    /// Whether the nearest line above the one at `start` that is indented
    /// less ends in one of `words`, as a keyword.
    private func isBelowLine(endingIn words: [String], lineAt start: Int, blocks: CodeBlocks) -> Bool {
        let text = string as NSString
        let indent = indent
        /// How far in the line's text begins, and where; nil for a line with none.
        func textStart(ofLineAt start: Int) -> (column: Int, end: Int)? {
            var (at, end) = (start, 0)
            text.getLineStart(nil, end: nil, contentsEnd: &end, for: NSRange(location: start, length: 0))
            while at < end, [32, 9].contains(text.character(at: at)) { at += 1 }
            return at < end ? (indent.column(of: at, in: text), end) : nil
        }
        // The line itself may have only its indentation yet.
        var (own, end) = (0, 0)
        text.getLineStart(nil, end: nil, contentsEnd: &end, for: NSRange(location: start, length: 0))
        var at = start
        while at < end, [32, 9].contains(text.character(at: at)) { at += 1 }
        own = indent.column(of: at, in: text)
        var line = start
        while line > 0 {
            line = text.lineRange(for: NSRange(location: line - 1, length: 0)).location
            guard let above = textStart(ofLineAt: line), above.column < own else { continue }
            guard case .at(let last) = coloring.document.lastCode(before: above.end), let range = word(endingAt: last + 1) else {
                return false
            }
            return blocks.isOne(of: words, text.substring(with: range)) && coloring.document.isKeyword(at: range.location) == true
        }
        return false
    }

    // MARK: Tab with lines selected

    /// Adds one indent at the start of each line the selection reaches, as
    /// Shift-Tab takes one off each: from the line it starts in, through each
    /// that starts before its end. A line with nothing in it gets none. One
    /// change, undone by itself, and the same text is selected after it.
    func indentLines(in selected: NSRange) {
        let text = string as NSString
        let one = indent.text
        var starts: [Int] = []
        var line = text.lineRange(for: NSRange(location: selected.location, length: 0))
        while true {
            var end = 0
            text.getLineStart(nil, end: nil, contentsEnd: &end, for: NSRange(location: line.location, length: 0))
            if end > line.location { starts.append(line.location) }
            let next = NSMaxRange(line)
            guard next < NSMaxRange(selected), next > line.location else { break }
            line = text.lineRange(for: NSRange(location: next, length: 0))
        }
        guard !starts.isEmpty else { return }
        breakUndoCoalescing()
        guard shouldChangeText(
            inRanges: starts.map { NSValue(range: NSRange(location: $0, length: 0)) }, replacementStrings: starts.map { _ in one })
        else { return }
        textStorage?.beginEditing()
        for start in starts.reversed() { textStorage?.replaceCharacters(in: NSRange(location: start, length: 0), with: one) }
        textStorage?.endEditing()
        let length = one.utf16.count
        let start = selected.location + starts.filter { $0 <= selected.location }.count * length
        let end = NSMaxRange(selected) + starts.filter { $0 < NSMaxRange(selected) }.count * length
        setSelectedRange(NSRange(location: start, length: end - start))
        didChangeText()
        breakUndoCoalescing()
    }
}
