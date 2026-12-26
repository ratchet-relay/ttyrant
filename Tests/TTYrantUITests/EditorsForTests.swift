import AppKit
import TestGrammars
import TTYrantKit
@testable import TTYrantUI

extension CodeTextView {
    /// The colors alone, with the font the text has.
    var colors: EditorColors? {
        get { look?.colors }
        set {
            guard let newValue else { return }
            look = Look(font: font ?? .monospacedSystemFont(ofSize: 12, weight: .regular), text: newValue.text, colors: newValue)
        }
    }

    /// Lets it read what is left to read. A grammar reads for a few
    /// milliseconds at a key and the rest after the keys there are, so on a
    /// slow machine a text is not all colored when the key returns.
    func finishReading() {
        // Not by turning the run loop: inside a test that does not let what
        // the editor put off run.
        while !coloring.document.isUpToDate { coloring.update() }
    }

    /// The names its SQL completes from, as its language is given them.
    var names: SQLCompletion.Names? { (language?.completer as? SQLCompleter)?.context.names() }
    /// How its SQL helps with what is typed.
    var assistance: EditorAssistance? { (language?.completer as? SQLCompleter)?.context.assistance() }
}

/// A language made up for tests, as a plugin's might be: it colors numbers,
/// and completes from a list of words. Return writes what is selected, and
/// Tab asks, without writing the only one.
@MainActor
final class WordsCompleter: CodeCompleter {
    var words: [String]
    /// Whether an answer is waited for, until `answer` gives it.
    var isLate = false
    private(set) var asked = 0
    private var waiting: [(request: CodeRequest, later: @MainActor (CodeAnswer) -> Void)] = []

    init(_ words: [String] = ["orders", "order_totals", "customers"]) { self.words = words }

    func found(_ request: CodeRequest) -> CodeAnswer {
        let text = request.text as NSString
        var start = request.cursor
        while start > 0, let scalar = UnicodeScalar(text.character(at: start - 1)),
            CharacterSet.alphanumerics.contains(scalar) || scalar == "_"
        { start -= 1 }
        let range = NSRange(location: start, length: request.cursor - start)
        let typed = text.substring(with: range)
        guard !typed.isEmpty || request.isAsked else { return .notHere }
        let items = words.filter { $0.hasPrefix(typed) }.sorted().map { CodeCompletions.Item(title: $0, text: $0) }
        return items.isEmpty ? .nothing : .found(CodeCompletions(range: range, typed: typed, items: items, matchesCase: true))
    }

    func complete(_ request: CodeRequest, later: @escaping @MainActor (CodeAnswer) -> Void) -> CodeAnswer {
        asked += 1
        guard isLate else { return found(request) }
        waiting.append((request, later))
        return .pending
    }

    /// Gives every answer that is waited for, to who asked, from the words
    /// there are now. `again` gives each one more time.
    func answer(again: Bool = false) {
        let all = waiting
        if !again { waiting = [] }
        for (request, later) in all { later(found(request)) }
    }
}

struct NumbersSyntax: LineSyntax {
    func read(_ line: String, after state: Int?) -> (tokens: [CodeToken], end: Int) {
        var tokens: [CodeToken] = []
        for (index, unit) in line.utf16.enumerated() where (48...57).contains(unit) {
            tokens.append(CodeToken(kind: .number, range: NSRange(location: index, length: 1)))
        }
        return (tokens, 0)
    }
}

extension EditorLanguages {
    /// With C, read by its grammar, as a plugin's language would be: no
    /// grammar comes with the app.
    static let withC: EditorLanguages = {
        let languages = EditorLanguages()
        languages.register(grammar: TestGrammars.c, as: "c")
        return languages
    }()
}

extension LanguageKey where Context == WordsCompleter {
    static var words: LanguageKey { .init("words") }
}

extension EditorLanguage {
    static func words(_ completer: WordsCompleter) -> EditorLanguage {
        EditorLanguage(id: "words", syntax: .byLine(NumbersSyntax()), completer: completer, returnAccepts: true, tabAsks: true)
    }
}
