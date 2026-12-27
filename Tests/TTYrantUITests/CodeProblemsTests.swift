import AppKit
import PostgresDriver
import Testing
import TTYrantKit
@testable import TTYrantUI

/// What is wrong in an editor's text, from whoever reports it: marked for
/// as long as the text is the one it was found in.
@MainActor
@Suite struct CodeProblemsTests {
    private let view = CodeTextView()
    private let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 600, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
    private let text = "select nme, ag\nfrom peple\nwhere 1 = 1"

    init() {
        window.isReleasedWhenClosed = false
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 600, height: 300))
        view.fill(scroll)
        let colors = EditorColors(Appearance())
        view.look = .init(font: .monospacedSystemFont(ofSize: 12, weight: .regular), text: colors.text, colors: colors)
        window.contentView = scroll
        window.makeFirstResponder(view)
        view.string = text
    }

    private func problem(_ word: String, _ message: String, _ severity: CodeProblem.Severity = .error) -> CodeProblem {
        CodeProblem(range: (view.string as NSString).range(of: word), message: message, severity: severity, version: view.version)
    }

    private func underline(at location: Int) -> NSColor? {
        view.drawn(.underlineStyle, at: location) == nil ? nil : view.drawn(.underlineColor, at: location) as? NSColor
    }

    /// The middle of the character at `location`, in the editor.
    private func point(at location: Int) -> NSPoint {
        let layout = view.layoutManager!
        let rect = layout.boundingRect(
            forGlyphRange: layout.glyphRange(forCharacterRange: NSRange(location: location, length: 1), actualCharacterRange: nil),
            in: view.textContainer!)
        return NSPoint(x: rect.midX + view.textContainerOrigin.x, y: rect.midY + view.textContainerOrigin.y)
    }

    @Test func severalFromTwoSourcesShowAtOnceEachWithItsMessage() {
        view.setProblems([problem("nme", "No column nme"), problem("ag", "No column ag")], from: "check")
        view.setProblems([problem("peple", "No table peple")], from: "run")
        #expect(view.problems.shown.map(\.message) == ["No column nme", "No column ag", "No table peple"])
        // Each is underlined, and what is between them is not.
        for location in [7, 9, 12, 13, 20, 24] { #expect(underline(at: location) == .systemRed, "\(location)") }
        for location in [0, 6, 10, 11, 14, 15, 19, 25, 30] { #expect(underline(at: location) == nil, "\(location)") }
        // Each says what it is, under the pointer.
        #expect(view.problems.message(at: point(at: 8)) == "No column nme")
        #expect(view.problems.message(at: point(at: 12)) == "No column ag")
        #expect(view.problems.message(at: point(at: 22)) == "No table peple")
        #expect(view.problems.message(at: point(at: 2)) == nil)
        #expect(view.problems.message(at: NSPoint(x: 500, y: 200)) == nil)
        // The numbers of their lines have their color.
        #expect(view.lineNumbers?.marks == [1: .systemRed, 2: .systemRed])
    }

    @Test func aSourceReplacesOnlyWhatItReported() {
        view.setProblems([problem("nme", "No column nme"), problem("ag", "No column ag")], from: "check")
        view.setProblems([problem("peple", "No table peple")], from: "run")
        view.setProblems([problem("ag", "No column ag")], from: "check")
        #expect(view.problems.shown.map(\.message) == ["No column ag", "No table peple"])
        #expect(underline(at: 8) == nil && underline(at: 12) == .systemRed && underline(at: 22) == .systemRed)
        view.setProblems([], from: "run")
        #expect(view.problems.shown.map(\.message) == ["No column ag"])
        #expect(underline(at: 22) == nil && view.lineNumbers?.marks == [1: .systemRed])
        view.setProblems([], from: "check")
        #expect(view.problems.shown.isEmpty && underline(at: 12) == nil && view.lineNumbers?.marks == [:])
        #expect(view.problems.message(at: point(at: 12)) == nil)
    }

    @Test func oneForAnOlderVersionOfTheTextDoesNotShow() {
        let old = problem("peple", "No table peple")
        view.insertText("x", replacementRange: NSRange(location: 0, length: 0))
        #expect(view.version > old.version)
        view.setProblems([old, problem("nme", "No column nme")], from: "run")
        #expect(view.problems.shown.map(\.message) == ["No column nme"])
        #expect(underline(at: 22) == nil && underline(at: 9) == .systemRed)
        // Nor one that points outside the text, or at nothing.
        view.setProblems(
            [
                CodeProblem(range: NSRange(location: 30, length: 40), message: "Beyond", version: view.version),
                CodeProblem(range: NSRange(location: 3, length: 0), message: "Nothing", version: view.version),
            ], from: "check")
        #expect(view.problems.shown.map(\.message) == ["No column nme"])
    }

    @Test func theyGoWhenTheTextChanges() {
        view.setProblems([problem("nme", "No column nme")], from: "check")
        view.setProblems([problem("peple", "No table peple")], from: "run")
        view.setSelectedRange(NSRange(location: view.string.utf16.count, length: 0))
        #expect(view.problems.shown.count == 2)
        view.insertText(";", replacementRange: view.selectedRange())
        #expect(view.problems.shown.isEmpty && underline(at: 8) == nil && underline(at: 22) == nil)
        #expect(view.lineNumbers?.marks == [:])
        // By undoing as well, and by another text.
        view.setProblems([problem("nme", "No column nme")], from: "check")
        view.undoManager?.undo()
        #expect(view.string == text && view.problems.shown.isEmpty && underline(at: 8) == nil)
        view.setProblems([problem("nme", "No column nme")], from: "check")
        view.string = "select 1"
        #expect(view.problems.shown.isEmpty)
    }

    @Test func theyStayThroughAnotherThemeAndTheCursorStaysWhereItIs() {
        view.setSelectedRange(NSRange(location: 3, length: 2))
        view.setProblems([problem("nme", "No column nme")], from: "check")
        #expect(view.selectedRange() == NSRange(location: 3, length: 2))
        var colors = EditorColors(Appearance())
        colors.keyword = .orange
        view.look = .init(font: .monospacedSystemFont(ofSize: 15, weight: .regular), text: colors.text, colors: colors)
        #expect(view.problems.shown.count == 1 && underline(at: 8) == .systemRed)
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        #expect(view.problems.message(at: point(at: 8)) == "No column nme")
    }

    /// A theme can underline a kind of code, with the attribute the marks use.
    @Test func theyAndAThemesUnderlinesLeaveEachOtherAlone() {
        func style(at location: Int) -> Int? { view.drawn(.underlineStyle, at: location) as? Int }
        let (thin, thick) = (NSUnderlineStyle.single.rawValue, NSUnderlineStyle.thick.rawValue)
        let sql = SQLEditing()
        sql.dialect = PostgresDriver().dialect
        view.language = sql.editor.language
        var colors = EditorColors(Appearance())
        colors.styles = [.keyword: .underline]
        view.look = .init(font: .monospacedSystemFont(ofSize: 12, weight: .regular), text: colors.text, colors: colors)
        view.finishReading()
        let (from, whereAt) = ((text as NSString).range(of: "from").location, (text as NSString).range(of: "where").location)
        #expect(style(at: 0) == thin && style(at: from) == thin && style(at: 8) == nil)

        // Showing a problem takes no keyword's underline off.
        var marked = problem("nme", "No column nme")
        marked.movesWithText = true
        view.setProblems([marked], from: "check")
        #expect(style(at: 0) == thin && style(at: from) == thin && style(at: whereAt) == thin)
        #expect(style(at: 8) == thick && underline(at: 8) == .systemRed)

        // Typing on its line colors the line again, which takes no mark off.
        view.insertText(",", replacementRange: NSRange(location: 14, length: 0))
        view.finishReading()
        #expect(style(at: 8) == thick && underline(at: 8) == .systemRed)
        #expect(style(at: 0) == thin && style(at: from + 1) == thin)

        // With the problem gone its place has what the theme gives it.
        view.setProblems([], from: "check")
        #expect(style(at: 8) == nil && style(at: 0) == thin && style(at: whereAt + 1) == thin)
        view.setProblems([problem("select", "Not allowed")], from: "check")
        #expect(style(at: 0) == thick)
        view.setProblems([], from: "check")
        #expect(style(at: 0) == thin)
    }

    @Test func aWarningIsYellowAndAnErrorIsOverIt() {
        view.setProblems([problem("nme, ag", "Too few", .warning), problem("where 1 = 1", "Always true", .warning)], from: "check")
        view.setProblems([problem("ag", "No column ag")], from: "run")
        #expect(underline(at: 8) == .systemYellow && underline(at: 12) == .systemRed && underline(at: 30) == .systemYellow)
        #expect(view.lineNumbers?.marks == [1: .systemRed, 3: .systemYellow])
        // Both say what they are where they meet.
        #expect(view.problems.message(at: point(at: 12)) == "Too few\nNo column ag")
    }

    @Test func oneOverSeveralLinesMarksEachOfThem() {
        view.setProblems([problem("ag\nfrom peple\nwhere", "Not a query")], from: "check")
        #expect(view.lineNumbers?.marks == [1: .systemRed, 2: .systemRed, 3: .systemRed])
    }

    @Test func voiceOverGoesThroughThemAndIsToldOfNewOnes() {
        view.setProblems([problem("peple", "No table peple")], from: "run")
        #expect(view.problems.announced == "No table peple")
        #expect(view.accessibilityCustomRotors().map(\.label) == ["Problems"])
        view.setProblems([problem("nme", "No column nme"), problem("ag", "No column ag", .warning)], from: "check")
        #expect(view.problems.announced == "2 problems. No column nme")
        view.setProblems([problem("peple", "Not a table"), problem("peple", "No table peple")], from: "run")
        #expect(view.problems.announced == "Not a table")

        var at: NSRange?
        var labels: [String] = []
        while let place = view.problems.place(from: at, forward: true) {
            labels.append(place.label)
            at = place.range
        }
        #expect(labels == ["Error: No column nme", "Warning: No column ag", "Error: No table peple\nError: Not a table"])
        #expect(view.problems.place(from: nil, forward: false)?.range == (text as NSString).range(of: "peple"))
        #expect(view.problems.place(from: (text as NSString).range(of: "ag"), forward: false)?.label == "Error: No column nme")
        #expect(view.problems.place(from: (text as NSString).range(of: "nme"), forward: false) == nil)

        view.setProblems([], from: "run")
        view.setProblems([], from: "check")
        #expect(view.accessibilityCustomRotors().isEmpty)
    }
}
