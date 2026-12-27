import AppKit
import TTYrantKit

/// Two texts of a language that belong together: one opens, the other closes.
/// A language gives its pairs as data, and the editor does the same with
/// them in every language.
struct CodePair {
    enum Kind {
        /// Closed as it is typed, stepped over, deleted together, split by Return.
        case bracket
        /// Goes around a selection, and nothing more.
        case quote
        /// Words that open and close a block, such as `do` and `done`.
        /// Nothing is typed, stepped over or deleted for them.
        case block
    }

    var open: String
    var close: String
    var kind: Kind

    /// What a language has when it says nothing else.
    static let standard = [
        CodePair(open: "(", close: ")", kind: .bracket), CodePair(open: "[", close: "]", kind: .bracket),
        CodePair(open: "{", close: "}", kind: .bracket), CodePair(open: "'", close: "'", kind: .quote),
        CodePair(open: "\"", close: "\"", kind: .quote), CodePair(open: "`", close: "`", kind: .quote),
    ]
}

/// What the editor does with the brackets of its language. Each needs one
/// selected range and no text being composed, and what is a string or a
/// comment comes from the tokens: where those are not read yet, a key does
/// what it does without any of this.
extension CodeTextView {
    private var brackets: [CodePair] { language?.pairs.filter { $0.kind == .bracket } ?? [] }
    private var actsOnPairs: Bool { selectedRanges.count == 1 && !hasMarkedText() }

    private func holds(_ text: String, at location: Int) -> Bool {
        let all = string as NSString
        let length = text.utf16.count
        return location >= 0 && location + length <= all.length
            && all.substring(with: NSRange(location: location, length: length)) == text
    }

    /// One typed character that is of a pair: it goes around a selection,
    /// steps over the closing one that was added, or gets its closing one.
    /// False when it is to be typed as any other.
    func typeInPair(_ typed: String) -> Bool {
        guard let pairs = language?.pairs, !pairs.isEmpty, typed.count == 1, actsOnPairs else { return false }
        let selected = selectedRange()
        if selected.length > 0 {
            guard let pair = pairs.first(where: { $0.kind != .block && $0.open == typed }) else { return false }
            return wrap(selected, in: pair)
        }
        if let pair = brackets.first(where: { $0.close == typed }), stepOver(pair, at: selected.location) { return true }
        if let pair = brackets.first(where: { $0.open == typed }) { return close(pair, at: selected.location) }
        return false
    }

    /// Writes the pair with the cursor between its brackets, where the
    /// opening one is code and nothing follows that it would be put around.
    private func close(_ pair: CodePair, at cursor: Int) -> Bool {
        let text = string as NSString
        if cursor < text.length {
            let next = text.character(at: cursor)
            // The end of the line, a space, a tab, `,` and `;`.
            let isFree = [10, 13, 0x85, 0x2028, 0x2029, 32, 9, 44, 59].contains(next)
            let closes = language?.pairs.contains { pair in
                switch pair.kind {
                case .bracket: pair.close.utf16.first == next
                // The quote that ends the string the cursor is in, as in bash's `"a $(…)"`.
                case .quote: pair.close.utf16.first == next && coloring.document.endsText(at: cursor) == true
                case .block: false
                }
            }
            guard isFree || closes == true else { return false }
        }
        // As it would be once typed: the end of a string cannot say, and
        // bash's `$` is only code with the `(` after it.
        guard coloring.document.place(of: pair.open, at: cursor) == .code else { return false }
        let length = pair.open.utf16.count
        return change(
            NSRange(location: cursor, length: 0), to: pair.open + pair.close,
            selecting: NSRange(location: cursor + length, length: 0), typed: pair.open.first
        ) { added.add(.init(open: cursor, close: cursor + length)) }
    }

    /// Moves past the closing bracket at the cursor, once, when it was added
    /// and is the one that closes what its opening one opened: not from
    /// inside a string or a comment that the opening one is outside of.
    private func stepOver(_ pair: CodePair, at cursor: Int) -> Bool {
        guard let found = added.pair(closingAt: cursor) else { return false }
        guard holds(pair.open, at: found.open), holds(pair.close, at: found.close) else {
            // Another pair's, or no longer there.
            if !brackets.contains(where: { holds($0.open, at: found.open) && holds($0.close, at: found.close) }) {
                added.forget(openingAt: found.open)
            }
            return false
        }
        let document = coloring.document
        guard document.isInText(at: found.close, apartFrom: found.open) == false else { return false }
        let text = string as NSString
        let (opens, closes) = (pair.open.utf16.first, pair.close.utf16.first)
        var depth = 0
        for at in (found.open + pair.open.utf16.count)..<found.close {
            let unit = text.character(at: at)
            guard unit == opens || unit == closes, document.isInText(at: at, apartFrom: found.open) == false else { continue }
            depth += unit == opens ? 1 : -1
        }
        guard depth == 0 else { return false }
        added.pass(closingAt: cursor)
        // The letters before it are undone without what comes after.
        breakUndoCoalescing()
        setSelectedRange(NSRange(location: cursor + pair.close.utf16.count, length: 0))
        scrollRangeToVisible(selectedRange())
        return true
    }

