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
        /// Those with a language, which has brackets.
        static let bracketed: [Editor] = [.sql, .bash, .words, .c]
        /// Those that have strings and comments.
        static let quoting: [Editor] = [.sql, .bash, .c]

        /// What starts a comment that goes to the end of its line.
        var comment: String { self == .sql ? "-- " : self == .bash ? "# " : "// " }
        /// What a string starts and ends with.
        var quote: String { self == .c ? "\"" : "'" }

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
        let language: AnyObject?

        /// One that `completes` has what its list needs: a font, colors and
        /// names. `beside` puts it in the window of another, as two tabs are.
        /// SQL has a dialect unless it is to have none.
        init(_ editor: Editor, completes: Bool = false, hasDialect: Bool = true, beside other: Shown? = nil) {
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 600, height: 300))
            switch editor {
            case .sql:
                let sql = SQLEditing()
                if completes {
                    let tables = ["orders", "order_totals", "customers"].map { CatalogNode(name: $0, kind: "table") }
                    sql.names = {
                        .init(catalog: [CatalogNode(name: "public", kind: "schema", children: tables)], schema: "public", database: "app")
                    }
                }
                if hasDialect { sql.dialect = PostgresDriver().dialect }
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

        // MARK: With brackets in the text

        /// Sets the text, with the cursor at `¦`, or with what is between
        /// `«` and `»` selected: `[` and `]` are text where brackets are typed.
        func put(_ marked: String) {
            let isCursor = marked.contains("¦")
            let start = (marked as NSString).range(of: isCursor ? "¦" : "«").location
            let end = isCursor ? start : (marked as NSString).range(of: "»").location - 1
            view.string = marked.filter { !"¦«»".contains($0) }
            view.finishReading()
            view.setSelectedRange(NSRange(location: start, length: end - start))
        }

        /// The text, marked as `put` takes it.
        var shown: String {
            let selected = view.selectedRange()
            let text = NSMutableString(string: view.string)
            if selected.length > 0 { text.insert("»", at: NSMaxRange(selected)) }
            text.insert(selected.length > 0 ? "«" : "¦", at: selected.location)
            return text as String
        }

        /// A key for each character, each an event of its own, with the
        /// text read before the next: a grammar reads in slices.
        func typed(_ text: String, in marked: String? = nil) -> String {
            if let marked { put(marked) }
            for character in text {
                view.insertText(String(character), replacementRange: NSRange(location: NSNotFound, length: 0))
                view.finishReading()
                nextEvent()
            }
            return shown
        }

        func pressed(_ key: Selector, in marked: String? = nil) -> String {
            if let marked { put(marked) }
            view.doCommand(by: key)
            view.finishReading()
            nextEvent()
            return shown
        }

        func cursor(_ location: Int) { view.setSelectedRange(NSRange(location: location, length: 0)) }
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

    // MARK: Brackets

    private static let backspace = #selector(NSResponder.deleteBackward(_:))
    private static let delete = #selector(NSResponder.deleteForward(_:))
    private nonisolated static let brackets = [("(", ")"), ("[", "]"), ("{", "}")]
    private nonisolated static let quotes = ["'", "\"", "`"]

    @Test(arguments: Editor.bracketed)
    func anOpeningBracketGetsItsClosingOne(_ kind: Editor) {
        let editor = Shown(kind)
        for (open, close) in Self.brackets {
            #expect(editor.typed(open, in: "x ¦") == "x \(open)¦\(close)")
            // Before a space, the end of a line, a closing bracket, a comma and a semicolon.
            for (before, after) in [
                ("x ¦ y", "x \(open)¦\(close) y"), ("x ¦\ny", "x \(open)¦\(close)\ny"), ("x ¦\ty", "x \(open)¦\(close)\ty"),
                ("f(¦)", "f(\(open)¦\(close))"), ("f[¦]", "f[\(open)¦\(close)]"), ("f{¦}", "f{\(open)¦\(close)}"),
                ("x ¦, y", "x \(open)¦\(close), y"), ("x ¦; y", "x \(open)¦\(close); y"),
            ] { #expect(editor.typed(open, in: before) == after, "\(before)") }
            // Not before anything else: it would be put around nothing.
            for after in ["y", "'y'", "\"y\"", "-1", "$y", "(y)", ".y", "ñ"] {
                #expect(editor.typed(open, in: "x ¦\(after)") == "x \(open)¦\(after)", "\(after)")
            }
        }
        // One in another.
        #expect(editor.typed("([{", in: "x ¦") == "x ([{¦}])")
    }

    @Test(arguments: Editor.bracketed)
    func aPairIsUndoneInOneStep(_ kind: Editor) {
        let editor = Shown(kind)
        #expect(editor.typed("foo(bar);x", in: "¦") == "foo(bar);x¦")
        // What was typed after the pair, the pair, and what was typed before it.
        #expect(editor.undo() == "foo(bar)")
        #expect(editor.undo() == "foo()")
        #expect(editor.undo() == "foo")
        #expect(editor.undo() == "")
    }

    @Test(arguments: Editor.quoting)
    func nothingIsAddedInAStringOrAComment(_ kind: Editor) {
        let editor = Shown(kind)
        let quote = kind.quote
        for (open, close) in Self.brackets {
            #expect(editor.typed(open, in: "x \(kind.comment)a ¦") == "x \(kind.comment)a \(open)¦")
            #expect(editor.typed(open, in: "x \(quote)a ¦ b\(quote)") == "x \(quote)a \(open)¦ b\(quote)")
            // Where the string has ended, and before it starts.
            #expect(editor.typed(open, in: "x \(quote)a\(quote) ¦") == "x \(quote)a\(quote) \(open)¦\(close)")
            #expect(editor.typed(open, in: "x ¦ \(quote)a\(quote)") == "x \(open)¦\(close) \(quote)a\(quote)")
        }
    }

    @Test(arguments: Editor.bracketed)
    func typingTheClosingOneStepsOverItOnce(_ kind: Editor) {
        let editor = Shown(kind)
        for (open, close) in Self.brackets {
            #expect(editor.typed(open + "1" + close, in: "x ¦") == "x \(open)1\(close)¦")
            // Only once: the next is the user's own.
            #expect(editor.typed(close) == "x \(open)1\(close)\(close)¦")
            // Not one that was there, nor another pair's.
            #expect(editor.typed(close, in: "x \(open)¦\(close)") == "x \(open)\(close)¦\(close)")
        }
        #expect(editor.typed("([", in: "x ¦") == "x ([¦])")
        #expect(editor.typed(")") == "x ([)¦])")
        #expect(editor.typed("([1]") == "x ([)([1]¦)])")
        // With an opening one before it that is not closed, it closes that one.
        editor.cursor(2)
        #expect(editor.typed("(1, (", in: "x ¦") == "x (1, (¦))")
        editor.cursor(7)
        _ = editor.pressed(Self.backspace)
        #expect(editor.shown == "x (1, ¦)")
        #expect(editor.typed("a") == "x (1, a¦)")
        editor.cursor(3)
        #expect(editor.typed("(") == "x ((¦1, a)")
        editor.cursor(8)
        #expect(editor.typed(")") == "x ((1, a)¦)")
        // The text before it may change, and be put back.
        #expect(editor.typed("(", in: "x ¦") == "x (¦)")
        editor.view.insertText("yy ", replacementRange: NSRange(location: 0, length: 0))
        editor.nextEvent()
        #expect(editor.undo() == "x ()")
        editor.cursor(3)
        #expect(editor.typed(")") == "x ()¦")
    }

    @Test(arguments: Editor.quoting)
    func aClosingOneInAStringIsNotTheOneThatWasAdded(_ kind: Editor) {
        let editor = Shown(kind)
        let quote = kind.quote
        // The string starts after the opening one, so its `)` is text.
        #expect(editor.typed("(\(quote):)\(quote))", in: "f¦") == "f(\(quote):)\(quote))¦")
        // Around a selection in a comment, both are in it.
        #expect(editor.typed("(", in: "\(kind.comment)a «b» c") == "\(kind.comment)a («b») c")
        editor.cursor((editor.view.string as NSString).range(of: ")").location)
        #expect(editor.typed(")") == "\(kind.comment)a (b)¦ c")
    }

    @Test(arguments: Editor.bracketed)
    func deletingTheOpeningOneTakesTheClosingOneAlong(_ kind: Editor) {
        let editor = Shown(kind)
        for (open, close) in Self.brackets {
            // With nothing between them, whoever wrote them.
            #expect(editor.pressed(Self.backspace, in: "x \(open)¦\(close) y") == "x ¦ y")
            #expect(editor.pressed(Self.delete, in: "x ¦\(open)\(close) y") == "x ¦ y")
            #expect(editor.pressed(Self.deleteWord, in: "x \(open)¦\(close) y") == "x ¦ y")
            #expect(editor.pressed(Self.backspace, in: "x «\(open)»\(close) y") == "x ¦ y")
            editor.nextEvent()
            #expect(editor.undo() == "x \(open)\(close) y")
            // With something between them, only one that was added.
            #expect(editor.pressed(Self.backspace, in: "x \(open)¦1\(close)") == "x ¦1\(close)")
            #expect(editor.typed(open + "1, [2]" + close, in: "x ¦") == "x \(open)1, [2]\(close)¦")
            editor.cursor(3)
            #expect(editor.pressed(Self.backspace) == "x ¦1, [2]")
            #expect(editor.undo() == "x \(open)1, [2]\(close)")
            // The one inside is still known, from the other side as well.
            #expect(editor.typed(open + "1, [2]" + close, in: "x ¦") == "x \(open)1, [2]\(close)¦")
            editor.cursor(3)
            _ = editor.pressed(Self.backspace)
            editor.cursor(5)
            #expect(editor.pressed(Self.delete) == "x 1, ¦2")
            // Not when it is in another line, which may be far below.
            #expect(editor.typed(open, in: "x ¦") == "x \(open)¦\(close)")
            #expect(editor.pressed(Self.newline) == "x \(open)\n\t¦\n\(close)")
            editor.cursor(3)
            #expect(editor.pressed(Self.backspace) == "x ¦\n\t\n\(close)")
        }
        // Nothing else goes with what follows it.
        #expect(editor.pressed(Self.backspace, in: "x (¦]") == "x ¦]")
        #expect(editor.pressed(Self.backspace, in: "x )¦)") == "x ¦)")
        #expect(editor.pressed(Self.backspace, in: "¦()") == "¦()")
    }

    @Test(arguments: Editor.bracketed)
    func anOpeningOneGoesAroundWhatIsSelected(_ kind: Editor) {
        let editor = Shown(kind)
        for (open, close) in Self.brackets + Self.quotes.map({ ($0, $0) }) {
            #expect(editor.typed(open, in: "x «abc» y") == "x \(open)«abc»\(close) y")
            #expect(editor.undo() == "x abc y")
            // Over lines, and before anything.
            #expect(editor.typed(open, in: "«a\nb»c") == "\(open)«a\nb»\(close)c")
        }
        // One around another, and the closing ones are then stepped over.
        #expect(editor.typed("([", in: "x «abc» y") == "x ([«abc»]) y")
        editor.cursor(7)
        #expect(editor.typed("])") == "x ([abc])¦ y")
        // Deleting the outer one keeps the inner one known.
        editor.cursor(3)
        _ = editor.pressed(Self.backspace)
        editor.cursor(3)
        #expect(editor.pressed(Self.backspace) == "x ¦abc y")
        // A quote is not closed as it is typed, and not stepped over.
        for quote in Self.quotes {
            #expect(editor.typed(quote, in: "x ¦") == "x \(quote)¦")
            #expect(editor.typed(quote, in: "x \(quote)¦\(quote)") == "x \(quote)\(quote)¦\(quote)")
            #expect(editor.pressed(Self.backspace, in: "x \(quote)¦\(quote)") == "x ¦\(quote)")
        }
        // Anything else replaces what is selected.
        #expect(editor.typed(")", in: "x «abc» y") == "x )¦ y")
    }

    @Test(arguments: Editor.quoting)
    func aSelectionInAStringOrACommentIsPutInBracketsToo(_ kind: Editor) {
        let editor = Shown(kind)
        for (open, close) in Self.brackets + Self.quotes.map({ ($0, $0) }) {
            #expect(editor.typed(open, in: "\(kind.comment)a «b» c") == "\(kind.comment)a \(open)«b»\(close) c")
            #expect(editor.typed(open, in: "x \(kind.quote)a «b» c\(kind.quote)") == "x \(kind.quote)a \(open)«b»\(close) c\(kind.quote)")
        }
    }

    @Test(arguments: Editor.bracketed)
    func returnBetweenAnEmptyPairPutsTheClosingOneOnALineOfItsOwn(_ kind: Editor) {
        let editor = Shown(kind)
        for (open, close) in Self.brackets {
            #expect(editor.pressed(Self.newline, in: "x \(open)¦\(close)") == "x \(open)\n\t¦\n\(close)")
            editor.nextEvent()
            #expect(editor.undo() == "x \(open)\(close)")
            // One indent further in than its line: a tab, or four spaces where the line has spaces only.
            #expect(editor.pressed(Self.newline, in: "a\n\t\tx \(open)¦\(close);") == "a\n\t\tx \(open)\n\t\t\t¦\n\t\t\(close);")
            #expect(editor.pressed(Self.newline, in: "  x \(open)¦\(close)") == "  x \(open)\n      ¦\n  \(close)")
            #expect(editor.pressed(Self.newline, in: " \tx \(open)¦\(close)") == " \tx \(open)\n \t\t¦\n \t\(close)")
            // One that was typed.
            #expect(editor.typed(open, in: "\tx ¦") == "\tx \(open)¦\(close)")
            #expect(editor.pressed(Self.newline) == "\tx \(open)\n\t\t¦\n\t\(close)")
            // With something between them, or with another pair's, it is a new line.
            #expect(editor.pressed(Self.newline, in: "x \(open)¦1\(close)") == "x \(open)\n¦1\(close)")
            #expect(editor.pressed(Self.newline, in: "x \(open)1¦\(close)") == "x \(open)1\n¦\(close)")
        }
        #expect(editor.pressed(Self.newline, in: "x (¦]") == "x (\n¦]")
    }

    @Test(arguments: Editor.quoting)
    func returnInAStringIsANewLine(_ kind: Editor) {
        let editor = Shown(kind)
        #expect(editor.pressed(Self.newline, in: "x \(kind.quote)a (¦) b\(kind.quote)") == "x \(kind.quote)a (\n¦) b\(kind.quote)")
        #expect(editor.pressed(Self.newline, in: "\(kind.comment)a (¦)") == "\(kind.comment)a (\n¦)")
    }

    /// The list is by its word: Return there writes the word, or is a new line.
    @Test(arguments: Editor.listing)
    func returnWithTheListOpenDoesNotSplitAPair(_ kind: Editor) throws {
        let editor = Shown(kind, completes: true)
        _ = editor.typed("(", in: "¦")
        editor.type(kind.some)
        #expect(editor.list.isOpen)
        let first = try #require(editor.list.selected)
        let written = try #require(editor.written(first.text))
        editor.press(Self.newline)
        #expect(editor.view.string == (kind.returnAccepts ? written : "(" + kind.some + "\n)"))
    }

    /// As any typing does: the cursor may be below what is shown, or get there.
    @Test(arguments: Editor.bracketed)
    func aKeyOfBracketsScrollsToTheCursor(_ kind: Editor) throws {
        let editor = Shown(kind)
        let layout = try #require(editor.view.layoutManager)
        let container = try #require(editor.view.textContainer)
        let above = String(repeating: "x\n", count: 80)
        func isCursorShown() -> Bool {
            let glyphs = layout.glyphRange(forCharacterRange: editor.view.selectedRange(), actualCharacterRange: nil)
            let row = layout.boundingRect(forGlyphRange: glyphs, in: container).offsetBy(dx: 0, dy: editor.view.textContainerOrigin.y)
            return editor.view.visibleRect.minY <= row.minY && row.maxY <= editor.view.visibleRect.maxY
        }
        func fromTheTop(_ marked: String) {
            editor.put(above + marked)
            editor.view.scroll(.zero)
            #expect(!isCursorShown())
        }
        fromTheTop("x ¦\ny")
        #expect(editor.typed("(") == above + "x (¦)\ny" && isCursorShown())
        // Stepping over the closing one moves the cursor too.
        editor.view.scroll(.zero)
        #expect(!isCursorShown())
        #expect(editor.typed(")") == above + "x ()¦\ny" && isCursorShown())
        fromTheTop("x {¦}\ny")
        #expect(editor.pressed(Self.newline) == above + "x {\n\t¦\n}\ny" && isCursorShown())
        fromTheTop("x «abc» y\nz")
        #expect(editor.typed("[") == above + "x [«abc»] y\nz" && isCursorShown())
        fromTheTop("x (¦1)\ny")
        #expect(editor.typed("[", in: nil) == above + "x ([¦1)\ny" && isCursorShown())
        // Return on the last line that is shown: the cursor's new line is below it.
        editor.put("x {}\n" + above)
        editor.view.scroll(NSPoint(x: 0, y: 0))
        let rows = Int(editor.view.visibleRect.height / layout.defaultLineHeight(for: editor.view.font ?? .systemFont(ofSize: 12)))
        editor.put(String(repeating: "x\n", count: rows - 1) + "x {¦}\n" + above)
        editor.view.scroll(.zero)
        #expect(isCursorShown())
        _ = editor.pressed(Self.newline)
        #expect(isCursorShown())
    }

    @Test(arguments: Editor.bracketed)
    func afterUndoAndRedoAPairIsNoLongerOneThatWasAdded(_ kind: Editor) {
        let editor = Shown(kind)
        #expect(editor.typed("(", in: "x ¦") == "x (¦)")
        #expect(editor.undo() == "x ")
        editor.menu("redo:")
        #expect(editor.view.string == "x ()")
        editor.cursor(3)
        #expect(editor.typed(")") == "x ()¦)")
        // With something in it, its opening one goes alone.
        editor.cursor(3)
        #expect(editor.typed("1") == "x (1¦))")
        editor.cursor(3)
        #expect(editor.pressed(Self.backspace) == "x ¦1))")
    }

    @Test(arguments: Editor.bracketed)
    func aPastedBracketIsNotClosed(_ kind: Editor) {
        let editor = Shown(kind)
        // Not the clipboard: that is the user's.
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("(", forType: .string)
        editor.put("x ¦")
        #expect(editor.view.readSelection(from: board))
        #expect(editor.view.string == "x (")
    }

    /// As Option-drag selects. Each row loses what is selected in it, as in plain text.
    @Test(arguments: Editor.allCases)
    func withSeveralRowsSelectedNothingIsDoneWithBrackets(_ kind: Editor) {
        let editor = Shown(kind)
        func rows(_ text: String, _ ranges: [NSRange]) {
            editor.put(text + "¦")
            editor.view.setSelectedRanges(ranges.map { NSValue(range: $0) }, affinity: .downstream, stillSelecting: false)
        }
        rows("()\n()", [NSRange(location: 0, length: 1), NSRange(location: 3, length: 1)])
        #expect(editor.pressed(Self.backspace).replacingOccurrences(of: "¦", with: "") == ")\n)")
        rows("a b\na b", [NSRange(location: 2, length: 1), NSRange(location: 6, length: 1)])
        let plain = Shown(.plain)
        plain.put("a b\na b¦")
        plain.view.setSelectedRanges(editor.view.selectedRanges, affinity: .downstream, stillSelecting: false)
        #expect(editor.typed("(") == plain.typed("("))
    }

    @Test(arguments: Editor.bracketed)
    func settingTheTextWholeForgetsWhatWasAdded(_ kind: Editor) {
        let editor = Shown(kind)
        #expect(editor.typed("(", in: "x ¦") == "x (¦)")
        // The closing one that was added would be where the `a` is now.
        #expect(editor.pressed(Self.backspace, in: "x (¦abc)") == "x ¦abc)")
        #expect(editor.typed("(", in: "x ¦") == "x (¦)")
        #expect(editor.typed(")", in: "x (1¦)") == "x (1)¦)")
    }

    /// Words that open and close a block are the language's to give, for
    /// indentation. Nothing is typed, stepped over or deleted for them.
    @Test func aPairOfWordsGetsNothing() {
        let editor = Shown(.words)
        editor.view.language?.pairs = [CodePair(open: "do", close: "done", kind: .block)]
        #expect(editor.typed("do", in: "x ¦") == "x do¦")
        #expect(editor.typed(" y done") == "x do y done¦")
        #expect(editor.typed("e", in: "x do y don¦e") == "x do y done¦e")
        #expect(editor.pressed(Self.backspace, in: "do¦done") == "d¦done")
        #expect(editor.pressed(Self.delete, in: "¦do done") == "¦o done")
        #expect(editor.pressed(Self.newline, in: "do¦done") == "do\n¦done")
        #expect(editor.typed("d", in: "x «y» z") == "x d¦ z")
        // It gave no brackets, so it has none.
        #expect(editor.typed("(", in: "x ¦") == "x (¦")
        #expect(editor.typed("(", in: "x «y» z") == "x (¦ z")
    }

    /// Plain text keeps the keys of macOS, and SQL with no dialect cannot
    /// tell a string from code.
    @Test(arguments: [Editor.plain, .sql])
    func withNoLanguageOrNoDialectNothingIsDoneWithBrackets(_ kind: Editor) {
        let editor = Shown(kind, hasDialect: false)
        for (open, close) in Self.brackets {
            #expect(editor.typed(open, in: "x ¦") == "x \(open)¦")
            #expect(editor.typed(close, in: "x \(open)¦\(close)") == "x \(open)\(close)¦\(close)")
            #expect(editor.pressed(Self.backspace, in: "x \(open)¦\(close)") == "x ¦\(close)")
            #expect(editor.typed(open, in: "x «abc» y") == "x \(open)¦ y")
            #expect(editor.pressed(Self.newline, in: "\tx \(open)¦\(close)") == "\tx \(open)\n\t¦\(close)")
        }
        #expect(editor.typed("'", in: "x «abc» y") == "x '¦ y")
    }

    // MARK: Brackets in bash

    /// In double quotes and in a heredoc, `$(` and `${` are code, and so is
    /// what is inside `$(…)`. A `(` by itself is text of the string there.
    @Test func bashClosesWhatIsCodeInAString() {
        let editor = Shown(.bash)
        for (before, after) in [("echo \"a ¦\"", "\""), ("cat <<EOF\na ¦", "\nEOF\n")] {
            #expect(editor.typed("$(", in: before + after) == before.replacingOccurrences(of: "¦", with: "$(¦)") + after)
            // Its closing one is stepped over, though a string is around it.
            #expect(editor.typed("ls)") == before.replacingOccurrences(of: "¦", with: "$(ls)¦") + after)
            #expect(editor.typed("${", in: before + after) == before.replacingOccurrences(of: "¦", with: "${¦}") + after)
            #expect(editor.typed("x}") == before.replacingOccurrences(of: "¦", with: "${x}¦") + after)
            #expect(editor.typed("(", in: before + after) == before.replacingOccurrences(of: "¦", with: "(¦") + after)
            #expect(editor.typed("[", in: before + after) == before.replacingOccurrences(of: "¦", with: "[¦") + after)
            // Inside the `$(…)`, brackets are those of commands.
            for (open, close) in Self.brackets {
                let inside = before.replacingOccurrences(of: "¦", with: "$(ls ¦)") + after
                #expect(editor.typed(open, in: inside) == inside.replacingOccurrences(of: "¦", with: "\(open)¦\(close)"))
            }
            #expect(editor.typed("$(test [", in: before + after) == before.replacingOccurrences(of: "¦", with: "$(test [¦])") + after)
            #expect(editor.typed("])") == before.replacingOccurrences(of: "¦", with: "$(test [])¦") + after)
        }
        // Before the quote that ends the string, but not before one that starts another.
        #expect(editor.typed("$(", in: "echo ¦\"a\"") == "echo $(¦\"a\"")
        #expect(editor.typed("(", in: "echo \"$(ls)\" ¦'a'") == "echo \"$(ls)\" (¦'a'")
        #expect(editor.typed("(", in: "echo \"$(ls ¦'a')\"") == "echo \"$(ls (¦'a')\"")
        // A `$` that is text, and strings in which nothing is read.
        #expect(editor.typed("(", in: "echo \"a \\$¦\"") == "echo \"a \\$(¦\"")
        #expect(editor.typed("(", in: "echo 'a $¦'") == "echo 'a $(¦'")
        #expect(editor.typed("{", in: "echo 'a $¦'") == "echo 'a ${¦'")
        #expect(editor.typed("(", in: "cat <<'EOF'\na $¦\nEOF\n") == "cat <<'EOF'\na $(¦\nEOF\n")
        #expect(editor.typed("(", in: "echo a # $¦") == "echo a # $(¦")
        // Code as anywhere else.
        #expect(editor.typed("[[", in: "if ¦") == "if [[¦]]")
        #expect(editor.typed("$((", in: "x=¦") == "x=$((¦))")
    }

    /// A name that is completed inside `${…}` or `{$…}` leaves out the `}`
    /// that is there, and the cursor goes past it.
    @Test func aBashCompletionGoesPastTheClosingBraceThatIsThere() throws {
        let editor = Shown(.bash, completes: true)
        let bash = try #require(editor.language as? BashEditing)
        bash.arguments = [MacroArgument(name: "Host name", variable: "host", value: .text)]
        // One the user wrote.
        editor.put("FOO=1\necho \"${FO¦}\"")
        editor.press(Self.tab)
        #expect(editor.shown == "FOO=1\necho \"${FOO}¦\"")
        editor.put("echo {$ho¦}")
        editor.press(Self.tab)
        #expect(editor.shown == "echo {$host}¦")
        // One the editor added, which is then not stepped over again.
        #expect(editor.typed("{$ho", in: "echo ¦") == "echo {$ho¦}")
        editor.press(Self.tab)
        #expect(editor.shown == "echo {$host}¦")
        #expect(editor.typed("}") == "echo {$host}}¦")
        #expect(editor.typed("${FO", in: "FOO=1\necho \"¦\"") == "FOO=1\necho \"${FO¦}\"")
        editor.press(Self.tab)
        #expect(editor.shown == "FOO=1\necho \"${FOO}¦\"")
        // With none there it is written, as before.
        editor.put("echo {$ho¦")
        editor.press(Self.tab)
        #expect(editor.shown == "echo {$host}¦")
    }
}
