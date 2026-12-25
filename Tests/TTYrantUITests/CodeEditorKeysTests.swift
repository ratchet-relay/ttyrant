import AppKit
import Testing
@testable import TTYrantUI

/// The keys that do the same in every editor of code. A new editor goes in
/// `Editor`, and is held to all of this.
@MainActor
@Suite struct CodeEditorKeysTests {
    enum Editor: CaseIterable { case sql, bash }

    /// Fills a window, which has to stay for as long as the view is used.
    private final class Shown {
        let view: CodeTextView
        let window: NSWindow

        init(_ editor: Editor) {
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 600, height: 300))
            switch editor {
            case .sql:
                let view = QueryTextView()
                view.fill(scroll)
                self.view = view
            case .bash:
                let view = BashTextView()
                view.fill(scroll)
                self.view = view
            }
            window = NSWindow(contentRect: scroll.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = scroll
            window.makeFirstResponder(view)
        }

        /// Presses a key with the cursor at `|`, or with what is in `[` and
        /// `]` selected, and gives the text back in the same way.
        func press(_ key: Selector, in marked: String) -> String {
            let isCursor = marked.contains("|")
            let start = (marked as NSString).range(of: isCursor ? "|" : "[").location
            let end = isCursor ? start : (marked as NSString).range(of: "]").location - 1
            view.string = marked.filter { !"|[]".contains($0) }
            view.setSelectedRange(NSRange(location: start, length: end - start))
            return press(key)
        }

        func press(_ key: Selector) -> String {
            view.doCommand(by: key)
            // The end of the key's event, which ends what is undone as one.
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            return marked
        }

        var marked: String {
            let selected = view.selectedRange()
            let text = NSMutableString(string: view.string)
            if selected.length > 0 { text.insert("]", at: NSMaxRange(selected)) }
            text.insert(selected.length > 0 ? "[" : "|", at: selected.location)
            return text as String
        }

