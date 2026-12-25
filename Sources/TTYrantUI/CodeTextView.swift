import AppKit

/// What the keys do in every editor of code: Return, Shift-Tab, and moving
/// and deleting by the line and the word. An editor adds what is only its own,
/// such as its completions. `CodeEditorKeysTests` holds them all to it.
class CodeTextView: NSTextView {
    private(set) lazy var coloring = CodeColoring(self)
    /// What was selected before the move to the start of a line being made.
    private var movingToLineStart: NSRange?

    /// The line that `location` is in, without its line break.
    func lineOfText(at location: Int) -> NSRange {
        var start = 0
        var end = 0
        (string as NSString).getLineStart(&start, end: nil, contentsEnd: &end, for: NSRange(location: location, length: 0))
        return NSRange(location: start, length: end - start)
    }

    /// For an editor that lists completions.
    func closeCompletions() {}

    // MARK: Indentation

    /// Return starts the new line with the spaces and tabs of this one, up to
    /// the cursor when that is among them.
    override func insertNewline(_ sender: Any?) {
        let cursor = selectedRange().location
        let text = string as NSString
        guard cursor <= text.length, !hasMarkedText() else { return super.insertNewline(sender) }
        var end = text.lineRange(for: NSRange(location: cursor, length: 0)).location
        let start = end
        while end < cursor, [32, 9].contains(text.character(at: end)) { end += 1 }
        guard end > start else { return super.insertNewline(sender) }
        // One change, undone by itself.
        breakUndoCoalescing()
        insertText("\n" + text.substring(with: NSRange(location: start, length: end - start)), replacementRange: selectedRange())
        breakUndoCoalescing()
    }

    /// The spaces that count as one indent, where no tab says so.
    private static let indentWidth = 4

    /// Shift-Tab takes one indent off the cursor's line, or off each line
    /// with something selected.
    override func insertBacktab(_ sender: Any?) {
        guard !hasMarkedText() else { return }
        let text = string as NSString
        let selected = selectedRange()
        var ranges: [NSRange] = []
        var line = text.lineRange(for: NSRange(location: selected.location, length: 0))
        while true {
            let length = Self.firstIndent(of: line, in: text)
            if length > 0 { ranges.append(NSRange(location: line.location, length: length)) }
            let next = NSMaxRange(line)
            guard next < NSMaxRange(selected), next > line.location else { break }
            line = text.lineRange(for: NSRange(location: next, length: 0))
        }
        guard !ranges.isEmpty else { return }
        closeCompletions()
        // One change, undone by itself.
        breakUndoCoalescing()
        guard remove(ranges) else { return }
        func moved(_ at: Int) -> Int {
            at - ranges.reduce(0) { $0 + max(0, min(at, NSMaxRange($1)) - $1.location) }
        }
        let start = moved(selected.location)
        setSelectedRange(NSRange(location: start, length: moved(NSMaxRange(selected)) - start))
        didChangeText()
        breakUndoCoalescing()
    }

    /// How long the first indent of a line is: a tab with the few spaces
    /// before it, or as many spaces as one takes, or those there are.
    private static func firstIndent(of line: NSRange, in text: NSString) -> Int {
        var length = 0
        while length < min(line.length, indentWidth) {
            switch text.character(at: line.location + length) {
            case 9: return length + 1
            case 32: length += 1
            default: return length
            }
        }
        return length
    }

    // MARK: Moving to the start of a line

    // Command-Left is one of these, and the Edit menu's item the other.
    override func moveToLeftEndOfLine(_ sender: Any?) {
        moveToLineStart { super.moveToLeftEndOfLine(sender) }
    }

    override func moveToBeginningOfLine(_ sender: Any?) {
        moveToLineStart { super.moveToBeginningOfLine(sender) }
    }

    override func moveToLeftEndOfLineAndModifySelection(_ sender: Any?) {
        moveToLineStart { super.moveToLeftEndOfLineAndModifySelection(sender) }
    }

    override func moveToBeginningOfLineAndModifySelection(_ sender: Any?) {
        moveToLineStart { super.moveToBeginningOfLineAndModifySelection(sender) }
    }

