#if os(macOS)
import AppKit

// TTYrant: this whole file. What a context menu needs to know about the
// text at a place in the view, and a way to select a part of it.

/// Where a menu that was not asked for with the pointer belongs.
public enum TTYrantMenuPlace: Equatable, Sendable {
    /// A cell on screen, in the view's coordinates: the first selected one,
    /// or with nothing selected the cursor's.
    case cell(CGRect)
    /// The selection, or with nothing selected the cursor, is scrolled out
    /// of view that way.
    case above, below
}

/// The line at a place, its wrapped rows joined.
public struct TTYrantPointedLine: Sendable {
    /// One for each character on screen; an empty cell is a space.
    public let characters: [Character]
    /// Which of them the pointer is on.
    public let index: Int
    /// The target of the OSC 8 hyperlink there, and the characters it covers.
    public let hyperlink: (target: String, range: Range<Int>)?
    /// Where each character is. A row counts the lines trimmed off the top,
    /// so it stays right when output arrives in between.
    fileprivate let cells: [(row: Int, column: Int, width: Int)]
}

extension TerminalView {
    /// Whether the program has asked for mouse clicks.
    public var ttyrantReportsClicks: Bool {
        allowMouseReporting && withTerminal { $0.mouseMode.sendButtonPress() }
    }

    /// The line at a point of the view, or nil when no character is there.
    public func ttyrantLine(at point: NSPoint) -> TTYrantPointedLine? {
        withTerminal { terminal -> TTYrantPointedLine? in
            guard let selection else { return nil }
            let buffer = terminal.displayBuffer
            let hit = calculateMouseHitLocked(at: point).grid
            guard hit.row < buffer.lines.count else { return nil }
            let cells = selection.logicalLineCells(through: hit, in: buffer)
            guard let index = cells.firstIndex(where: {
                $0.row == hit.row && $0.col <= hit.col && hit.col < $0.col + $0.width
            }) else { return nil }

            func target(_ index: Int) -> String? {
                terminal.link(at: .buffer(Position(col: cells[index].col, row: cells[index].row)), mode: .explicitOnly)
            }
            var hyperlink: (target: String, range: Range<Int>)?
            if let link = target(index) {
                var first = index, end = index + 1
                while first > 0, target(first - 1) == link { first -= 1 }
                while end < cells.count, target(end) == link { end += 1 }
                hyperlink = (link, first..<end)
            }
            let top = buffer.linesTop
            return TTYrantPointedLine(
                characters: cells.map { $0.character == "\0" ? " " : $0.character }, index: index, hyperlink: hyperlink,
                cells: cells.map { ($0.row + top, $0.col, $0.width) })
        }
    }

    /// Selects some characters of a line, unless the pointer is on a
    /// selection already: that one stays as it is. Whether they are all
    /// selected in the end.
    public func ttyrantSelect(_ range: Range<Int>, of line: TTYrantPointedLine) -> Bool {
        guard !range.isEmpty, line.cells.indices.contains(range.lowerBound), range.upperBound <= line.cells.count else { return false }
        let isSelected = withTerminal { terminal -> Bool in
            guard let selection else { return false }
            let buffer = terminal.displayBuffer
            let top = buffer.linesTop
            let cells = line.cells[range]
            guard let first = cells.first, let last = cells.last, first.row >= top, last.row - top < buffer.lines.count else { return false }
            func isInSelection(_ cell: (row: Int, column: Int, width: Int)) -> Bool {
                selection.active
                    && selection.selectedColumnsRange(row: cell.row - top, cols: terminal.cols)?.contains(cell.column) == true
            }
            if isInSelection(line.cells[line.index]) { return cells.allSatisfy(isInSelection) }
            selection.setSelection(
                start: Position(col: first.column, row: first.row - top),
                end: Position(col: last.column + last.width, row: last.row - top))
            return true
        }
        invalidateTerminalContents()
        return isSelected
    }

    /// The prompt whose command's output a point of the view is on, as a row
    /// that counts the lines trimmed off the top. On the newest prompt, with
    /// nothing run at it yet, the one before that has output. Nil when there
    /// is no output, no mark, or a full-screen program.
    public func ttyrantPromptWithOutput(at point: NSPoint) -> Int? {
        withTerminal { terminal -> Int? in
            guard !terminal.isCurrentBufferAlternate else { return nil }
            let buffer = terminal.displayBuffer
            func prompt(from row: Int) -> Int? {
                stride(from: row, through: 0, by: -1).first(where: buffer.semanticRowOpensPrompt)
            }
            guard let clicked = prompt(from: calculateMouseHitLocked(at: point).grid.row) else { return nil }
            var found: Int? = clicked
            if buffer.semanticCommandOutputRows(forPromptAt: clicked) == nil {
                guard prompt(from: buffer.lines.count - 1) == clicked else { return nil }
                repeat { found = found.flatMap { prompt(from: $0 - 1) } }
                while found != nil && buffer.semanticCommandOutputRows(forPromptAt: found) == nil
            }
            return found.map { $0 + buffer.linesTop }
        }
    }

    /// Where a menu opened from the keyboard belongs: at the selection, or
    /// with nothing selected at the cursor.
    public var ttyrantKeyboardMenuPlace: TTYrantMenuPlace {
        withTerminal { terminal -> TTYrantMenuPlace in
            let buffer = terminal.displayBuffer
            let top = buffer.yDisp
            guard let size = cellDimension else { return .below }
            let (font, hostPolicy, height) = (fontSet.normal, bidiHostPolicy, frame.height)
            // Where a column of the buffer is drawn: elsewhere on a row of
            // right-to-left text. A point is read back the other way.
            func drawn(_ column: Int, row: Int) -> Int {
                guard let layout = TerminalBidi.layout(
                    row: row, buffer: buffer, cols: terminal.cols, terminal: terminal, font: font,
                    hostPolicy: hostPolicy), layout.logicalToVisualCol.indices.contains(column)
                else { return column }
                return layout.logicalToVisualCol[column]
            }
            /// `column` is one on screen.
            func cell(row: Int, column: Int) -> TTYrantMenuPlace {
                .cell(CGRect(
                    x: CGFloat(column) * size.width, y: height - CGFloat(row - top + 1) * size.height,
                    width: size.width, height: size.height))
            }
            let onScreen = max(0, top)..<max(0, min(top + terminal.rows, buffer.lines.count))
            if let selection, selection.active {
                for row in onScreen {
                    if let columns = selection.selectedColumnsRange(row: row, cols: terminal.cols), !columns.isEmpty {
                        // The leftmost selected cell as drawn, which is selected itself.
                        return cell(row: row, column: columns.map { drawn($0, row: row) }.min() ?? columns.lowerBound)
                    }
                }
                return min(selection.start.row, selection.end.row) < top ? .above : .below
            }
            let row = buffer.yBase + buffer.y
            guard onScreen.contains(row) else { return row < top ? .above : .below }
            return cell(row: row, column: drawn(max(0, min(buffer.x, terminal.cols - 1)), row: row))
        }
    }

    /// What the command at a prompt printed, its wrapped rows joined.
    public func ttyrantOutput(ofPrompt row: Int) -> String? {
        withTerminal { terminal -> String? in
            let buffer = terminal.normalBuffer
            guard let rows = buffer.semanticCommandOutputRows(forPromptAt: row - buffer.linesTop) else { return nil }
            return terminal.getText(
                start: Position(col: 0, row: rows.lowerBound), end: Position(col: terminal.cols, row: rows.upperBound),
                buffer: buffer)
        }
    }
}
#endif
