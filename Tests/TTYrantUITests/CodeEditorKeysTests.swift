import AppKit
import DatabaseDriver
import MySQLDriver
import PostgresDriver
import SQLServerDriver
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
        func nextEvent() { RunLoop.main.run(until: Date().addingTimeInterval(0.001)) }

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
        /// `apart` gives each key an event of its own, as undo tells them apart: a turn of the run loop for each
        /// is most of what a test here takes, so only a test of undo asks for it.
        func typed(_ text: String, in marked: String? = nil, apart: Bool = false) -> String {
            if let marked { put(marked) }
            for character in text {
                view.insertText(String(character), replacementRange: NSRange(location: NSNotFound, length: 0))
                view.finishReading()
                if apart { nextEvent() }
            }
            if !apart { nextEvent() }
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

    /// Or Select All in a large script waits for a copy of it, and for Writing Tools to count its words.
    @Test(arguments: Editor.allCases)
    func macOSDoesNotReadWhatIsSelected(_ kind: Editor) {
        let editor = Shown(kind).view
        #expect(editor.writingToolsBehavior == .none && editor.inlinePredictionType == .no && !editor.isAutomaticTextCompletionEnabled)
        // The one that AppKit calls, by its name there.
        let asked = #selector(NSTextCheckingClient.annotatedSubstring(forProposedRange:actualRange:))
        #expect(class_getMethodImplementation(type(of: editor), asked) != class_getMethodImplementation(NSTextView.self, asked))
        editor.string = "select 1"
        #expect(editor.textToCheck(in: NSRange(location: 0, length: 8), actualRange: nil) == nil)
    }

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
        #expect(editor.typed("foo(bar);x", in: "¦", apart: true) == "foo(bar);x¦")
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
            // One indent further in than its line, as the setting writes one: a tab, whatever the line has.
            #expect(editor.pressed(Self.newline, in: "a\n\t\tx \(open)¦\(close);") == "a\n\t\tx \(open)\n\t\t\t¦\n\t\t\(close);")
            #expect(editor.pressed(Self.newline, in: "  x \(open)¦\(close)") == "  x \(open)\n  \t¦\n  \(close)")
            #expect(editor.pressed(Self.newline, in: " \tx \(open)¦\(close)") == " \tx \(open)\n \t\t¦\n \t\(close)")
            // One that was typed.
            #expect(editor.typed(open, in: "\tx ¦") == "\tx \(open)¦\(close)")
            #expect(editor.pressed(Self.newline) == "\tx \(open)\n\t\t¦\n\t\(close)")
            // With something between them, or with another pair's, it is a new line, one indent in after the opening one.
            #expect(editor.pressed(Self.newline, in: "x \(open)¦1\(close)") == "x \(open)\n\t¦1\(close)")
            #expect(editor.pressed(Self.newline, in: "x \(open)1¦\(close)") == "x \(open)1\n¦\(close)")
        }
        #expect(editor.pressed(Self.newline, in: "x (¦]") == "x (\n\t¦]")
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
    @Test func wordsThatOpenAndCloseABlockAreNotTypedSteppedOverOrDeleted() {
        let editor = Shown(.words)
        editor.view.language?.pairs = []
        editor.view.language?.blocks = CodeBlocks(words: [.init(text: "do", opens: true), .init(text: "done", closes: true)])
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
        // With the name written out already, Tab still goes past it, and is a tab from there.
        #expect(editor.typed("O", in: "FOO=1\necho \"${FO¦}\"") == "FOO=1\necho \"${FOO¦}\"")
        #expect(editor.list.isOpen)
        #expect(editor.pressed(Self.tab) == "FOO=1\necho \"${FOO}¦\"")
        #expect(editor.pressed(Self.tab) == "FOO=1\necho \"${FOO}\t¦\"")
        // With none there it is written, as before.
        editor.put("echo {$ho¦")
        editor.press(Self.tab)
        #expect(editor.shown == "echo {$host}¦")
    }

    // MARK: Indentation by the language's blocks

    /// Tabs, which is the standard, and spaces of another width than four.
    private nonisolated static let indents = [CodeIndent.standard, CodeIndent(usesSpaces: true, width: 2)]

    /// An editor whose language indents as `indent` says, given as the
    /// registry gives it, without changing a registry that others share.
    private func shown(_ kind: Editor, _ indent: CodeIndent) -> Shown {
        let editor = Shown(kind)
        editor.view.language?.indent = { indent }
        return editor
    }

    private func mysql(_ indent: CodeIndent, _ dialect: SQLDialect = .mysql) -> (Shown, SQLEditing) {
        let editor = Shown(.sql)
        let sql = editor.language as! SQLEditing
        sql.dialect = dialect
        editor.view.language?.indent = { indent }
        return (editor, sql)
    }

    @Test(arguments: Editor.bracketed, indents)
    func returnAddsOneIndentAfterAnOpeningBracket(_ kind: Editor, _ indent: CodeIndent) {
        let editor = shown(kind, indent)
        let i = indent.text
        for (open, close) in Self.brackets {
            #expect(editor.pressed(Self.newline, in: "\(i)x \(open)¦") == "\(i)x \(open)\n\(i)\(i)¦")
            editor.nextEvent()
            #expect(editor.undo() == "\(i)x \(open)")
            // With its closing one on the next line, as after deleting the line between them.
            #expect(editor.pressed(Self.newline, in: "\(i)x \(open)¦\n\(i)\(close)") == "\(i)x \(open)\n\(i)\(i)¦\n\(i)\(close)")
            // Spaces after it are passed over, and what follows the cursor goes along.
            #expect(editor.pressed(Self.newline, in: "x \(open)  ¦") == "x \(open)  \n\(i)¦")
            #expect(editor.pressed(Self.newline, in: "f\(open)¦a, b\(close)") == "f\(open)\n\(i)¦a, b\(close)")
            // Only as the last code before the cursor.
            #expect(editor.pressed(Self.newline, in: "\(i)x \(open)1,¦") == "\(i)x \(open)1,\n\(i)¦")
            #expect(editor.pressed(Self.newline, in: "x \(open)1\(close)¦") == "x \(open)1\(close)\n¦")
        }
    }

    @Test(arguments: Editor.quoting, indents)
    func returnPassesOverACommentAndABracketInTextOpensNothing(_ kind: Editor, _ indent: CodeIndent) {
        let editor = shown(kind, indent)
        let i = indent.text
        #expect(editor.pressed(Self.newline, in: "x ( \(kind.comment)c¦") == "x ( \(kind.comment)c\n\(i)¦")
        #expect(editor.pressed(Self.newline, in: "\(kind.comment)x (¦") == "\(kind.comment)x (\n¦")
        #expect(editor.pressed(Self.newline, in: "\(i)x \(kind.quote)a (¦\(kind.quote)") == "\(i)x \(kind.quote)a (\n\(i)¦\(kind.quote)")
    }

    /// A grammar reads a long text in slices: until a line is read, Return
    /// there does what it does with no language.
    @Test func returnInALineThatIsNotReadYetOnlyKeepsTheIndentation() {
        let editor = Shown(.c)
        let text = String(repeating: "int a[] = { 1, 2, 3 }; /* b */ char *s = \"c\";\n", count: 20_000) + "\tx {"
        editor.view.string = text
        editor.view.setSelectedRange(NSRange(location: text.utf16.count, length: 0))
        #expect(!editor.view.coloring.document.isUpToDate)
        editor.view.doCommand(by: Self.newline)
        #expect(editor.view.string == text + "\n\t")
        editor.view.finishReading()
        editor.view.doCommand(by: Self.backspace)
        editor.view.doCommand(by: Self.backspace)
        editor.view.finishReading()
        editor.view.doCommand(by: Self.newline)
        #expect(editor.view.string == text + "\n\t\t")
    }

    @Test(arguments: Editor.bracketed, indents)
    func aClosingBracketFirstInALineReturnIndentedTakesOneIndentOff(_ kind: Editor, _ indent: CodeIndent) {
        let editor = shown(kind, indent)
        let i = indent.text
        for (open, close) in Self.brackets {
            let start = "\(i)x \(open)"
            _ = editor.pressed(Self.newline, in: start + "¦")
            #expect(editor.typed(close) == "\(start)\n\(i)\(close)¦")
            // Undone in one step, and typed again nothing is taken off.
            #expect(editor.undo() == "\(start)\n\(i)\(i)")
            editor.cursor(editor.view.string.utf16.count)
            #expect(editor.typed(close) == "\(start)\n\(i)\(i)\(close)¦")
            // Once in a line.
            _ = editor.pressed(Self.newline, in: start + "¦")
            #expect(editor.typed(close + close) == "\(start)\n\(i)\(close)\(close)¦")
            // Not when it is not the first thing in the line.
            _ = editor.pressed(Self.newline, in: start + "¦")
            #expect(editor.typed("1" + close) == "\(start)\n\(i)\(i)1\(close)¦")
            // Not when something was added to the indentation, or it was changed.
            _ = editor.pressed(Self.newline, in: start + "¦")
            #expect(editor.typed(" " + close) == "\(start)\n\(i)\(i) \(close)¦")
            _ = editor.pressed(Self.newline, in: start + "¦")
            let end = editor.view.selectedRange().location
            editor.cursor(end - 1)
            _ = editor.typed(" ")
            editor.cursor(end + 1)
            #expect(editor.typed(close) == "\(start)\n\(i)\(i.dropLast()) \(i.suffix(1))\(close)¦")
            // Return among the spaces of a line leaves some after the cursor: the bracket would not be first.
            _ = editor.pressed(Self.newline, in: "\(i)¦\(i)x")
            #expect(editor.typed(close) == "\(i)\n\(i)\(close)¦\(i)x")
            // In a file indented another way, the indent Return added is the one that goes.
            let other = indent.usesSpaces ? "\t" : "  "
            _ = editor.pressed(Self.newline, in: "\(other)x \(open)¦")
            #expect(editor.typed(close) == "\(other)x \(open)\n\(other)\(close)¦")
            // Not in a line whose indentation Return did not make.
            #expect(editor.typed(close, in: "\(start)\n\(i)\(i)¦") == "\(start)\n\(i)\(i)\(close)¦")
            // Nor after Return in a line with no indentation: there is none to take off.
            _ = editor.pressed(Self.newline, in: "x 1¦")
            #expect(editor.typed(close) == "x 1\n\(close)¦")
        }
    }

    /// In a string that goes on over the line, a bracket closes nothing.
    @Test(arguments: [Editor.sql, .bash], indents)
    func aClosingBracketInAStringTakesNothingOff(_ kind: Editor, _ indent: CodeIndent) {
        let editor = shown(kind, indent)
        let i = indent.text
        _ = editor.pressed(Self.newline, in: "\(i)x 'a¦")
        #expect(editor.typed(")") == "\(i)x 'a\n\(i))¦")
    }

    @Test(arguments: Editor.bracketed, indents)
    func returnBetweenAnEmptyPairIndentsAsTheSettingSays(_ kind: Editor, _ indent: CodeIndent) {
        let editor = shown(kind, indent)
        let i = indent.text
        for (open, close) in Self.brackets {
            #expect(editor.pressed(Self.newline, in: "\(i)x \(open)¦\(close)") == "\(i)x \(open)\n\(i)\(i)¦\n\(i)\(close)")
            editor.nextEvent()
            #expect(editor.undo() == "\(i)x \(open)\(close)")
            // Whatever its line is indented with: nothing is guessed from the text.
            #expect(editor.pressed(Self.newline, in: "    x \(open)¦\(close)") == "    x \(open)\n    \(i)¦\n    \(close)")
            #expect(editor.pressed(Self.newline, in: "\tx \(open)¦\(close)") == "\tx \(open)\n\t\(i)¦\n\t\(close)")
        }
    }

    /// Where Tab types, which is where it neither writes nor asks for a
    /// completion. The test language lists its words wherever it is asked.
    @Test(arguments: [Editor.sql, .bash, .c, .plain])
    func tabTypesATabOrTheSpacesUpToWhereOneWouldEnd(_ kind: Editor) {
        let tabs = shown(kind, CodeIndent(usesSpaces: false, width: 2))
        for before in ["¦", "1 ¦", "\t1 ¦", "  ¦1"] {
            #expect(tabs.pressed(Self.tab, in: before) == before.replacingOccurrences(of: "¦", with: "\t¦"))
        }
        #expect(tabs.pressed(Self.tab, in: "1 «ab» 2") == "1 \t¦ 2")
        guard kind != .plain else { return }
        let two = shown(kind, CodeIndent(usesSpaces: true, width: 2))
        for (before, after) in [
            ("¦", "  ¦"), ("1 ¦", "1   ¦"), ("12 ¦", "12  ¦"), ("\t¦", "\t  ¦"), ("\t1¦ 2", "\t1 ¦ 2"), ("  ¦1", "    ¦1"), (" ¦1", "  ¦1"),
            // A selection inside one line is replaced.
            ("1 «ab» 2", "1   ¦ 2"), ("12 «ab\tc»", "12  ¦"),
        ] { #expect(two.pressed(Self.tab, in: before) == after, "\(before)") }
        let three = shown(kind, CodeIndent(usesSpaces: true, width: 3))
        for (before, after) in [("¦", "   ¦"), ("1 ¦", "1  ¦"), ("12 ¦", "12    ¦"), ("\t¦", "\t   ¦")] {
            #expect(three.pressed(Self.tab, in: before) == after, "\(before)")
        }
        // One step to undo.
        _ = three.pressed(Self.tab, in: "1 ¦")
        #expect(three.undo() == "1 ")
    }

    @Test(arguments: Editor.allCases, indents)
    func tabWithLinesSelectedAddsOneIndentToEach(_ kind: Editor, _ indent: CodeIndent) {
        let editor = shown(kind, indent)
        // With no language it is a tab.
        let i = kind == .plain ? "\t" : indent.text
        for (before, after) in [
            ("«a\nb»\nc", "\(i)«a\n\(i)b»\nc"),
            // A line with nothing in it gets none, nor one the selection only reaches the start of.
            ("a«b\n\n  c\n»d", "\(i)a«b\n\n\(i)  c\n»d"), ("\ta«\n»b", "\(i)\ta«\n»b"),
            ("1\n«\n\n»2", "1\n«\n\n»2"),
        ] {
            #expect(editor.pressed(Self.tab, in: before) == after, "\(before)")
            guard before != after else { continue }
            // Shift-Tab takes off what Tab added, and each is one step to undo.
            #expect(editor.pressed(Self.backtab) == before, "\(before)")
            #expect(editor.undo() == after.filter { !"«»".contains($0) })
            #expect(editor.undo() == before.filter { !"«»".contains($0) })
        }
        #expect(!editor.list.isOpen)
    }

    /// As bash does, the test language asks at Tab.
    @Test func tabWithLinesSelectedAsksALanguageThatCompletesAtTabForNothing() {
        let languages = EditorLanguages()
        let completer = WordsCompleter()
        languages.register(.words) { .words($0) }
        let editor = Shown(.words)
        editor.view.language = languages.language(.words, completer)
        #expect(editor.pressed(Self.tab, in: "«ord\nord»") == "\t«ord\n\tord»")
        #expect(completer.asked == 0 && !editor.list.isOpen)
    }

    @Test(arguments: Editor.bracketed)
    func shiftTabTakesOffOneIndentOfTheSettingsWidth(_ kind: Editor) {
        for usesSpaces in [false, true] {
            let two = shown(kind, CodeIndent(usesSpaces: usesSpaces, width: 2))
            for (before, after) in [
                ("      b|", "    b|"), ("\t\tb|", "\tb|"), (" \tb|", "b|"), ("  \tb|", "\tb|"), ("   b|", " b|"), (" b|", "b|"),
                ("[    a\n\tb\n  c]\n  d", "[  a\nb\nc]\n  d"),
            ] { #expect(two.press(Self.backtab, in: before) == after, "\(before)") }
            let eight = shown(kind, CodeIndent(usesSpaces: usesSpaces, width: 8))
            for (before, after) in [("         b|", " b|"), ("    b|", "b|"), ("      \tb|", "b|")] {
                #expect(eight.press(Self.backtab, in: before) == after, "\(before)")
            }
        }
    }

    /// The keys of an editor with no language are today's, whatever is set.
    @Test func withNoLanguageReturnAndTabAreAsTheyWere() {
        let editor = Shown(.plain)
        #expect(editor.view.language == nil && editor.view.indent == .standard)
        for (before, after) in [
            ("x {¦", "x {\n¦"), ("\tx (¦", "\tx (\n\t¦"), ("  x [¦\n  ]", "  x [\n  ¦\n  ]"), ("\tx {¦}", "\tx {\n\t¦}"),
            ("if x; then¦", "if x; then\n¦"),
        ] { #expect(editor.pressed(Self.newline, in: before) == after, "\(before)") }
        _ = editor.pressed(Self.newline, in: "\tx {¦")
        #expect(editor.typed("}") == "\tx {\n\t}¦")
        _ = editor.pressed(Self.newline, in: "\tif x; then¦")
        #expect(editor.typed("fi ") == "\tif x; then\n\tfi ¦")
        #expect(editor.pressed(Self.tab, in: "x¦") == "x\t¦" && editor.pressed(Self.tab, in: "  ¦x") == "  \t¦x")
        #expect(editor.pressed(Self.tab, in: "x «ab» y") == "x \t¦ y")
    }

    // MARK: The setting, in an editor that is open

    private func tabInterval(_ view: CodeTextView) -> CGFloat? {
        (view.textStorage?.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)?.defaultTabInterval
    }

    @Test func anOpenEditorFollowsAChangeOfItsRegistrysSettings() throws {
        let languages = EditorLanguages()
        languages.register(EditorLanguage(id: "numbers", syntax: .byLine(NumbersSyntax())))
        languages.register(EditorLanguage(id: "others", syntax: .byLine(NumbersSyntax())))
        let editor = Shown(.c)
        let numbers = try #require(languages.language("numbers"))
        editor.view.language = numbers
        let colors = EditorColors(Appearance())
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        editor.view.look = .init(font: font, text: colors.text, colors: colors)
        let space = (" " as NSString).size(withAttributes: [.font: font]).width
        editor.put("\t1 ¦")
        // A tab is as wide as four spaces of the font, with no stops that end.
        #expect(editor.view.tabWidth == 4 && tabInterval(editor.view) == 4 * space)
        let style = try #require(editor.view.textStorage?.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
        #expect(style.tabStops.isEmpty && !(style is NSMutableParagraphStyle))
        #expect(editor.view.typingAttributes[.paragraphStyle] as? NSParagraphStyle == style)
        #expect(editor.pressed(Self.tab) == "\t1 \t¦")

        // Another language's setting is not its own.
        languages.indents = ["others": CodeIndent(usesSpaces: true, width: 8)]
        #expect(editor.view.tabWidth == 4 && editor.pressed(Self.tab, in: "\t1 ¦") == "\t1 \t¦")
        // Its own: what Tab writes, and how wide the tabs that are there look.
        languages.indents = ["numbers": CodeIndent(usesSpaces: true, width: 2), "others": CodeIndent(usesSpaces: true, width: 8)]
        #expect(editor.view.tabWidth == 2 && tabInterval(editor.view) == 2 * space)
        #expect(editor.pressed(Self.tab, in: "\t1 ¦") == "\t1   ¦")
        #expect(editor.pressed(Self.newline, in: "  x {¦}") == "  x {\n    ¦\n  }")
        // What is typed from now on has the same.
        #expect(tabInterval(editor.view) == 2 * space)
        var whole = NSRange()
        _ = editor.view.textStorage?.attribute(.paragraphStyle, at: 0, longestEffectiveRange: &whole, in: NSRange(location: 0, length: editor.view.string.utf16.count))
        #expect(whole.length == editor.view.string.utf16.count)
        languages.indents = [:]
        #expect(editor.view.tabWidth == 4 && tabInterval(editor.view) == 4 * space && editor.pressed(Self.tab, in: "1 ¦") == "1 \t¦")
        // Another font: the tabs follow its spaces.
        let larger = NSFont.monospacedSystemFont(ofSize: 18, weight: .regular)
        editor.view.look = .init(font: larger, text: colors.text, colors: colors)
        #expect(tabInterval(editor.view) == 4 * (" " as NSString).size(withAttributes: [.font: larger]).width)
        // And another language.
        languages.indents = ["others": CodeIndent(usesSpaces: false, width: 8)]
        let others = try #require(languages.language("others"))
        editor.view.language = others
        #expect(editor.view.tabWidth == 8)
    }

    /// Today a tab is 28 points, with twelve stops and none after them.
    @Test func manyTabsStayInOneRow() throws {
        let editor = Shown(.plain, completes: true)
        editor.put(String(repeating: "\t", count: 20) + "x¦")
        let layout = try #require(editor.view.layoutManager)
        layout.ensureLayout(forCharacterRange: NSRange(location: 0, length: 21))
        let first = layout.lineFragmentRect(forGlyphAt: 0, effectiveRange: nil)
        let last = layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: 20), effectiveRange: nil)
        #expect(first.minY == last.minY)
        let font = try #require(editor.view.look?.font)
        let space = (" " as NSString).size(withAttributes: [.font: font]).width
        // Twenty tabs of four columns, from where the first one starts.
        #expect(abs(layout.location(forGlyphAt: layout.glyphIndexForCharacter(at: 20)).x - layout.location(forGlyphAt: 0).x - 80 * space) < 0.01)
    }

    // MARK: Bash's words

    @Test(arguments: indents)
    func inBashAWordOpensAndClosesABlockOnlyWhereACommandGoes(_ indent: CodeIndent) {
        let editor = shown(.bash, indent)
        let i = indent.text
        for opener in ["if x; then", "for f in 1 2; do", "while x; do", "case $x in", "f() {", "if x; then\n\(i)y\nelse", "elif y; then"] {
            let last = opener.components(separatedBy: "\n").last!
            let own = String(last.prefix { $0 == " " || $0 == "\t" })
            #expect(editor.pressed(Self.newline, in: "\(opener)¦") == "\(opener)\n\(own)\(i)¦", "\(opener)")
            #expect(editor.pressed(Self.newline, in: "\(opener) # why¦") == "\(opener) # why\n\(own)\(i)¦", "\(opener)")
        }
        // Not as what a command is given, in a string or in a comment.
        for other in ["echo then", "echo do", "x=do", "echo 'if x; then", "# then", "cat <<E\nthen"] {
            #expect(editor.pressed(Self.newline, in: "\(other)¦") == "\(other)\n¦", "\(other)")
        }
        // A word that closes, once a key follows that cannot go on with it.
        for (closer, key) in [("fi", " "), ("fi", ";"), ("done", " "), ("done", ";"), ("esac", " "), ("elif", " "), ("else", " ")] {
            _ = editor.pressed(Self.newline, in: "\(i)if x; then¦")
            #expect(editor.typed(closer) == "\(i)if x; then\n\(i)\(i)\(closer)¦")
            #expect(editor.typed(key) == "\(i)if x; then\n\(i)\(closer)\(key)¦", "\(closer)")
        }
        // Return finishes it too, and after `else` the next line is one further in.
        _ = editor.pressed(Self.newline, in: "\(i)if x; then¦")
        _ = editor.typed("fi")
        #expect(editor.pressed(Self.newline) == "\(i)if x; then\n\(i)fi\n\(i)¦")
        _ = editor.pressed(Self.newline, in: "\(i)if x; then¦")
        _ = editor.typed("else")
        #expect(editor.pressed(Self.newline) == "\(i)if x; then\n\(i)else\n\(i)\(i)¦")
        // `file` is not `fi`, and `then` at the start of a line takes nothing off.
        _ = editor.pressed(Self.newline, in: "\(i)if x; then¦")
        #expect(editor.typed("file ") == "\(i)if x; then\n\(i)\(i)file ¦")
        _ = editor.pressed(Self.newline, in: "\(i)\(i)if x¦")
        _ = editor.typed("then")
        #expect(editor.pressed(Self.newline) == "\(i)\(i)if x\n\(i)\(i)then\n\(i)\(i)\(i)¦")
        // Not where no command goes, and not as the second thing in the line.
        _ = editor.pressed(Self.newline, in: "\(i)for f in 1; do¦")
        #expect(editor.typed("echo done ") == "\(i)for f in 1; do\n\(i)\(i)echo done ¦")
        _ = editor.pressed(Self.newline, in: "\(i)for f in 1; do¦")
        #expect(editor.typed("x; done ") == "\(i)for f in 1; do\n\(i)\(i)x; done ¦")
        _ = editor.pressed(Self.newline, in: "\(i)echo 'a¦")
        #expect(editor.typed("fi ") == "\(i)echo 'a\n\(i)fi ¦")
    }

    @Test(arguments: indents)
    func aClosingWordIsUndoneInOneStepAndNotTakenOffAgain(_ indent: CodeIndent) {
        let editor = shown(.bash, indent)
        let i = indent.text
        _ = editor.pressed(Self.newline, in: "\(i)if x; then¦")
        #expect(editor.typed("fi ", apart: true) == "\(i)if x; then\n\(i)fi ¦")
        // The key and the indent it took off are one step, as they were one key.
        #expect(editor.undo() == "\(i)if x; then\n\(i)\(i)fi")
        editor.cursor(editor.view.string.utf16.count)
        #expect(editor.typed(" ", apart: true) == "\(i)if x; then\n\(i)\(i)fi ¦")
        // Not when the indentation was added to.
        _ = editor.pressed(Self.newline, in: "\(i)if x; then¦")
        #expect(editor.typed(" fi ", apart: true) == "\(i)if x; then\n\(i)\(i) fi ¦")
        // Not in a line Return did not indent.
        #expect(editor.typed("fi ", in: "\(i)if x; then\n\(i)\(i)¦", apart: true) == "\(i)if x; then\n\(i)\(i)fi ¦")
    }

    /// Tab cannot go on with a word either, whichever it writes.
    @Test(arguments: indents)
    func tabFinishesAClosingWord(_ indent: CodeIndent) {
        let editor = shown(.sql, indent)
        let i = indent.text
        _ = editor.pressed(Self.newline, in: "\(i)if x then¦")
        _ = editor.typed("end")
        #expect(editor.pressed(Self.tab) == "\(i)if x then\n\(i)end\(indent.usesSpaces ? " " : "\t")¦")
    }

    /// A language that only gives its words, and whose tokens say where they
    /// are keywords, has all of it with no code of its own.
    @Test(arguments: indents)
    func aNewLanguageIndentsByTheWordsItGives(_ indent: CodeIndent) throws {
        struct Keywords: LineSyntax {
            func read(_ line: String, after state: Int?) -> (tokens: [CodeToken], end: Int) {
                let text = line as NSString
                var tokens: [CodeToken] = []
                for word in ["begin", "finish"] {
                    var from = 0
                    while case let found = text.range(of: word, range: NSRange(location: from, length: text.length - from)), found.length > 0 {
                        tokens.append(CodeToken(kind: .keyword, range: found))
                        from = NSMaxRange(found)
                    }
                }
                return (tokens, 0)
            }
        }
        let languages = EditorLanguages()
        languages.register(EditorLanguage(
            id: "blocks", syntax: .byLine(Keywords()),
            blocks: CodeBlocks(words: [.init(text: "begin", opens: true), .init(text: "finish", closes: true)])))
        let editor = Shown(.c)
        var language = try #require(languages.language("blocks"))
        language.indent = { indent }
        editor.view.language = language
        let i = indent.text
        #expect(editor.pressed(Self.newline, in: "\(i)x begin¦") == "\(i)x begin\n\(i)\(i)¦")
        #expect(editor.typed("y") == "\(i)x begin\n\(i)\(i)y¦")
        _ = editor.pressed(Self.newline)
        #expect(editor.typed("finish ") == "\(i)x begin\n\(i)\(i)y\n\(i)finish ¦")
        // In another case it is another word.
        #expect(editor.pressed(Self.newline, in: "x BEGIN¦") == "x BEGIN\n¦")
        // And brackets, with nothing said.
        #expect(editor.pressed(Self.newline, in: "x (¦") == "x (\n\(i)¦")
        #expect(editor.typed(")") == "x (\n)¦")
    }

    // MARK: SQL's words

    @Test(arguments: indents)
    func inSQLABeginOpensABlockOnlyInARoutinesCode(_ indent: CodeIndent) {
        let editor = shown(.sql, indent)
        let i = indent.text
        // It starts a transaction.
        for text in ["begin", "BEGIN", "select 1;\nbegin", "\(i)begin"] {
            let own = text.hasPrefix(i) ? i : ""
            #expect(editor.pressed(Self.newline, in: "\(text)¦") == "\(text)\n\(own)¦", "\(text)")
        }
        // In a function's body, a procedure's and a block's, in either case.
        for start in [
            "create function f() returns int language plpgsql as $$\nbegin", "create function f() returns int as $$\nBEGIN",
            "create procedure p() language plpgsql as $body$\nBegin", "do $$ begin", "do $$\ndeclare x int;\nbegin",
        ] {
            #expect(editor.pressed(Self.newline, in: "\(start)¦") == "\(start)\n\(i)¦", "\(start)")
            // And one inside it, and what closes them.
            #expect(editor.typed("begin") == "\(start)\n\(i)begin¦")
            #expect(editor.pressed(Self.newline) == "\(start)\n\(i)begin\n\(i)\(i)¦")
            _ = editor.typed("x := 1;")
            _ = editor.pressed(Self.newline)
            #expect(editor.typed("end;") == "\(start)\n\(i)begin\n\(i)\(i)x := 1;\n\(i)end;¦")
            _ = editor.pressed(Self.newline)
            #expect(editor.typed("END ") == "\(start)\n\(i)begin\n\(i)\(i)x := 1;\n\(i)end;\nEND ¦")
        }
        // After the body it is a transaction's again.
        let after = "create function f() returns int language plpgsql as $$\nbegin\n\(i)return 1;\nend $$;\nbegin"
        #expect(editor.pressed(Self.newline, in: "\(after)¦") == "\(after)\n¦")
    }

    /// A `[` opens a name in quotes there, and still gets its closing one, as a bracket does elsewhere.
    @Test(arguments: [
        ("select ¦", "[", "select [¦]"), ("select ¦", "[Order Details]", "select [Order Details]¦"), ("select dbo.¦", "[a].", "select dbo.[a].¦"),
        ("select ¦", "[it's (a)]", "select [it's (a)]¦"), ("select f(¦)", "[a]", "select f([a]¦)"), ("insert t ¦", "([a], [b])", "insert t ([a], [b])¦"),
        ("select ¦ from t", "[", "select [¦] from t"), ("select ¦", "[a]]b]", "select [a]]b]¦"),
        ("select ¦", "(", "select (¦)"), ("select * from #t¦", "(", "select * from #t(¦)"), ("select ¦", "N'[a('", "select N'[a('¦"),
        // Not in a string, a comment or a name, and not before a word.
        ("select 'a¦'", "[", "select 'a[¦'"), ("select [a¦]", "(", "select [a(¦]"), ("select [a¦]", "[", "select [a[¦]"),
        ("-- ¦", "[", "-- [¦"), ("/* /* */ ¦ */", "[", "/* /* */ [¦ */"), ("select ¦name", "[", "select [¦name"),
    ])
    func inTSQLBracketsClose(before: String, typed: String, after: String) {
        #expect(mysql(.standard, .sqlServer).0.typed(typed, in: before) == after)
    }

    @Test func inTSQLABracketGoesWithItsClosingOneAndAroundASelection() {
        let editor = mysql(.standard, .sqlServer).0
        _ = editor.typed("[", in: "select ¦")
        #expect(editor.pressed(Self.backspace) == "select ¦")
        editor.put("select Order Details¦")
        editor.view.setSelectedRange(NSRange(location: 7, length: 13))
        _ = editor.typed("[")
        #expect(editor.view.string == "select [Order Details]")
    }

    @Test(arguments: indents)
    func inTSQLEveryBeginOpensABlock(_ indent: CodeIndent) {
        let editor = mysql(indent, .sqlServer).0
        let i = indent.text
        #expect(editor.pressed(Self.newline, in: "if @x = 1\nbegin¦") == "if @x = 1\nbegin\n\(i)¦")
        // Nothing need end the statement before it.
        _ = editor.typed("delete t")
        _ = editor.pressed(Self.newline)
        #expect(editor.typed("end ") == "if @x = 1\nbegin\n\(i)delete t\nend ¦")
        #expect(editor.typed("else begin") == "if @x = 1\nbegin\n\(i)delete t\nend else begin¦")
        #expect(editor.pressed(Self.newline).hasSuffix("end else begin\n\(i)¦"))

        #expect(editor.pressed(Self.newline, in: "BEGIN TRY¦") == "BEGIN TRY\n\(i)¦")
        _ = editor.typed("select case a when 1 then 2 end from t")
        _ = editor.pressed(Self.newline)
        #expect(editor.typed("END TRY") == "BEGIN TRY\n\(i)select case a when 1 then 2 end from t\nEND TRY¦")
        #expect(editor.pressed(Self.newline).hasSuffix("\nEND TRY\n¦"))
        _ = editor.typed("BEGIN CATCH")
        #expect(editor.pressed(Self.newline).hasSuffix("BEGIN CATCH\n\(i)¦"))

        // These open none, and an `END` does not go back to them.
        for text in ["begin tran", "begin transaction", "end conversation @h", "select [begin]", "select @begin", "select 1 -- begin"] {
            #expect(editor.pressed(Self.newline, in: "\(text)¦") == "\(text)\n¦", "\(text)")
        }
        for (inside, after) in [("create table t (e datetime2 generated always as row end)", "\nend "), ("select case a when 1 then 2 end as row", "\nend ")] {
            _ = editor.pressed(Self.newline, in: "if 1 = 0\nbegin\n\(i)\(inside)¦")
            #expect(editor.typed("end ") == "if 1 = 0\nbegin\n\(i)\(inside)\(after)¦", "\(inside)")
        }
        let block = "while 1 = 1\nbegin\n\(i)begin tran\n\(i)end conversation @h\n\(i)set @a = case\n\(i)\(i)when 1 = 1 then 2"
        _ = editor.pressed(Self.newline, in: block + "¦")
        #expect(editor.typed("end ") == block + "\n\(i)end ¦")
        _ = editor.pressed(Self.newline)
        #expect(editor.typed("end ") == block + "\n\(i)end \nend ¦")
    }

    @Test(arguments: indents)
    func inMySQLABeginOpensABlockInARoutineWrittenWithoutQuotes(_ indent: CodeIndent) {
        let (editor, sql) = mysql(indent)
        let i = indent.text
        #expect(sql.dialect != nil)
        #expect(editor.pressed(Self.newline, in: "begin¦") == "begin\n¦")
        let start = "create procedure p()\nbegin"
        #expect(editor.pressed(Self.newline, in: "\(start)¦") == "\(start)\n\(i)¦")
        _ = editor.typed("declare x int;")
        _ = editor.pressed(Self.newline)
        #expect(editor.typed("begin") == "\(start)\n\(i)declare x int;\n\(i)begin¦")
        #expect(editor.pressed(Self.newline) == "\(start)\n\(i)declare x int;\n\(i)begin\n\(i)\(i)¦")
        // `END` is a keyword there, so it closes.
        #expect(editor.typed("end;") == "\(start)\n\(i)declare x int;\n\(i)begin\n\(i)end;¦")
        #expect(editor.pressed(Self.newline, in: "create trigger t before insert on a for each row\nbegin¦").hasSuffix("begin\n\(i)¦"))
        // Its own word for another branch.
        _ = editor.pressed(Self.newline, in: "\(start)\n\(i)if x then¦")
        #expect(editor.typed("elseif ") == "\(start)\n\(i)if x then\n\(i)elseif ¦")
    }

    @Test(arguments: indents)
    func aClosingWordKeepsItsIndentBeforeAKeyThatGoesOnWithTheWord(_ indent: CodeIndent) {
        let i = indent.text
        let bash = shown(.bash, indent)
        let loop = "for x in 1; do"
        for word in ["done=1", "done+=1", "fi.sh", "done-ness", "else/x", "done_1", "done\"x\""] {
            _ = bash.pressed(Self.newline, in: "\(loop)¦")
            #expect(bash.typed(word) == "\(loop)\n\(i)\(word)¦", "\(word)")
        }
        // What ends a word in bash still closes.
        for end in [";", " ", "&", "|", ">", "<", ")"] {
            _ = bash.pressed(Self.newline, in: "\(loop)¦")
            #expect(bash.typed("done" + end).hasPrefix("\(loop)\ndone\(end)"), "\(end)")
        }
        // A column named `end`, first in a line of a select list.
        let (editor, _) = mysql(indent)
        for key in [",", " ", ";"] {
            _ = editor.pressed(Self.newline, in: "select\n\(i)a,¦")
            #expect(editor.typed("end" + key) == "select\n\(i)a,\n\(i)end\(key)¦", "\(key)")
        }
        let start = "create procedure p()\nbegin"
        for key in [",", ".", "=", "("] {
            _ = editor.pressed(Self.newline, in: "\(start)¦")
            #expect(editor.typed("end" + key).hasPrefix("\(start)\n\(i)end\(key)"), "\(key)")
        }
    }

    @Test(arguments: indents)
    func inMySQLEndLandsUnderTheWordThatOpenedItsBlock(_ indent: CodeIndent) {
        let (editor, _) = mysql(indent)
        let i = indent.text
        let start = "create procedure p()\nbegin"
        for (opener, closer) in [("while n < 3 do", "end while;"), ("repeat", "end repeat;"), ("WHILE n < 3 DO", "END WHILE;")] {
            let top = "\(start)\n\(i)\(opener)"
            #expect(editor.pressed(Self.newline, in: "\(top)¦") == "\(top)\n\(i)\(i)¦", "\(opener)")
            _ = editor.typed("set n = n + 1;")
            _ = editor.pressed(Self.newline)
            #expect(editor.typed(closer) == "\(top)\n\(i)\(i)set n = n + 1;\n\(i)\(closer)¦", "\(opener)")
        }
        // Under a line that opened nothing, `END` stays: the `CASE` of a list of values.
        let list = "select a,\n\(i)case when b then 1"
        _ = editor.pressed(Self.newline, in: "\(list)¦")
        #expect(editor.typed("end ") == "\(list)\n\(i)end ¦")
        // Outside of a routine `DO` is a statement, and `repeat` a function.
        #expect(editor.pressed(Self.newline, in: "do¦") == "do\n¦")
        #expect(editor.pressed(Self.newline, in: "select repeat¦") == "select repeat\n¦")
        // In PostgreSQL a line may end in the `DO` of a block.
        let postgres = shown(.sql, indent)
        #expect(postgres.pressed(Self.newline, in: "do¦") == "do\n¦")
    }

    @Test(arguments: indents)
    func inSQLTheOtherWordsOpenAndCloseInEitherCase(_ indent: CodeIndent) {
        let editor = shown(.sql, indent)
        let i = indent.text
        for opener in ["if x then", "IF x THEN", "select case", "select CASE", "\(i)else", "when a then -- why"] {
            let own = opener.hasPrefix(i) ? i : ""
            #expect(editor.pressed(Self.newline, in: "\(opener)¦") == "\(opener)\n\(own)\(i)¦", "\(opener)")
        }
        // `LOOP` is a word of a function's code.
        let body = "do $$ begin\n\(i)loop"
        #expect(editor.pressed(Self.newline, in: "\(body)¦") == "\(body)\n\(i)\(i)¦")
        #expect(editor.typed("end loop;") == "\(body)\n\(i)end loop;¦")
        // Not as a name in quotes, in a string or in a comment.
        for other in ["select \"then\"", "select 'case", "-- then"] {
            #expect(editor.pressed(Self.newline, in: "\(other)¦") == "\(other)\n¦", "\(other)")
        }
        // A branch's word closes under a line that ends in `THEN`.
        _ = editor.pressed(Self.newline, in: "\(i)if x then¦")
        _ = editor.typed("y;")
        _ = editor.pressed(Self.newline)
        _ = editor.typed("else")
        #expect(editor.pressed(Self.newline) == "\(i)if x then\n\(i)\(i)y;\n\(i)else\n\(i)\(i)¦")
        _ = editor.typed("z;")
        _ = editor.pressed(Self.newline)
        #expect(editor.typed("end if;") == "\(i)if x then\n\(i)\(i)y;\n\(i)else\n\(i)\(i)z;\n\(i)end if;¦")
        for word in ["when", "WHEN", "else"] {
            _ = editor.pressed(Self.newline, in: "\(i)when a then¦")
            #expect(editor.typed(word + " ") == "\(i)when a then\n\(i)\(word) ¦", "\(word)")
        }
        // `ELSIF` is a word of a function's code.
        for word in ["elsif", "ELSIF"] {
            _ = editor.pressed(Self.newline, in: "do $$ begin\n\(i)if x then¦")
            #expect(editor.typed(word + " ") == "do $$ begin\n\(i)if x then\n\(i)\(word) ¦", "\(word)")
        }
        // In a `CASE` with a branch to a line, `ELSE` stays where it is, and `END` goes back.
        _ = editor.pressed(Self.newline, in: "select case¦")
        _ = editor.typed("when a then 1")
        _ = editor.pressed(Self.newline)
        #expect(editor.typed("else 2") == "select case\n\(i)when a then 1\n\(i)else 2¦")
        _ = editor.pressed(Self.newline)
        #expect(editor.typed("end ") == "select case\n\(i)when a then 1\n\(i)else 2\nend ¦")
    }

    /// Each is the text before the word, with a tab for each indent, and the
    /// text once the word is typed after a Return.
    @Test(arguments: indents)
    func inSQLEndLandsUnderTheLineWithTheWordThatOpenedItsBlock(_ indent: CodeIndent) {
        let routine = "create procedure p()\nbegin\n"
        let body = "do $$\nbegin\n"
        let both: [(before: String, typed: String, after: String)] = [
            // A `CASE` with its branches at the level of its line, further in, and with a line of their own.
            ("\tset y = case x\n\twhen 1 then 2", "end;", "\tend;"),
            ("\tset y = case x\n\t\twhen 1 then 2", "end;", "\tend;"),
            ("\tset y = case x\n\t\twhen 1 then\n\t\t\t2", "end;", "\tend;"),
            ("\tcase x\n\twhen 1 then\n\t\ty;", "end case;", "\tend case;"),
            ("\tset y = case\n\t\twhen a then case b\n\t\t\twhen 1 then 2\n\t\t\tend", "end;", "\tend;"),
            // What was opened and closed in between is passed over.
            ("\tset y = case x when 1 then 2 end;", "end;", "end;"),
            ("\tif a then\n\t\tb;\n\telseif c then\n\t\td;\n\tend if;", "end;", "end;"),
            ("\tif a then\n\t\tset y = case x\n\t\twhen 1 then 2\n\t\tend;", "end if;", "\tend if;"),
            ("\tif a\n\t\tand b then\n\t\t\tc;", "END IF;", "\tEND IF;"),
            ("\tloop\n\t\ta;\n\tend loop;", "end;", "end;"),
            ("\tdrop table if exists t;", "end;", "end;"),
            // Neither a string nor a comment opens or closes anything.
            ("\tset y = 'case'; -- case", "end;", "end;"),
            ("\tset y = 'end'; /* end */", "end;", "end;"),
            ("\t-- read to the end\n\tloop\n\t\tx;", "end loop;", "\tend loop;"),
            ("\t-- the end\n\tif a then\n\t\tx;\n\tend if;", "end;", "end;"),
            // A string over two lines is still one.
            ("\tif note = 'a\n; b' then\n\t\tx;", "end if;", "\tend if;"),
            // A statement may start with a bracket.
            ("\t(select 1)\n\tunion all\n\t(select 2);", "end;", "end;"),
            ("\tif a then\n\t\tbegin\n\t\t\t(select 1);", "end;", "\t\tend;"),
            // `end` and `begin` as names.
            ("\tif r.start < r.end then\n\t\tx;", "end if;", "\tend if;"),
            ("\tif a then\n\t\tselect b as end from t;", "end if;", "\tend if;"),
            ("\tif a then\n\t\tselect begin, \"end\" into a, b from t;", "end if;", "\tend if;"),
            ("\tif a then\n\t\tselect b from t where begin < 3;", "end if;", "\tend if;"),
            // A word that is no statement's end closes only a `CASE`.
            ("\tupdate t set\n\t\tstart = 1,", "end ", "\t\tend "),
            ("\tselect\n\t\ta,", "end ", "\t\tend "),
            ("\tselect a from t where", "end ", "\tend "),
            // The label of a loop, and a block's.
            ("\tloop\n\t\tx;\n\tend loop l;", "end;", "end;"),
        ]
        let mysqls: [(before: String, typed: String, after: String)] = [
            ("\trepeat\n\t\tset n = n + 1;", "until ", "\tuntil "),
            ("\trepeat\n\t\tset n = n + 1;", "UNTIL ", "\tUNTIL "),
            ("\trepeat\n\t\tset n = n + 1;\n\tuntil n > 3", "end repeat;", "\tend repeat;"),
            ("\trepeat\n\t\tset n = n + 1;\n\tuntil n > 3 end repeat;", "end;", "end;"),
            ("\trepeat\n\t\tset n = n + 1;\n\tuntil n > 3\n\tend repeat;", "end;", "end;"),
            ("\twhile n < 3 do\n\t\tset n = 1;\n\tend while;", "end;", "end;"),
            ("\tset y = repeat('a', 3);\n\tset z = if(a, 1, 2);", "end;", "end;"),
            ("\tif x then\n\t\tselect repeat ('a', 3);", "end if;", "\tend if;"),
            ("\tif x then\n\t\tset y = case when if(a, b, c) then 1 end;", "end if;", "\tend if;"),
            ("\tset y = case\n\t\twhen if(a, b, c) then 1", "end;", "\tend;"),
            ("\tif x then\n\t\tselect a from t where start < 1 and end > 2;", "end if;", "\tend if;"),
            ("\tif x then\n\t\tset @end = 2;", "end if;", "\tend if;"),
            ("\tif (a > 1) then\n\t\tx;", "end if;", "\tend if;"),
            ("\trepeat\n\t\tset n = 1,", "until ", "\t\tuntil "),
            ("\trepeat\n\t\t(select 1) union (select 2);", "until ", "\tuntil "),
            ("\tif a then\n\t\trepeat\n\t\t\t(select 1) union (select 2);", "until ", "\t\tuntil "),
            ("\tl: repeat\n\t\t(select 1);", "until ", "\tuntil "),
            ("\tset y = case when a then\n\t\trepeat ('a', 3)", "end;", "\tend;"),
            // `end` as the value of a branch, or of the `CASE`, and declared.
            ("\tif a then\n\t\tset x = case when end is null then start else end end;", "end if;", "\tend if;"),
            ("\tif a then\n\t\tset x = case when b then end when c then end + 1 else end - 1 end;", "end if;", "\tend if;"),
            ("\tif a then\n\t\tset x = case end when 1 then 'a' else 'b' end;", "end if;", "\tend if;"),
            ("\tset x = case\n\t\twhen end is null then start\n\t\telse end", "end;", "\tend;"),
            ("\tif a then\n\t\tbegin\n\t\t\tdeclare end datetime;", "end;", "\t\tend;"),
            ("\tdeclare begin int default 0;", "end;", "end;"),
            ("\tif a then\n\t\tb;\n\telse end if;", "end;", "end;"),
            ("\tif a then\n\t\tset x = case when b then begin when c then begin else 1 end;", "end if;", "\tend if;"),
            // The `THEN` of an `IF` is no function's in a `CASE` before it.
            ("\tif case b when 1 then if(a, b, c) end = 1 then\n\t\tx;", "end if;", "\tend if;"),
            // A column in a `CASE` that is a statement.
            ("\tcase a\n\t\twhen 1 then\n\t\t\tupdate t set\n\t\t\t\tstart = 1,", "end ", "\t\t\t\tend "),
            // MariaDB's `FOR`.
            ("\tfor i in 1..3 do\n\t\tset x = i;", "end for;", "\tend for;"),
            ("\tif a then\n\t\tfor i in 1..3 do\n\t\t\tupdate t set x = i;\n\t\tend for;", "end if;", "\tend if;"),
            // `UNTIL` closes nothing but a `REPEAT`.
            ("\tset y = 1,", "until ", "\tuntil "),
        ]
        let postgres: [(before: String, typed: String, after: String)] = [
            ("\twhile a loop\n\t\tinsert into t values (1) on conflict do nothing;\n\tend loop;", "end ", "end "),
            ("\tfor r in select 1 loop\n\t\tif a then\n\t\t\tb;\n\t\tend if;", "end loop;", "\tend loop;"),
            ("\tfor r in select * from t order by case when a then 1 else 2 end loop\n\t\tx;", "end loop;", "\tend loop;"),
            ("\tfor i in r.start..r.end loop\n\t\tx;", "end loop;", "\tend loop;"),
            ("\tfor i in r.start..r.end loop", "end loop;", "\tend loop;"),
            ("\tif a then\n\t\tselect 1 for update;\n\t\tinsert into t values (1) on conflict (a) do update set b = 1;", "end if;", "\tend if;"),
            ("\tif note = $x$a\n; b$x$ then\n\t\tx;", "end if;", "\tend if;"),
            ("\tif a then\n\t\tdeclare\n\t\tbegin\n\t\t\tx;", "end;", "\t\tend;"),
            ("\t<<l>>\n\tbegin\n\t\tx;", "end l;", "\tend l;"),
            ("\ta;\nexception\n\twhen others then\n\t\tb;", "end ", "end "),
        ]
        func check(_ editor: Shown, _ start: String, _ all: [(before: String, typed: String, after: String)]) {
            for (before, typed, after) in all {
                func text(_ tabs: String) -> String { tabs.replacingOccurrences(of: "\t", with: indent.text) }
                _ = editor.pressed(Self.newline, in: text(start + before) + "¦")
                #expect(editor.typed(typed) == text(start + before + "\n" + after) + "¦", "\(before)")
            }
        }
        // The `BEGIN` of a transaction has no block for a column named `end`.
        let column = ["begin;", "begin work;", "begin ;", "begin -- why\n;"].map {
            (before: "\($0)\nselect\n\ta,", typed: "end ", after: "\tend ")
        } + [(before: "begin work;\n\tx;", typed: "end ", after: "\tend ")]
        check(mysql(indent).0, "", column)
        check(shown(.sql, indent), "", column)
        check(mysql(indent).0, routine, both + mysqls)
        check(shown(.sql, indent), body, both + postgres)
        let atomic = (before: "create function f() returns int\nbegin atomic\n\tselect 1;", typed: "end;", after: "end;")
        check(shown(.sql, indent), "", [atomic])
    }

    /// A value of a macro lies over the string it is in, which has a piece
    /// on each side of it.
    @Test(arguments: indents)
    func inAMacrosQueryAStringWithAValueInItIsNoCode(_ indent: CodeIndent) {
        let (editor, sql) = mysql(indent)
        sql.marksMacroValues = true
        editor.view.language?.indent = { indent }
        let i = indent.text
        let text = "select\n\(i)case\n\(i)\(i)when a then case when b then '{$year}-01-01' else '{$year}-12-31' end"
        _ = editor.pressed(Self.newline, in: "\(text)¦")
        #expect(editor.typed("end ") == "\(text)\n\(i)end ¦")
    }

    @Test func sqlWithNoDialectHasNoWords() {
        let editor = Shown(.sql, hasDialect: false)
        #expect(editor.pressed(Self.newline, in: "\tif x then¦") == "\tif x then\n\t¦")
        #expect(editor.typed("end;") == "\tif x then\n\tend;¦")
    }
}
