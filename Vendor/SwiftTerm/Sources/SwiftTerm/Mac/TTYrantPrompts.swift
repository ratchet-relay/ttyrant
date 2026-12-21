#if os(macOS)
import Foundation

// TTYrant: this whole file. Steps the view from one shell prompt to the
// next, by the OSC 133 marks the shell leaves in the buffer, read under the
// terminal's lock.
extension TerminalView {
    /// Scrolls so that the prompt before (or after) the top of the view is
    /// the view's top line. Going forward past the last prompt scrolls to
    /// the bottom. False when there is nowhere to go: no prompt that way, a
    /// full-screen program on the alternate screen, or a shell that leaves
    /// no marks.
    public func ttyrantScrollToPrompt(forward: Bool) -> Bool {
        let target: Int? = withTerminal { terminal in
            guard !terminal.isCurrentBufferAlternate else { return nil }
            let buffer = terminal.displayBuffer
            let top = buffer.yDisp
            let bottom = max(0, buffer.lines.count - buffer.rows)
            if forward {
                var row = top + 1
                while row <= bottom {
                    if buffer.semanticRowOpensPrompt(row) { return row }
                    row += 1
                }
                return top < bottom ? bottom : nil
            }
            var row = min(top, buffer.lines.count) - 1
            while row >= 0 {
                if buffer.semanticRowOpensPrompt(row) { return row }
                row -= 1
            }
            return nil
        }
        guard let target else { return false }
        scrollTo(row: target)
        return true
    }

    /// The buffer row at the top of the view.
    public var ttyrantTopRow: Int { withTerminal { $0.displayBuffer.yDisp } }
}
#endif
