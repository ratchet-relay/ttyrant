import AppKit
import DatabaseDriver
import Testing
import os
import TTYrantKit
@testable import TTYrantUI

/// Languages register, and an editor has what it is given: one that is not
/// registered leaves the text plain. A completer may answer later.
@MainActor
@Suite struct EditorLanguagesTests {
    private let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 600, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
    private let colors = EditorColors(Appearance())

    init() { window.isReleasedWhenClosed = false }

    private func show(_ view: CodeTextView) {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 600, height: 300))
        view.fill(scroll)
        view.look = .init(font: .monospacedSystemFont(ofSize: 12, weight: .regular), text: colors.text, colors: colors)
        window.contentView = scroll
        window.makeFirstResponder(view)
    }

    private func type(_ text: String, in view: CodeTextView) {
        for character in text { view.insertText(String(character), replacementRange: NSRange(location: NSNotFound, length: 0)) }
    }

    private func titles(_ view: CodeTextView) -> [String] { view.completions.completion?.items.map(\.title) ?? [] }

    // MARK: Registering

    @Test func theAppComesWithSQLAndBash() {
        #expect(EditorLanguages.standard.language(.sql, SQLContext())?.id == "sql")
        #expect(EditorLanguages.standard.language(.bash, BashContext())?.id == "bash")
    }

    @Test func aLanguageIsThereOnceItIsRegistered() {
        let languages = EditorLanguages()
        #expect(languages.language(.bash, BashContext()) == nil && languages.language(.words, WordsCompleter()) == nil)
        languages.register(.words) { .words($0) }
        #expect(languages.language(.words, WordsCompleter())?.id == "words")
        #expect(languages.language(.bash, BashContext()) == nil)
        // Under its name, but with something else to be given.
        #expect(languages.language(LanguageKey<BashContext>("words"), BashContext()) == nil)
    }

    @Test func theLanguagesAreListedByNameInTheOrderTheyWereRegistered() {
        #expect(EditorLanguages.standard.listed == [.init(id: "sql", name: "SQL"), .init(id: "bash", name: "Bash")])
        let languages = EditorLanguages()
        languages.register(.words, name: "Words") { .words($0) }
        languages.register(EditorLanguage(id: "numbers", syntax: .byLine(NumbersSyntax())))
        #expect(languages.listed == [.init(id: "words", name: "Words"), .init(id: "numbers", name: "numbers")])
        // Registered again, it is listed once, as what it is now.
        languages.register(.words, name: "Other words") { .words($0) }
        #expect(languages.listed == [.init(id: "numbers", name: "numbers"), .init(id: "words", name: "Other words")])
    }

    @Test func aLanguageIndentsAsItsRegistrySaysWheneverItIsAsked() throws {
        let languages = EditorLanguages()
        languages.register(.words) { .words($0) }
        languages.register(EditorLanguage(id: "numbers", syntax: .byLine(NumbersSyntax())))
        let words = try #require(languages.language(.words, WordsCompleter()))
        let numbers = try #require(languages.language("numbers"))
        #expect(words.indent() == .standard && numbers.indent() == .standard)
        // One that was not made by a registry has the standard.
        #expect(EditorLanguage.words(WordsCompleter()).indent() == .standard)

        let posted = OSAllocatedUnfairLock(initialState: 0)
        let observer = NotificationCenter.default.addObserver(
            forName: EditorLanguages.indentsChanged, object: languages, queue: nil
        ) { _ in posted.withLock { $0 += 1 } }
        defer { NotificationCenter.default.removeObserver(observer) }
        let spaces = CodeIndent(usesSpaces: true, width: 2)
        languages.indents = ["words": spaces]
        // The languages made before follow, each with its own.
        #expect(words.indent() == spaces && numbers.indent() == .standard && languages.indent(of: "words") == spaces)
        #expect(posted.withLock { $0 } == 1)
        languages.indents = ["words": spaces]
        #expect(posted.withLock { $0 } == 1)
        languages.indents = [:]
        #expect(words.indent() == .standard && posted.withLock { $0 } == 2)
    }

    /// As a plugin with only a grammar would: it colors, and nothing more.
    @Test func aLanguageThatOnlyColorsRegistersWithNothingToBeGiven() throws {
        let languages = EditorLanguages()
        languages.register(EditorLanguage(id: "numbers", syntax: .byLine(NumbersSyntax())))
        let view = CodeTextView()
        let numbers = try #require(languages.language("numbers"))
        view.language = numbers
        show(view)
        type("ab 12", in: view)
        #expect(view.drawn(.foregroundColor, at: 3) as? NSColor == colors.number)
        #expect(view.drawn(.foregroundColor, at: 0) as? NSColor != colors.number)
        #expect(!view.completions.isOpen)
        view.doCommand(by: #selector(NSResponder.insertTab(_:)))
        #expect(view.string == "ab 12\t")
        #expect(languages.language("sql") == nil)
    }

    @Test func givenAnotherLanguageTheTextIsReadAgain() {
        let bash = BashEditing()
        show(bash.editor)
        bash.editor.string = "echo 12"
        #expect(bash.editor.drawn(.foregroundColor, at: 5) as? NSColor != colors.number)
        bash.editor.language = .words(WordsCompleter())
        #expect(bash.editor.drawn(.foregroundColor, at: 5) as? NSColor == colors.number)
        bash.editor.language = nil
        #expect(bash.editor.drawn(.foregroundColor, at: 5) as? NSColor != colors.number)
    }

    // MARK: A macro's script

    private func scriptEditor(languages: EditorLanguages?) async throws -> CodeTextView {
        let model = MacroEditorModel(id: nil, store: nil)
        if let languages { model.languages = languages }
        model.draft.command.text = "echo \"$HOME\" # said"
        let pane = MacroPane(model: model, appearance: Appearance())
        pane.view.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        window.setContentSize(pane.view.frame.size)
        window.contentView = pane.view
        func editor(in view: NSView) -> CodeTextView? {
            if let editor = view as? CodeTextView, editor.accessibilityLabel() == "Script" { return editor }
            return view.subviews.lazy.compactMap { editor(in: $0) }.first
        }
        var found: CodeTextView?
        _ = await waitUntil {
            pane.view.layoutSubtreeIfNeeded()
            found = editor(in: pane.view)
            return found?.string.isEmpty == false && found?.look != nil
        }
        return try #require(found)
    }

    private func drawnColors(_ view: CodeTextView) -> Set<NSColor> {
        Set((0..<view.string.utf16.count).compactMap { view.drawn(.foregroundColor, at: $0) as? NSColor })
    }

    @Test func aScriptIsBash() async throws {
        let editor = try await scriptEditor(languages: nil)
        #expect(editor.language?.id == "bash")
        #expect(drawnColors(editor).count > 1)
    }

    @Test func aScriptOpensAsPlainTextWhereBashIsNotRegistered() async throws {
        let editor = try await scriptEditor(languages: EditorLanguages())
        #expect(editor.language == nil)
        #expect(editor.string == "echo \"$HOME\" # said")
        // All of it in the color of text, and still to be written in.
        #expect(drawnColors(editor).count == 1)
        window.makeFirstResponder(editor)
        editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
        type("\ndi", in: editor)
        #expect(!editor.completions.isOpen && editor.string.hasSuffix("# said\ndi"))
        editor.doCommand(by: #selector(NSResponder.insertTab(_:)))
        #expect(editor.string.hasSuffix("\ndi\t"))
        editor.undoManager?.undo()
        #expect(editor.string.hasSuffix("# said\ndi") || editor.string.hasSuffix("# said"))
    }

    // MARK: Answers that come later

    private func late() -> (CodeTextView, WordsCompleter) {
        let (view, completer) = (CodeTextView(), WordsCompleter())
        completer.isLate = true
        view.language = .words(completer)
        show(view)
        return (view, completer)
    }

    @Test func aListComesWhenItsAnswerDoes() {
        let (view, completer) = late()
        type("ord", in: view)
        #expect(!view.completions.isOpen)
        completer.answer()
        #expect(titles(view) == ["order_totals", "orders"])
    }

    /// Only the answer to what is there now counts: there was one asked for with each letter.
    @Test func anAnswerForATextOrACursorThatMovedOnIsDropped() {
        let (view, completer) = late()
        type("or", in: view)
        completer.words = ["orders", "order_totals", "oranges"]
        type("d", in: view)
        completer.answer()
        #expect(titles(view) == ["order_totals", "orders"])

        view.completions.close()
        type("e", in: view)
        view.setSelectedRange(NSRange(location: 0, length: 0))
        completer.answer()
        #expect(!view.completions.isOpen)

        view.setSelectedRange(NSRange(location: 4, length: 0))
        type("r", in: view)
        window.makeFirstResponder(nil)
        completer.answer()
        #expect(!view.completions.isOpen)
    }

    @Test func aLaterAnswerBringsTheListUpToDate() {
        let (view, completer) = late()
        type("ord", in: view)
        completer.answer(again: true)
        #expect(titles(view) == ["order_totals", "orders"])
        completer.words.append("ordinals")
        completer.answer(again: true)
        #expect(titles(view) == ["order_totals", "orders", "ordinals"])
        // Not under the user's hand: a row was chosen.
        view.doCommand(by: #selector(NSResponder.moveDown(_:)))
        completer.words.append("ordeal")
        completer.answer(again: true)
        #expect(titles(view) == ["order_totals", "orders", "ordinals"] && view.completions.selected?.title == "orders")
    }

    @Test func aLaterAnswerDoesNotBringBackAListThatWasSentAway() {
        let (view, completer) = late()
        type("ord", in: view)
        completer.answer(again: true)
        view.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        #expect(!view.completions.isOpen)
        completer.answer(again: true)
        #expect(!view.completions.isOpen)
    }

    @Test func aLaterAnswerDoesNotBringBackAListWhoseWordWasWritten() {
        let (view, completer) = late()
        type("ord", in: view)
        completer.answer(again: true)
        view.doCommand(by: #selector(NSResponder.insertTab(_:)))
        #expect(view.string == "order_totals")
        completer.answer(again: true)
        #expect(!view.completions.isOpen && view.string == "order_totals")
    }

    /// The list on screen is still the one for a letter before, and what it
    /// says is written or would be is not so any more.
    @Test func aListForAnEarlierTextIsNotAccepted() {
        for words in [["ord", "orders"], ["orders", "ordinals"]] {
            func outdated() -> (CodeTextView, WordsCompleter) {
                let (view, completer) = late()
                completer.words = words
                type("ord", in: view)
                completer.answer()
                #expect(titles(view) == words)
                type("e", in: view)
                #expect(titles(view) == words)
                return (view, completer)
            }
            // Tab asks again, and so does a click.
            for accept in [{ $0.doCommand(by: #selector(NSResponder.insertTab(_:))) }, { $0.completions.onAccept?() }] as [(CodeTextView) -> Void] {
                let (view, completer) = outdated()
                accept(view)
                #expect(view.string == "orde" && !view.completions.isOpen)
                completer.answer()
                #expect(view.string == "orde" && titles(view) == ["orders"])
                accept(view)
                #expect(view.string == "orders" && !view.completions.isOpen)
            }
            // Return is a new line.
            let (view, _) = outdated()
            view.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            #expect(view.string == "orde\n")
        }
    }

    /// Tab asked, and waits for the answer to know what it does.
    @Test func aKeyThatAskedGetsItsAnswerLater() {
        let (view, completer) = late()
        type("ord", in: view)
        completer.answer()
        view.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        view.doCommand(by: #selector(NSResponder.insertTab(_:)))
        #expect(!view.completions.isOpen && view.string == "ord")
        completer.answer()
        #expect(titles(view) == ["order_totals", "orders"])

        // Where there is nothing to complete, Tab is a tab after all.
        view.string = ""
        type("a ", in: view)
        completer.answer()
        completer.words = []
        view.doCommand(by: #selector(NSResponder.insertTab(_:)))
        #expect(view.string == "a ")
        completer.answer()
        #expect(view.string == "a ")
    }

    // MARK: The hint

    @MainActor private final class CountingHinter: CodeHinter {
        var asked = 0

        func hint(at cursor: Int, in text: String) -> CodeHint? {
            asked += 1
            guard let open = text.firstIndex(of: "(") else { return nil }
            return CodeHint(
                open: text.distance(from: text.startIndex, to: open),
                forms: [.init(name: "f", parameters: ["a"], current: 0, fits: true)], current: .init(parameter: "a", place: "1 of 1"))
        }
    }

    @Test func theHintIsWorkedOutOnceForAKey() {
        let (view, hinter) = (CodeTextView(), CountingHinter())
        var language = EditorLanguage.words(WordsCompleter())
        language.hinter = hinter
        view.language = language
        show(view)
        type("f", in: view)
        hinter.asked = 0
        type("(", in: view)
        #expect(hinter.asked == 1 && view.parameterHint.isOpen)
        // With the list open as well.
        type("or", in: view)
        #expect(hinter.asked == 3 && view.completions.isOpen)
        view.doCommand(by: #selector(NSResponder.deleteBackward(_:)))
        #expect(hinter.asked == 4)
    }

    // MARK: A language read with a grammar

    @Test func aGrammarColorsItsLanguageInTheOneEditor() throws {
        let view = CodeTextView()
        view.language = EditorLanguages.withC.language("c")
        show(view)
        view.string = "/* a\n b */ int main(void) { return \"x\"; }"
        view.finishReading()
        func color(of word: String) -> NSColor? {
            view.drawn(.foregroundColor, at: (view.string as NSString).range(of: word).location) as? NSColor
        }
        #expect(color(of: "b */") == colors.comment)
        #expect(color(of: "int") == colors.typeName)
        #expect(color(of: "return") == colors.keyword)
        #expect(color(of: "\"x\"") == colors.string)
        // It lists nothing, and Tab is a tab.
        view.setSelectedRange(NSRange(location: view.string.utf16.count, length: 0))
        type("\nre", in: view)
        #expect(!view.completions.isOpen)
        view.doCommand(by: #selector(NSResponder.insertTab(_:)))
        #expect(view.string.hasSuffix("re\t"))
    }

    /// One that would end the app, and others that cannot be read.
    @Test(arguments: [
        ##"{"scopeName":"source.t","patterns":[{"include":"#a"}],"repository":{"a":{"patterns":[{"include":"#a"}]}}}"##,
        ##"{"scopeName":"source.t","patterns":[{"include":"##,
        ##"{"scopeName":"source.t","patterns":[{"match":"(x","name":"keyword"}]}"##,
    ])
    func aGrammarThatCannotBeUsedLeavesTheTextPlain(json: String) {
        let languages = EditorLanguages()
        #expect(!languages.register(grammar: Data(json.utf8), as: "t"))
        #expect(languages.language("t") == nil)
        let view = CodeTextView()
        view.language = languages.language("t")
        show(view)
        type("x (x) 1", in: view)
        #expect(view.string == "x (x) 1")
        #expect((0..<7).allSatisfy { (view.drawn(.foregroundColor, at: $0) as? NSColor ?? colors.text) == colors.text })
    }

    // MARK: To look at

    /// Draws editors to files, with what floats over them: set `EDITOR_SHOTS` to a folder.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["EDITOR_SHOTS"] != nil))
    func drawTheEditors() async throws {
        let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["EDITOR_SHOTS"]!)
        var light = Appearance()
        light.systemIsDark = false
        func shot(_ name: String, _ view: CodeTextView, _ appearance: Appearance = Appearance()) throws {
            let scroll = try #require(view.enclosingScrollView)
            scroll.layoutSubtreeIfNeeded()
            let image = NSImage(size: scroll.bounds.size)
            image.lockFocus()
            let drawn = try #require(scroll.bitmapImageRepForCachingDisplay(in: scroll.bounds))
            scroll.cacheDisplay(in: scroll.bounds, to: drawn)
            drawn.draw(in: scroll.bounds)
            for child in window.childWindows ?? [] {
                guard let content = child.contentView, let over = content.bitmapImageRepForCachingDisplay(in: content.bounds)
                else { continue }
                content.cacheDisplay(in: content.bounds, to: over)
                over.draw(in: NSRect(
                    x: child.frame.minX - window.frame.minX, y: child.frame.minY - window.frame.minY,
                    width: child.frame.width, height: child.frame.height))
            }
            image.unlockFocus()
            let data = try #require(image.tiffRepresentation.flatMap { NSBitmapImageRep(data: $0) }?.representation(using: .png, properties: [:]))
            try data.write(to: folder.appendingPathComponent("\(name).png"))
        }
        func place(_ view: CodeTextView, _ appearance: Appearance) {
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 600, height: 300))
            view.fill(scroll)
            window.contentView = scroll
            view.apply(appearance)
            window.makeFirstResponder(view)
        }

        for (name, appearance) in [("", Appearance()), ("-light", light)] {
            let sql = SQLEditing()
            let tables = ["orders", "order_totals", "customers"].map { CatalogNode(name: $0, kind: "table") }
            sql.names = { .init(catalog: [CatalogNode(name: "public", kind: "schema", children: tables)], schema: "public", database: "app") }
            sql.dialect = Drivers.registry.driver("postgres")?.dialect
            place(sql.editor, appearance)
            sql.editor.string = "-- What each customer owes\nselect c.name, sum(o.total) as owed, 'open' as state\nfrom customers c\njoin "
            sql.editor.setSelectedRange(NSRange(location: sql.editor.string.utf16.count, length: 0))
            type("ord", in: sql.editor)
            #expect(sql.editor.completions.isOpen)
            try shot("sql-list\(name)", sql.editor)

            sql.editor.string = "select nme, ag\nfrom peple\nwhere 1 = 1\n  and total > 10"
            func problem(_ word: String, _ message: String, _ severity: CodeProblem.Severity = .error) -> CodeProblem {
                CodeProblem(
                    range: (sql.editor.string as NSString).range(of: word), message: message, severity: severity,
                    version: sql.editor.version)
            }
            sql.editor.setProblems([problem("nme", "No column nme"), problem("1 = 1", "Always true", .warning)], from: "check")
            sql.editor.setProblems([problem("peple", "No table peple")], from: "run")
            sql.editor.setSelectedRange(NSRange(location: sql.editor.string.utf16.count, length: 0))
            try shot("problems\(name)", sql.editor)

            let c = CodeTextView()
            c.language = EditorLanguages.withC.language("c")
            place(c, appearance)
            c.string = """
                #include <stdio.h>
                #define MAX(a, b) ((a) > (b) ? (a) : (b))

                /* Counts the arguments,
                   and says so. */
                static const char *names[] = { "none", "one", "ma\\"ny" };

                int main(int argc, char **argv) {
                    unsigned long total = 0x1F + 2.5e3f; // made up
                    for (int i = 0; i < argc; i++) {
                        total += sizeof(argv[i]) + 'a';
                    }
                    #if 0
                    printf("never\\n");
                    #endif
                    return printf("%s: %lu\\n", names[MAX(argc, 2) - 2], total) > 0 ? 0 : 1;
                }
                """
            c.setSelectedRange(NSRange(location: 0, length: 0))
            // A grammar reads in slices, with the rest after the keys there are.
            #expect(await waitUntil { c.coloring.document.isUpToDate })
            try shot("c\(name)", c)

            let script = "#!/bin/bash\n# Ships it.\nset -euo pipefail\nfor region in us eu; do\n  ./deploy.sh --out=\"$HOME/out\" \"$region\"\ndone\n"
            for (kind, languages) in [("script", EditorLanguages.standard), ("script-plain", EditorLanguages())] {
                let bash = BashEditing(languages: languages)
                place(bash.editor, appearance)
                bash.editor.string = script
                bash.editor.setSelectedRange(NSRange(location: script.utf16.count, length: 0))
                type("dis", in: bash.editor)
                try shot("\(kind)\(name)", bash.editor)
                bash.editor.closeCompletions()
            }

            // Brackets, each key typed: the closing ones are the editor's.
            func keys(_ text: String, in view: CodeTextView) {
                for character in text {
                    view.insertText(String(character), replacementRange: NSRange(location: NSNotFound, length: 0))
                    view.finishReading()
                }
                view.closeCompletions()
            }
            let newline = #selector(NSResponder.insertNewline(_:))
            let query = SQLEditing()
            query.dialect = sql.dialect
            place(query.editor, appearance)
            keys("select coalesce(sum(o.total), 0), ('{1,2}'::int[])[1]\nfrom orders o\nwhere o.state in (", in: query.editor)
            query.editor.doCommand(by: newline)
            keys("'open', 'paid (late)'", in: query.editor)
            try shot("sql-brackets\(name)", query.editor)

            let code = CodeTextView()
            code.language = EditorLanguages.withC.language("c")
            place(code, appearance)
            keys("int main(int argc, char **argv) {", in: code)
            code.doCommand(by: newline)
            keys("puts(argv[0]); /* not (here */\nreturn f(\"a (b\", (argc + 1) * 2);", in: code)
            try shot("c-brackets\(name)", code)

            let bash = BashEditing()
            place(bash.editor, appearance)
            keys("files=(a b)\necho \"found $(ls /tmp | wc -l) in ${HOME} (not here)\"\nif [[ -f \"$(dirname \"$0\")/x\" ]]; then\n\tmain() {", in: bash.editor)
            bash.editor.doCommand(by: newline)
            keys("echo ${files[0]}", in: bash.editor)
            try shot("script-brackets\(name)", bash.editor)

            // Indentation, each key typed and Return pressed for each line: the indents are the editor's.
            func lines(_ text: String, in view: CodeTextView) {
                for (index, line) in text.components(separatedBy: "\n").enumerated() {
                    if index > 0 {
                        view.doCommand(by: newline)
                        view.finishReading()
                    }
                    keys(line, in: view)
                }
            }
            let routine = SQLEditing()
            routine.dialect = sql.dialect
            place(routine.editor, appearance)
            lines(
                "begin;\nupdate orders set state = 'paid';\ncommit;\ncreate function owed(who int) returns numeric language plpgsql as $$\nbegin\nif who is null then\nreturn 0;\nelse\nreturn (select case\nwhen sum(total) > 0 then sum(total)\nelse 0\nend from orders where customer = who);\nend if;\nend\n$$;",
                in: routine.editor)
            try shot("sql-indent\(name)", routine.editor)

            // Spaces, two wide.
            let loop = BashEditing()
            loop.editor.language?.indent = { CodeIndent(usesSpaces: true, width: 2) }
            place(loop.editor, appearance)
            lines(
                "for region in us eu; do\nif [[ -d $region ]]; then\necho done with $region\nelse\ncase $region in\nus) echo west ;;\nesac\nfi\ndone\nfile=1",
                in: loop.editor)
            try shot("script-indent\(name)", loop.editor)

            // Tabs that look eight wide, and a closing bracket typed on its own line.
            let wide = CodeTextView()
            var c8 = EditorLanguages.withC.language("c")
            c8?.indent = { CodeIndent(usesSpaces: false, width: 8) }
            wide.language = c8
            place(wide, appearance)
            lines("int main(void)\n{\nfor (int i = 0; i < 3; i++) {\nputs(\"x\");", in: wide)
            wide.setSelectedRange(NSRange(location: wide.string.utf16.count, length: 0))
            lines("\nint a[] = {\n1, 2,\n", in: wide)
            keys("};", in: wide)
            try shot("c-indent\(name)", wide)
            try (routine.editor.string + "\n=====\n" + loop.editor.string + "\n=====\n" + wide.string)
                .replacingOccurrences(of: "\t", with: "→")
                .write(to: folder.appendingPathComponent("indent\(name).txt"), atomically: true, encoding: .utf8)
        }
    }
}
