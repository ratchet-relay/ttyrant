import AppKit

extension NSTextView {
    /// Command-Delete at the start of a line, in every editor of code: the
    /// line goes, and the ones below move up to the cursor. The last one
    /// leaves the cursor at the start of the one above, for the next press to
    /// take that. False anywhere else, where the key does what it does in
    /// any text.
    func deleteWholeLine() -> Bool {
        let cursor = selectedRange()
        guard isEditable, cursor.length == 0, !hasMarkedText() else { return false }
        let text = string as NSString
        var (start, end, contentsEnd) = (0, 0, 0)
        text.getLineStart(&start, end: &end, contentsEnd: &contentsEnd, for: cursor)
        guard cursor.location == start else { return false }
        var range = NSRange(location: start, length: end - start)
        var next = start
        if end == contentsEnd, start > 0 {
            // Nothing below: the line break before it goes along.
            var breaks = 0
            text.getLineStart(&next, end: nil, contentsEnd: &breaks, for: NSRange(location: start - 1, length: 0))
            range = NSRange(location: breaks, length: end - breaks)
        }
        // Each is undone by itself.
        breakUndoCoalescing()
        guard range.length > 0, shouldChangeText(in: range, replacementString: "") else { return true }
        textStorage?.replaceCharacters(in: range, with: "")
        setSelectedRange(NSRange(location: next, length: 0))
        didChangeText()
        breakUndoCoalescing()
        scrollRangeToVisible(selectedRange())
        return true
    }
}
