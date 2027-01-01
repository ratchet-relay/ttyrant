import AppKit
import PostgresDriver
import Testing
@testable import TTYrantKit
@testable import TTYrantUI

extension NSTextView {
    /// What a character is drawn with, whether from the text or from the layout.
    func drawn(_ key: NSAttributedString.Key, at location: Int) -> Any? {
        layoutManager?.temporaryAttribute(key, atCharacterIndex: location, effectiveRange: nil)
            ?? textStorage?.attribute(key, at: location, effectiveRange: nil)
    }
}

private struct SeededNumbers: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state ^ (state >> 29)
    }
}

@MainActor
@Suite struct CodeColoringTests {
    enum Editor: CaseIterable {
        case sql, bash
        /// Read by a grammar, a line at a time.
        case c
    }

    private let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 600, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
    private let light = EditorColors(Appearance())
    private let other: EditorColors = {
        var colors = EditorColors(Appearance())
        (colors.text, colors.keyword, colors.string) = (.brown, .orange, .magenta)
        return colors
    }()

    private func view(_ editor: Editor, _ text: String) -> CodeTextView {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 600, height: 300))
        let view: CodeTextView
        switch editor {
        case .sql:
            let sql = SQLEditing()
            sql.marksMacroValues = true
            sql.dialect = PostgresDriver().dialect
            view = sql.editor
        case .bash: view = BashEditing().editor
        case .c:
            view = CodeTextView()
            view.language = EditorLanguages.withC.language("c")
        }
        view.fill(scroll)
        window.isReleasedWhenClosed = false
        window.contentView = scroll
        window.makeFirstResponder(view)
        view.string = text
        color(view, light)
        view.finishReading()
        return view
    }

    private func color(_ view: CodeTextView, _ colors: EditorColors, size: CGFloat = 12) {
        let font = NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
        view.look = .init(font: font, text: colors.text, colors: colors)
    }

    /// Styles are drawn over the text like the colors: nothing of them is in
    /// the text itself, where AppKit would lay it out again at every key.
    @Test(arguments: Editor.allCases) func aStyleIsDrawnWithItsKindAndGoesWithIt(editor: Editor) throws {
        let (text, opening) =
            switch editor {
            case .c: ("int a; /* b */ return 1;\nint c;", "/*")
            case .sql: ("select 1 -- b\nselect 2", "--")
            case .bash: ("if x # b\nthen y", "#")
            }
        let view = view(editor, text)
        let plain = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let comment = (text as NSString).range(of: "b").location
        let keys: [NSAttributedString.Key] = [.obliqueness, .strokeWidth, .underlineStyle, .strikethroughStyle]
        func styles(at location: Int) -> Set<NSAttributedString.Key> {
            Set(keys.filter { view.layoutManager?.temporaryAttribute($0, atCharacterIndex: location, effectiveRange: nil) != nil })
        }
        func textIsPlain() -> Bool {
            (0..<view.string.utf16.count).allSatisfy { location in
                view.textStorage?.attribute(.font, at: location, effectiveRange: nil) as? NSFont == plain
                    && keys.allSatisfy { view.textStorage?.attribute($0, at: location, effectiveRange: nil) == nil }
            }
        }
        #expect(styles(at: comment).isEmpty && styles(at: 0).isEmpty)

        var styled = light
        styled.styles = [.comment: [.italic, .bold], .keyword: .underline, .typeName: [.underline, .strikethrough]]
        color(view, styled)
        view.finishReading()
        #expect(styles(at: comment) == [.obliqueness, .strokeWidth])
        #expect(view.drawn(.strokeColor, at: comment) as? NSColor == styled.comment)
        #expect(styles(at: 0) == (editor == .c ? [.underlineStyle, .strikethroughStyle] : [.underlineStyle]))
        #expect(styles(at: text.utf16.count - 1).isEmpty && textIsPlain())

        // Typed into the comment, and then the comment is one no more.
        view.insertText("c", replacementRange: NSRange(location: comment + 1, length: 0))
        view.finishReading()
        #expect(styles(at: comment + 1) == [.obliqueness, .strokeWidth])
        view.insertText("", replacementRange: (text as NSString).range(of: opening))
        view.finishReading()
        #expect(styles(at: comment).isEmpty && textIsPlain())

        // A theme without styles leaves none behind.
        color(view, other)
        view.finishReading()
        #expect((0..<view.string.utf16.count).allSatisfy { styles(at: $0).isEmpty })
    }

    /// The color each character should have, from reading all of the text now.
    private func expected(_ editor: Editor, _ text: String, _ colors: EditorColors) -> [NSColor] {
        var all = Array(repeating: colors.text, count: text.utf16.count)
        if editor == .c {
            let fresh = CodeDocument(text, syntax: EditorLanguages.withC.language("c")?.syntax)
            while !fresh.isUpToDate { _ = fresh.update(within: .seconds(1)) }
            for line in 0..<fresh.count {
                let start = fresh.range(of: line).location
                for token in fresh.tokens(of: line) {
                    for at in token.range.location..<NSMaxRange(token.range) { all[start + at] = colors.color(token.kind) }
                }
            }
            return all
        }
        let tokens = editor == .bash
            ? BashSyntax().read(text) : SQLSyntax(dialect: PostgresDriver().dialect, marksMacroValues: true).read(text)
        for token in tokens { for at in token.range.location..<NSMaxRange(token.range) { all[at] = colors.color(token.kind) } }
        return all
    }

    private func expectColors(_ editor: Editor, _ view: CodeTextView, _ colors: EditorColors, _ when: String) {
        view.finishReading()
        let units = Array(view.string.utf16)
        let wrong = zip(units.indices, expected(editor, view.string, colors)).first { at, color in
            // A line break has no color to see.
            ![10, 13].contains(units[at]) && view.drawn(.foregroundColor, at: at) as? NSColor != color
        }
        #expect(wrong == nil, "\(editor) \(when): \(view.string.debugDescription)")
    }

    @Test(arguments: Editor.allCases) func aKeyColorsOnlyItsLine(editor: Editor) {
        let view = view(editor, Array(repeating: "select 'a' -- b", count: 50).joined(separator: "\n"))
        view.insertText("x", replacementRange: NSRange(location: 16 * 20 + 6, length: 0))
        #expect(view.coloring.colored == [20])
        expectColors(editor, view, light, "after a key")
        // The layout stays as it is below: nothing is changed in the text itself.
        #expect(view.textStorage?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == light.text)
    }

    /// Typing, pasting, undoing, redoing and other themes, in any order.
    @Test(arguments: Editor.allCases, 0..<3) func theColorsAreThoseOfTheTextAfterAnyEdits(editor: Editor, seed: UInt64) {
        var numbers = SeededNumbers(state: seed &* 104_729 &+ 7)
        let pieces = ["'", "\"", "\n", "\r\n", "/*", "*/", "-- x", "# y", "select ", "{$a}", "$$", "$(", ")", "😀", "if ", "1", "echo a\n"]
        for _ in 0..<6 {
            let view = view(editor, (0..<25).map { _ in pieces.randomElement(using: &numbers)! }.joined())
            var colors = light
            expectColors(editor, view, colors, "opened")
            for _ in 0..<25 {
                let length = view.string.utf16.count
                var range = NSRange(location: Int.random(in: 0...length, using: &numbers), length: 0)
                range.length = Int.random(in: 0...min(8, length - range.location), using: &numbers)
                if length > 0 { range = (view.string as NSString).rangeOfComposedCharacterSequences(for: range) }
                let what = Int.random(in: 0..<10, using: &numbers)
                switch what {
                case 0, 1: view.undoManager?.undo()
                case 2: view.undoManager?.redo()
                case 3:
                    colors = colors == light ? other : light
                    color(view, colors, size: colors == light ? 12 : 14)
                case 4:
                    view.setSelectedRange(range)
                    view.deleteBackward(nil)
                case 5: view.string = pieces.randomElement(using: &numbers)! + view.string
                default: view.insertText(pieces.randomElement(using: &numbers)!, replacementRange: range)
                }
                if Bool.random(using: &numbers) { RunLoop.main.run(until: Date()) }
                expectColors(editor, view, colors, "after \(what)")
            }
        }
    }

    /// What is undone brings back text as it was made, in the font and color of then.
    @Test func undoneTextIsInTheThemeOfNow() {
        let view = view(.bash, "")
        view.insertText("foo bar", replacementRange: NSRange(location: 0, length: 0))
        view.breakUndoCoalescing()
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        view.insertText("", replacementRange: NSRange(location: 3, length: 4))
        color(view, other, size: 20)
        view.undoManager?.undo()
        #expect(view.string == "foo bar")
        #expect((view.drawn(.font, at: 5) as? NSFont)?.pointSize == 20)
        #expect(view.drawn(.foregroundColor, at: 5) as? NSColor == other.text)
    }

    /// The font has no emoji: AppKit gives those one that does, which is not to be taken away.
    @Test(arguments: Editor.allCases) func anEmojiKeepsItsFont(editor: Editor) {
        let view = view(editor, "")
        view.insertText("a😀b", replacementRange: NSRange(location: 0, length: 0))
        view.insertText("c", replacementRange: NSRange(location: 4, length: 0))
        #expect((view.drawn(.font, at: 1) as? NSFont)?.fontName.contains("Emoji") == true)
        #expect((view.drawn(.font, at: 4) as? NSFont)?.fontName.contains("Emoji") == false)
    }

    /// AppKit takes a millisecond for each color once it has those of a whole long script.
    @Test func aLongTextIsColoredWhereItIsSeen() throws {
        let line = "select 'a' -- b\n"
        let view = view(.sql, String(repeating: line, count: 5000))
        func drawn(_ row: Int) -> NSColor? { view.drawn(.foregroundColor, at: row * line.utf16.count) as? NSColor }
        func draw() throws {
            let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.visibleRect))
            view.cacheDisplay(in: view.visibleRect, to: image)
        }
        #expect(drawn(0) == light.keyword && drawn(4000) == light.text)
        view.scrollRangeToVisible(NSRange(location: 4000 * line.utf16.count, length: 0))
        #expect(view.visibleRect.minY > 10_000)
        try draw()
        #expect(drawn(4000) == light.keyword && drawn(2000) == light.text)

        // What an edit changes out of sight has its new color once it is seen.
        func below() -> NSColor? { view.drawn(.foregroundColor, at: 2 + 4000 * line.utf16.count) as? NSColor }
        view.scrollRangeToVisible(NSRange(location: 0, length: 0))
        try draw()
        view.insertText("/*", replacementRange: NSRange(location: 0, length: 0))
        view.finishReading()
        try draw()
        #expect(view.drawn(.foregroundColor, at: 2) as? NSColor == light.comment && below() == light.keyword)
        view.scrollRangeToVisible(NSRange(location: 4000 * line.utf16.count, length: 0))
        try draw()
        #expect(below() == light.comment)
        // So has what another theme changes.
        color(view, other)
        try draw()
        #expect(below() == other.comment && view.drawn(.foregroundColor, at: 2) as? NSColor == light.comment)
        view.scrollRangeToVisible(NSRange(location: 0, length: 0))
        try draw()
        #expect(view.drawn(.foregroundColor, at: 2) as? NSColor == other.comment)
    }

    /// AppKit draws some of what is out of sight ahead of scrolling, and draws it again only for other colors.
    @Test func whatIsDrawnAheadOfScrollingIsColoredToo() {
        let line = "select 'a' -- b\n"
        let view = view(.sql, String(repeating: line, count: 5000))
        func drawn(_ row: Int) -> NSColor? { view.drawn(.foregroundColor, at: 2 + row * line.utf16.count) as? NSColor }
        let rect = NSRect(x: 0, y: 0, width: view.bounds.width, height: 400 * 14)
        view.prepareContent(in: rect)
        // As AppKit has it once the editor was idle for a while.
        view.preparedContentRect = rect
        view.insertText("/*", replacementRange: NSRange(location: 0, length: 0))
        view.finishReading()
        #expect(drawn(350) == light.comment && drawn(4000) == light.text)
        color(view, other)
        #expect(drawn(350) == other.comment)
    }

    /// What is slow to read is colored in parts, without another key.
    @Test func theRestIsColoredLater() async {
        struct Slow: LineSyntax {
            func read(_ line: String, after state: Int?) -> (tokens: [CodeToken], end: Int) {
                Thread.sleep(forTimeInterval: 0.002)
                return ([CodeToken(kind: .string, range: NSRange(location: 0, length: line.utf16.count))], 0)
            }
        }
        let view = view(.bash, Array(repeating: "abc", count: 40).joined(separator: "\n"))
        view.coloring.document.syntax = .byLine(Slow())
        view.insertText("d", replacementRange: NSRange(location: 0, length: 0))
        #expect(view.drawn(.foregroundColor, at: 0) as? NSColor == light.string)
        #expect(!view.coloring.document.isUpToDate)
        #expect(await waitUntil { view.coloring.document.isUpToDate })
        #expect(view.drawn(.foregroundColor, at: view.string.utf16.count - 1) as? NSColor == light.string)
    }

    @Test func anErrorsMarkAndTheFlashLeaveTheColors() async {
        let view = view(.sql, "select 'a';\nselect 2;")
        view.setProblems([CodeProblem(range: NSRange(location: 7, length: 3), message: "No such thing", version: view.version)], from: "run")
        view.flash(NSRange(location: 0, length: 11))
        #expect(view.drawn(.underlineStyle, at: 8) != nil && view.drawn(.backgroundColor, at: 8) != nil)
        expectColors(.sql, view, light, "marked")
        await view.flashing?.value
        #expect(view.drawn(.underlineStyle, at: 8) != nil && view.drawn(.backgroundColor, at: 8) == nil)
        view.insertText(" ", replacementRange: NSRange(location: 20, length: 0))
        #expect(view.drawn(.underlineStyle, at: 8) == nil && view.drawn(.underlineColor, at: 8) == nil)
        expectColors(.sql, view, light, "edited")
    }
}