        func undo() -> String {
            view.undoManager?.undo()
            return view.string
        }
    }

    private static let newline = #selector(NSResponder.insertNewline(_:))
    private static let backtab = #selector(NSResponder.insertBacktab(_:))
    private static let deleteWord = #selector(NSResponder.deleteWordBackward(_:))
    // Command-Left is the first of each, and the Edit menu's item the other.
    private nonisolated static let toLineStart = [
        #selector(NSResponder.moveToLeftEndOfLine(_:)), #selector(NSResponder.moveToBeginningOfLine(_:)),
    ]
    private nonisolated static let selectToLineStart = [
        #selector(NSResponder.moveToLeftEndOfLineAndModifySelection(_:)),
        #selector(NSResponder.moveToBeginningOfLineAndModifySelection(_:)),
    ]

    // MARK: Return

    @Test(arguments: Editor.allCases)
    func returnKeepsTheIndentation(_ kind: Editor) {
        let editor = Shown(kind)
        for indent in ["    ", "\t", "\t  ", "  \t "] {
            #expect(editor.press(Self.newline, in: "1,\n\(indent)2,|") == "1,\n\(indent)2,\n\(indent)|")
        }
        // Inside the indentation, what is before the cursor.
        #expect(editor.press(Self.newline, in: "\t  | x") == "\t  \n\t  | x")
        #expect(editor.press(Self.newline, in: "|    x") == "\n|    x")
        // Spaces further on are no indentation, nor are those of another line.
        #expect(editor.press(Self.newline, in: "1  |2") == "1  \n|2")
        #expect(editor.press(Self.newline, in: "  1,\n2|") == "  1,\n2\n|")
        // A selection is replaced.
        #expect(editor.press(Self.newline, in: "  1[23]") == "  1\n  |")
    }

    @Test(arguments: Editor.allCases)
    func returnIsUndoneByItself(_ kind: Editor) {
        let editor = Shown(kind)
        editor.view.string = "  1"
        editor.view.setSelectedRange(NSRange(location: 3, length: 0))
        editor.view.insertText("2", replacementRange: editor.view.selectedRange())
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        #expect(editor.press(Self.newline) == "  12\n  |")
        editor.view.insertText("3", replacementRange: editor.view.selectedRange())
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        #expect(editor.undo() == "  12\n  ")
        // The line break and its indentation are one step.
        #expect(editor.undo() == "  12")
    }

    // MARK: Shift-Tab

    @Test(arguments: Editor.allCases)
    func shiftTabTakesOneIndentOff(_ kind: Editor) {
        let editor = Shown(kind)
        for (before, after) in [
            ("a\n        b|c", "a\n    b|c"), ("\t\tb|", "\tb|"), ("  b|", "b|"), ("  \t  b|", "  b|"), ("      b|", "  b|"),
            // The cursor among the spaces, or before them.
            ("      | b", "  | b"), ("  |    b", "|  b"), ("|    b", "|b"),
            // With no indent nothing changes.
            ("    a\nb|", "    a\nb|"), ("|", "|"),
            // Each selected line, but not one the selection only reaches the start of.
            ("    a\n    b[b\n\n\tc\nd\n      e]e\n    f", "    a\nb[b\n\nc\nd\n  e]e\n    f"), ("[    a\n]    b", "[a\n]    b"),
        ] { #expect(editor.press(Self.backtab, in: before) == after, "\(before)") }
    }

    @Test(arguments: Editor.allCases)
    func shiftTabIsUndoneByItself(_ kind: Editor) {
        let editor = Shown(kind)
        editor.view.string = "    a\n    b"
        editor.view.setSelectedRange(NSRange(location: 11, length: 0))
        editor.view.insertText("c", replacementRange: editor.view.selectedRange())
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        editor.view.selectAll(nil)
        #expect(editor.press(Self.backtab) == "[a\nbc]")
        #expect(editor.undo() == "    a\n    bc")
    }

    // MARK: Command-Left

    @Test(arguments: Editor.allCases, toLineStart)
    func theStartOfALineIsItsTextAndThenItsIndentation(_ kind: Editor, _ key: Selector) {
        let editor = Shown(kind)
        for indent in ["    ", "\t", "  \t "] {
            let (text, start) = ("1,\n\(indent)|2, 3", "1,\n|\(indent)2, 3")
            #expect(editor.press(key, in: "1,\n\(indent)2, |3") == text)
            #expect(editor.press(key) == start)
            #expect(editor.press(key) == text)
        }
        // From inside the indentation as well.
        #expect(editor.press(key, in: "1\n   | 2") == "1\n    |2")
        // Without indentation, or with nothing else.
        for (before, after) in [
            ("12|3", "|123"), ("|", "|"), ("1\n|", "1\n|"), ("1\n   | \n2", "1\n|    \n2"), ("    |", "|    "),
        ] { #expect(editor.press(key, in: before) == after, "\(before)") }
    }

    @Test(arguments: Editor.allCases, selectToLineStart)
    func selectingToTheStartOfALineStopsAtItsText(_ kind: Editor, _ key: Selector) {
        let editor = Shown(kind)
        for indent in ["    ", "\t", "  \t "] {
            let (text, start) = ("1,\n\(indent)[2, ]3", "1,\n[\(indent)2, ]3")
            #expect(editor.press(key, in: "1,\n\(indent)2, |3") == text)
            #expect(editor.press(key) == start)
            #expect(editor.press(key) == text)
            // The end that moved is the one that goes on moving.
            #expect(editor.press(#selector(NSResponder.moveRightAndModifySelection(_:))) == "1,\n\(indent)2[, ]3")
            // The end of the indentation is no place to select back to.
            #expect(editor.press(key, in: "1,\n\(indent)|2") == "1,\n[\(indent)]2")
            #expect(editor.press(key) == "1,\n[\(indent)]2")
        }
        #expect(editor.press(key, in: "1\n|") == "1\n|")
        #expect(editor.press(key, in: "1\n2[3\n4]") == "1\n[23\n4]")
    }

    // MARK: Option-Delete

    @Test(arguments: Editor.allCases)
    func optionDeleteStaysInItsLine(_ kind: Editor) {
        let editor = Shown(kind)
        #expect(editor.press(Self.deleteWord, in: "x {\n    cd /Apps/;\n\t|\n}") == "x {\n    cd /Apps/;\n|\n}")
        for left in ["cd /Apps/;|\n}", "cd /Apps/|\n}", "cd /Apps|\n}", "cd /|\n}", "cd |\n}", "    |\n}", "x {\n|\n}", "x {|\n}"] {
            #expect(editor.press(Self.deleteWord).hasSuffix(left), "\(left)")
        }
        #expect(editor.press(Self.deleteWord, in: "1[23]4") == "1|4")
        #expect(editor.press(Self.deleteWord, in: "|1") == "|1")
    }

    // Command-Delete is in `LineDeletingTests`.

    @Test(arguments: Editor.allCases)
    func findingGoesAlongWithTyping(_ kind: Editor) {
        let editor = Shown(kind)
        #expect(editor.view.usesFindBar && editor.view.isIncrementalSearchingEnabled)
    }
}