    /// Puts the pair around what is selected, which stays selected. In a
    /// string or a comment too: with a selection it is asked for.
    private func wrap(_ selected: NSRange, in pair: CodePair) -> Bool {
        let inside = (string as NSString).substring(with: selected)
        let length = pair.open.utf16.count
        let nested = added.pairs(in: selected)
        return change(
            selected, to: pair.open + inside + pair.close,
            selecting: NSRange(location: selected.location + length, length: selected.length), typed: pair.open.first
        ) {
            for pair in nested { added.add(.init(open: pair.open + length, close: pair.close + length, isPassed: pair.isPassed)) }
            if pair.kind == .bracket { added.add(.init(open: selected.location, close: NSMaxRange(selected) + length)) }
        }
    }

    /// Deletes an opening bracket with its closing one, when nothing is
    /// between them, or the closing one was added and is in the same line.
    /// False when `range` is no such bracket, with nothing done.
    func deleteWithClosing(_ range: NSRange) -> Bool {
        let text = string as NSString
        guard actsOnPairs, let pair = brackets.first(where: { $0.open.utf16.count == range.length && holds($0.open, at: range.location) })
        else { return false }
        let (open, after) = (range.location, NSMaxRange(range))
        var close: Int?
        if holds(pair.close, at: after) {
            close = after
        } else if let found = added.pair(openingAt: open) {
            if !holds(pair.close, at: found.close) {
                added.forget(openingAt: open)
            } else if text.rangeOfCharacter(from: .newlines, range: NSRange(location: after, length: found.close - after)).location == NSNotFound {
                close = found.close
            }
        }
        guard let close else { return false }
        // One change, so that one undo brings both back.
        let between = NSRange(location: after, length: close - after)
        let nested = added.pairs(in: between)
        change(
            NSRange(location: open, length: close + pair.close.utf16.count - open), to: text.substring(with: between),
            selecting: NSRange(location: open, length: 0)
        ) {
            for pair in nested {
                added.add(.init(open: pair.open - range.length, close: pair.close - range.length, isPassed: pair.isPassed))
            }
        }
        return true
    }

    /// Return between the brackets of an empty pair: the closing one goes on
    /// a line of its own, and the cursor between them, one indent further in.
    /// False anywhere else, with nothing done.
    func splitEmptyPair() -> Bool {
        let selected = selectedRange()
        let cursor = selected.location
        guard actsOnPairs, selected.length == 0,
            let pair = brackets.first(where: { holds($0.open, at: cursor - $0.open.utf16.count) && holds($0.close, at: cursor) }),
            coloring.document.place(at: cursor - pair.open.utf16.count) == .code
        else { return false }
        let text = string as NSString
        let start = text.lineRange(for: NSRange(location: cursor, length: 0)).location
        var end = start
        while end < cursor, [32, 9].contains(text.character(at: end)) { end += 1 }
        let indentation = text.substring(with: NSRange(location: start, length: end - start))
        // A tab, unless the line says spaces. The language's setting is to say.
        let isSpaces = !indentation.isEmpty && !indentation.contains("\t")
        let inner = "\n" + indentation + (isSpaces ? String(repeating: " ", count: Self.indentWidth) : "\t")
        return change(
            NSRange(location: cursor, length: 0), to: inner + "\n" + indentation,
            selecting: NSRange(location: cursor + inner.utf16.count, length: 0))
    }

    /// After a completion that left out a closing bracket because one was
    /// there: the cursor goes past it, as it would have with it written.
    func goPastClosing(_ length: Int) {
        let cursor = selectedRange().location
        guard cursor + length <= (string as NSString).length else { return }
        added.pass(closingAt: cursor)
        setSelectedRange(NSRange(location: cursor + length, length: 0))
        scrollRangeToVisible(selectedRange())
    }
}
