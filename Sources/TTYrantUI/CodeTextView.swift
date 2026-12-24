import AppKit

/// What every editor of code does with the start of a line.
class CodeTextView: NSTextView {
    /// What was selected before the move to the start of a line being made.
    private var movingToLineStart: NSRange?

    /// The line that `location` is in, without its line break.
    func lineOfText(at location: Int) -> NSRange {
        var start = 0
        var end = 0
        (string as NSString).getLineStart(&start, end: nil, contentsEnd: &end, for: NSRange(location: location, length: 0))
        return NSRange(location: start, length: end - start)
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
        guard let old = movingToLineStart, ranges.count == 1, let new = ranges.first?.rangeValue, !hasMarkedText(),
            let text = textStart(ofLineAt: new.location), old.location != text
        else { return ranges }
        if new.length == 0 { return [NSValue(range: NSRange(location: text, length: 0))] }
        // A selection made from inside the indentation has no text to stop at.
        guard NSMaxRange(new) > text else { return ranges }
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

    override func deleteToBeginningOfLine(_ sender: Any?) {
        if !deleteWholeLine() { super.deleteToBeginningOfLine(sender) }
    }
}
