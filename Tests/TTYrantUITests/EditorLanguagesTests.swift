import AppKit
import Testing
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

    /// As a plugin with only a grammar would: it colors, and nothing more.
    @Test func aLanguageThatOnlyColorsRegistersWithNothingToBeGiven() throws {
        let languages = EditorLanguages()
        languages.register(EditorLanguage(id: "numbers", syntax: .byLine(NumbersSyntax())))
        let view = CodeTextView()
        view.language = try #require(languages.language("numbers"))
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
}
