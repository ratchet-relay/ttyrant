import AppKit
import DatabaseDriver
import PostgresDriver
import Testing
import TTYrantKit
@testable import TTYrantUI

/// The keys that do the same in every editor of code, the list of completions
/// and undo among them. A new editor goes in `Editor`, and is held to all of
/// this. Where a language decides, `Editor` says what.
@MainActor
@Suite struct CodeEditorKeysTests {
    enum Editor: CaseIterable {
        case sql, bash
        /// A language made up for tests, registered as a plugin's would be.
        case words
        /// A language read with a grammar, which colors and lists nothing.
        case c
        /// A script where bash is not registered, which is plain text.
        case plain

        /// Those that list completions.
        static let listing: [Editor] = [.sql, .bash, .words]

        /// Whether Return writes the completion that is selected.
        var returnAccepts: Bool { self == .sql || self == .words }
        /// Whether Tab asks for completions when none are listed.
        var tabAsks: Bool { self == .bash || self == .words }
        /// Whether the only completion is written at once when asked for.
        var fillsInOnlyOne: Bool { self == .bash }
        /// Typed, it lists more than one completion.
        var some: String { self == .sql ? "select * from ord" : self == .bash ? "di" : "ord" }
        /// Typed after that, another word that lists some.
        var another: String { self == .sql ? ", ord" : self == .bash ? "; di" : " ord" }
        /// Typed, it lists one completion, which makes it `whole`.
        var one: String { self == .sql ? "select * from order_" : self == .bash ? "dis" : "order_" }
        var whole: String { self == .sql ? "select * from order_totals" : self == .bash ? "disown" : "order_totals" }
    }

    /// Fills a window, which has to stay for as long as the view is used.
    @MainActor private final class Shown {
        let view: CodeTextView
        let window: NSWindow
        /// What gave the view its language, which reads from it.
        private let language: AnyObject?