    /// Stops at the first character after the indentation, or at the start of
    /// the line when it is there already. `move` goes to the start of the row,
    /// which is where it stays in the later rows of a line that wraps.
    private func moveToLineStart(_ move: () -> Void) {
        movingToLineStart = selectedRange()
        defer { movingToLineStart = nil }
        move()
    }

    override func setSelectedRanges(
        _ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting stillSelectingFlag: Bool
    ) {
        super.setSelectedRanges(stoppingAtText(ranges), affinity: affinity, stillSelecting: stillSelectingFlag)
    }

    /// Where a move to the start of a line goes instead. It is changed on its
    /// way, as a selection set after it would forget which end was moving.
    private func stoppingAtText(_ ranges: [NSValue]) -> [NSValue] {
        guard let old = movingToLineStart, ranges.count == 1, var new = ranges.first?.rangeValue, !hasMarkedText()
        else { return ranges }
        // From an empty last line, AppKit goes to the start of the one above.
        let line = lineOfText(at: old.location).location
        if new.location < line { new = NSRange(location: line, length: max(0, NSMaxRange(new) - line)) }
        guard let text = textStart(ofLineAt: new.location), old.location != text else { return [NSValue(range: new)] }
        if new.length == 0 { return [NSValue(range: NSRange(location: text, length: 0))] }
        // A selection made from inside the indentation has no text to stop at.
        guard NSMaxRange(new) > text else { return [NSValue(range: new)] }
        return [NSValue(range: NSRange(location: text, length: NSMaxRange(new) - text))]
    }

    /// Where the text begins in the line that starts at `start`. Nil when no
    /// line does, or it has no indentation, or nothing else.
    private func textStart(ofLineAt start: Int) -> Int? {
        let line = lineOfText(at: start)
        guard line.location == start else { return nil }
        let text = string as NSString
        var at = start
        while at < NSMaxRange(line), [32, 9].contains(text.character(at: at)) { at += 1 }
        return at > start && at < NSMaxRange(line) ? at : nil
    }

    // MARK: Deleting

    /// Takes out `ranges`, in order, as one change that is still to be told of
    /// with `didChangeText`. False when the text may not change.
    func remove(_ ranges: [NSRange]) -> Bool {
        guard shouldChangeText(inRanges: ranges.map { NSValue(range: $0) }, replacementStrings: ranges.map { _ in "" })
        else { return false }
        textStorage?.beginEditing()
        for range in ranges.reversed() { textStorage?.replaceCharacters(in: range, with: "") }
        textStorage?.endEditing()
        return true
    }

    override func deleteToBeginningOfLine(_ sender: Any?) {
        if !deleteWholeLine() { super.deleteToBeginningOfLine(sender) }
    }

    /// Option-Delete stops at a dot or any other mark, so that a table goes
    /// and its schema stays. A mark goes by itself.
    override func deleteWordBackward(_ sender: Any?) {
        let selected = selectedRange()
        guard selected.length == 0, selected.location > 0, !hasMarkedText() else { return super.deleteWordBackward(sender) }
        let start = Self.wordStart(before: selected.location, in: string as NSString)
        let range = NSRange(location: start, length: selected.location - start)
        guard !deleteWithClosing(range), shouldChangeText(in: range, replacementString: "") else { return }
        textStorage?.replaceCharacters(in: range, with: "")
        didChangeText()
    }

    /// Where what Option-Delete takes begins: the spaces before the cursor,
    /// and then a name or one mark. The start of a line is a stop too.
    private static func wordStart(before cursor: Int, in text: NSString) -> Int {
        var at = cursor
        func previous() -> NSRange { text.rangeOfComposedCharacterSequence(at: at - 1) }
        func isOne(_ range: NSRange, _ set: CharacterSet) -> Bool {
            text.substring(with: range).unicodeScalars.contains(where: set.contains)
        }
        while at > 0, isOne(previous(), .whitespaces) { at = previous().location }
        guard at > 0 else { return 0 }
        if isOne(previous(), .newlines) { return at < cursor ? at : previous().location }
        let name = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_"))
        guard isOne(previous(), name) else { return previous().location }
        while at > 0, isOne(previous(), name) { at = previous().location }
        return at
    }

    /// For an editor that writes closing marks: deletes one with its other
    /// half. False when `range` is no such mark, with nothing done.
    func deleteWithClosing(_ range: NSRange) -> Bool { false }
}
