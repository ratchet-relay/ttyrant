#if os(macOS)
import Foundation

// TTYrant: this whole file. The main screen's text with its colors, read
// under the terminal's lock, so a closed tab can be drawn again when it is
// reopened.
extension TerminalView {
    /// The last `maxLines` lines of the main screen and its scrollback, up
    /// to the line above the cursor (the live prompt, which the new shell
    /// draws itself), as text with SGR sequences: fed to a terminal, it
    /// draws them again. Lines the terminal wrapped are joined, so they
    /// wrap again at the new width. Nil when there is nothing.
    public func ttyrantTranscript(maxLines: Int) -> String? {
        withTerminal { terminal in
            let buffer = terminal.normalBuffer
            let end = min(buffer.yBase + buffer.y, buffer.lines.count)
            var start = max(0, end - maxLines)
            // Begin on a line of its own, not on the rest of a wrapped one.
            while start > 0 && buffer.lines[start].isWrapped { start -= 1 }
            guard start < end else { return nil }

            var text = ""
            var attribute: Attribute?
            for row in start..<end {
                let line = buffer.lines[row]
                let joinsNext = row + 1 < end && buffer.lines[row + 1].isWrapped
                // A line that runs on into the next keeps its every cell:
                // a space at its end is a space between words.
                var last = joinsNext ? line.count - 1 : -1
                if !joinsNext {
                    for col in 0..<line.count {
                        let cell = line[col]
                        if cell.code != 0 && cell.getCharacter() != " " { last = col }
                    }
                }
                if last >= 0 {
                    for col in 0...last {
                        let cell = line[col]
                        // The second cell of a wide character draws nothing.
                        if col > 0, line.getWidth(index: col - 1) == 2, cell.code == 0 { continue }
                        if cell.attribute != attribute {
                            attribute = cell.attribute
                            text += "\u{1b}[\(cell.attribute.sgrParameters())m"
                        }
                        text += cell.code == 0 ? " " : terminal.getText(for: cell)
                    }
                }
                if !joinsNext {
                    if attribute != nil {
                        text += "\u{1b}[0m"
                        attribute = nil
                    }
                    text += "\r\n"
                }
            }
            return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
        }
    }
}
#endif