        /// One that `completes` has what its list needs: a font, colors and
        /// names. `beside` puts it in the window of another, as two tabs are.
        init(_ editor: Editor, completes: Bool = false, beside other: Shown? = nil) {
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 600, height: 300))
            switch editor {
            case .sql:
                let sql = SQLEditing()
                if completes {
                    let tables = ["orders", "order_totals", "customers"].map { CatalogNode(name: $0, kind: "table") }
                    sql.names = {
                        .init(catalog: [CatalogNode(name: "public", kind: "schema", children: tables)], schema: "public", database: "app")
                    }
                    sql.dialect = PostgresDriver().dialect
                }
                (view, language) = (sql.editor, sql)
            case .bash:
                // Without the names of a shell: only what bash itself has.
                let bash = BashEditing()
                (view, language) = (bash.editor, bash)
            case .words:
                let languages = EditorLanguages()
                languages.register(.words) { .words($0) }
                (view, language) = (CodeTextView(), nil)
                view.language = languages.language(.words, WordsCompleter())
            case .c:
                (view, language) = (CodeTextView(), nil)
                view.language = EditorLanguages.withC.language("c")
            case .plain:
                let bash = BashEditing(languages: EditorLanguages())
                (view, language) = (bash.editor, bash)
            }
            view.fill(scroll)
            if completes {
                let colors = EditorColors(Appearance())
                view.look = .init(font: .monospacedSystemFont(ofSize: 12, weight: .regular), text: colors.text, colors: colors)
            }
            if let other, let above = other.view.enclosingScrollView {
                window = other.window
                let both = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 600))
                window.setContentSize(both.frame.size)
                window.contentView = both
                above.setFrameOrigin(NSPoint(x: 0, y: 300))
                both.addSubview(above)
                both.addSubview(scroll)
            } else {
                window = NSWindow(contentRect: scroll.frame, styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = scroll
            }
            window.makeFirstResponder(view)
        }

        var list: CompletionPopup { view.completions }
        var titles: [String] { list.completion?.items.map(\.title) ?? [] }

        func onEdit(_ told: @escaping () -> Void) {
            view.onEdit = told
        }

        /// A key for each character.
        func type(_ text: String) {
            for character in text { view.insertText(String(character), replacementRange: NSRange(location: NSNotFound, length: 0)) }
        }

        /// As the Edit menu asks: of whoever has the keyboard.
        func menu(_ action: String) {
            _ = window.firstResponder?.tryToPerform(Selector((action)), with: nil)
            nextEvent()
        }

        /// The end of a key's event, which ends what is undone as one.
        func nextEvent() { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }

        /// What the text is with `text` written for the word being completed.
        func written(_ text: String) -> String? {
            list.completion.map { (view.string as NSString).replacingCharacters(in: $0.range, with: text) }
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

        @discardableResult
        func press(_ key: Selector) -> String {
            view.doCommand(by: key)
            nextEvent()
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
    private static let tab = #selector(NSResponder.insertTab(_:))
    private static let escape = #selector(NSResponder.cancelOperation(_:))
    private static let up = #selector(NSResponder.moveUp(_:))
    private static let down = #selector(NSResponder.moveDown(_:))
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

    // MARK: The list of completions

    @Test(arguments: Editor.listing)
    func theArrowsGoThroughTheListAndRound(_ kind: Editor) {
        let editor = Shown(kind, completes: true)
        editor.type(kind.some)
        let titles = editor.titles
        #expect(titles.count > 1 && editor.list.selected?.title == titles.first)
        let cursor = editor.view.selectedRange()
        editor.press(Self.up)
        #expect(editor.list.selected?.title == titles.last)
        editor.press(Self.down)
        #expect(editor.list.selected?.title == titles.first)
        editor.press(Self.down)
        #expect(editor.list.selected?.title == titles[1])
        // The cursor stays in its line.
        #expect(editor.view.selectedRange() == cursor && editor.view.string == kind.some)
    }

    @Test(arguments: Editor.listing)
    func escapeSendsTheListAwayUntilAnotherWord(_ kind: Editor) {
        let editor = Shown(kind, completes: true)
        editor.type(String(kind.some.dropLast()))
        #expect(editor.list.isOpen)
        editor.press(Self.escape)
        #expect(!editor.list.isOpen)
        // More of the same word.
        editor.type(String(kind.some.suffix(1)))
        #expect(!editor.list.isOpen && editor.view.string == kind.some)
        editor.type(kind.another)
        #expect(editor.list.isOpen)
    }

    @Test(arguments: Editor.listing)
    func tabWritesWhatIsSelected(_ kind: Editor) throws {
        let editor = Shown(kind, completes: true)
        editor.type(kind.some)
        let second = try #require(editor.list.completion?.items.dropFirst().first)
        let written = try #require(editor.written(second.text))
        editor.press(Self.down)
        editor.press(Self.tab)
        #expect(editor.view.string == written && !editor.list.isOpen)
    }

    @Test(arguments: Editor.listing)
    func returnWritesWhatIsSelectedWhereTheLanguageSaysSo(_ kind: Editor) throws {
        let editor = Shown(kind, completes: true)
        editor.type(kind.some)
        let first = try #require(editor.list.selected)
        let written = try #require(editor.written(first.text))
        editor.press(Self.newline)
        #expect(editor.view.string == (kind.returnAccepts ? written : kind.some + "\n"))
        #expect(!editor.list.isOpen)
    }

    @Test(arguments: Editor.listing)
    func whatIsWrittenForAWordIsUndoneByItself(_ kind: Editor) {
        let editor = Shown(kind, completes: true)
        editor.type(kind.some)
        editor.nextEvent()
        editor.press(Self.tab)
        #expect(editor.view.string != kind.some)
        #expect(editor.undo() == kind.some)
    }

    @Test(arguments: Editor.listing)
    func theListClosesWhenTheCursorOrTheKeyboardLeaves(_ kind: Editor) {
        let editor = Shown(kind, completes: true)
        editor.type(kind.some)
        #expect(editor.list.isOpen)
        editor.view.setSelectedRange(NSRange(location: 0, length: 0))
        #expect(!editor.list.isOpen)
        editor.view.setSelectedRange(NSRange(location: kind.some.utf16.count, length: 0))
        #expect(!editor.list.isOpen)
        editor.type(kind.another)
        #expect(editor.list.isOpen)
        editor.window.makeFirstResponder(nil)
        #expect(!editor.list.isOpen)
    }

    /// Option-Escape or F5.
    @Test(arguments: Editor.listing)
    func askingListsWhatFitsOrWritesTheOnlyOne(_ kind: Editor) {
        let editor = Shown(kind, completes: true)
        editor.type(kind.one)
        #expect(editor.titles.count == 1)
        editor.press(Self.escape)
        #expect(!editor.list.isOpen)
        editor.view.complete(nil)
        if kind.fillsInOnlyOne {
            #expect(editor.view.string == kind.whole && !editor.list.isOpen)
        } else {
            #expect(editor.view.string == kind.one && editor.titles.count == 1)
        }
    }

    @Test(arguments: Editor.listing)
    func tabWithNoListAsksOrIsATab(_ kind: Editor) {
        let editor = Shown(kind, completes: true)
        editor.type(kind.one)
        editor.press(Self.escape)
        editor.press(Self.tab)
        if !kind.tabAsks {
            #expect(editor.view.string == kind.one + "\t" && !editor.list.isOpen)
        } else if kind.fillsInOnlyOne {
            #expect(editor.view.string == kind.whole && !editor.list.isOpen)
        } else {
            #expect(editor.view.string == kind.one && editor.titles.count == 1)
        }
    }

    /// As a script is where bash is not registered.
    @Test func withoutALanguageTheTextIsPlainAndNothingIsListed() {
        let editor = Shown(.plain, completes: true)
        #expect(editor.view.language == nil)
        editor.type("echo \"di")
        #expect(!editor.list.isOpen)
        let whole = NSRange(location: 0, length: editor.view.string.utf16.count)
        var colors = Set<NSColor>()
        editor.view.layoutManager?.enumerateLineFragments(forGlyphRange: whole) { _, _, _, _, _ in }
        for at in 0..<whole.length {
            if let color = editor.view.layoutManager?.temporaryAttribute(.foregroundColor, atCharacterIndex: at, effectiveRange: nil) as? NSColor {
                colors.insert(color)
            }
        }
        #expect(colors.count <= 1)
        editor.view.complete(nil)
        #expect(!editor.list.isOpen && editor.view.string == "echo \"di")
        editor.press(Self.tab)
        #expect(!editor.list.isOpen && editor.view.string == "echo \"di\t")
    }

    /// Only Option-Escape and F5 ask for completions.
    @Test(arguments: Editor.listing)
    func escapeWithNoListLeavesTheTextAsItIs(_ kind: Editor) {
        let editor = Shown(kind, completes: true)
        editor.type(kind.one)
        editor.press(Self.escape)
        editor.press(Self.escape)
        #expect(editor.view.string == kind.one && !editor.list.isOpen)
    }

    // MARK: Undo

    @Test(arguments: Editor.allCases)
    func undoTakesBackOnlyWhatWasTypedInItsEditor(_ kind: Editor) {
        let first = Shown(kind)
        first.type("a")
        first.nextEvent()
        let second = Shown(kind, beside: first)
        second.type("b")
        second.nextEvent()
        second.menu("undo:")
        #expect(second.view.string.isEmpty && first.view.string == "a")
        second.menu("redo:")
        #expect(second.view.string == "b" && first.view.string == "a")
        second.menu("undo:")
        // It has no more of its own.
        second.menu("undo:")
        #expect(first.view.string == "a")
        // The window has nothing of either.
        #expect(first.window.undoManager?.canUndo == false)
    }

    /// As the Edit menu asks: from whoever has the keyboard, up the chain of
    /// responders, where the window has a history too.
    @Test func undoInAQueryTabTakesBackOnlyWhatWasTypedInThatTab() throws {
        let panes = [QueryPane(settings: ["text": ""], appearance: Appearance()), QueryPane(settings: ["text": ""], appearance: Appearance())]
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 800), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let both = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 800))
        window.contentView = both
        for (index, pane) in panes.enumerated() {
            pane.view.frame = NSRect(x: 0, y: index * 400, width: 600, height: 400)
            both.addSubview(pane.view)
        }
        let editors = try panes.map { try #require($0.keyView as? NSTextView) }
        func menu(_ action: String) {
            _ = window.firstResponder?.tryToPerform(Selector((action)), with: nil)
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        for (editor, text) in zip(editors, ["select 1", "select 2"]) {
            #expect(window.makeFirstResponder(editor))
            editor.insertText(text, replacementRange: editor.selectedRange())
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        menu("undo:")
        #expect(editors.map(\.string) == ["select 1", ""])
        // The second tab has no more of its own, and the first keeps its text.
        menu("undo:")
        #expect(editors.map(\.string) == ["select 1", ""])
        menu("redo:")
        #expect(editors.map(\.string) == ["select 1", "select 2"])
        #expect(window.makeFirstResponder(editors[0]))
        menu("undo:")
        #expect(editors.map(\.string) == ["", "select 2"])
        #expect(window.undoManager?.canUndo == false)
    }

    /// Undo and redo change the text without saying so.
    @Test(arguments: Editor.allCases)
    func undoAndRedoTellOfTheChange(_ kind: Editor) {
        let editor = Shown(kind)
        var edits = 0
        editor.onEdit { edits += 1 }
        editor.type("a")
        editor.nextEvent()
        #expect(edits == 1)
        editor.menu("undo:")
        #expect(editor.view.string.isEmpty && edits == 2)
        editor.menu("redo:")
        #expect(editor.view.string == "a" && edits == 3)
    }
}
