import AppKit
import SwiftUI
import DatabaseDriver
import TTYrantKit

/// What an editor of SQL reads and completes with. The names and the
/// settings are asked for each time they are needed.
@MainActor
struct SQLContext {
    /// Whose SQL it is; without one it stays plain, and nothing is completed.
    var dialect: SQLDialect?
    /// Whether each `{$name}` is colored, in a macro's query.
    var marksMacroValues = false
    var assistance: () -> EditorAssistance = { .init() }
    /// The names to complete from. Without any, a call gets no hint.
    var names: () -> SQLCompletion.Names? = { nil }
}

/// How the query editor helps with what is typed, from the settings.
struct EditorAssistance: Equatable {
    var completes = true
    /// Schemas, tables, columns and the user's functions among them.
    var completesObjects = true
    var hintsParameters = true

    /// Whether anything needs the names in the database.
    var usesNames: Bool { completesObjects || hintsParameters }
}

extension EditorAssistance {
    init(_ appearance: Appearance) {
        completes = appearance.databaseCompletes
        completesObjects = completes && appearance.databaseCompletesObjects
        hintsParameters = completes && appearance.databaseHintsParameters
    }
}

extension LanguageKey where Context == SQLContext {
    static var sql: LanguageKey { .init("sql") }
}

/// SQL in an editor, for whoever has the editor: it gives the editor its
/// SQL, and holds what that reads. Where SQL is not registered, the text is plain.
@MainActor
final class SQLEditing {
    let editor: CodeTextView
    private let languages: EditorLanguages
    /// Whose SQL it is; nil leaves the text plain.
    var dialect: SQLDialect? { didSet { readAgain() } }
    /// Whether each `{$name}` is colored, in a macro's query.
    var marksMacroValues = false { didSet { readAgain() } }
    var assistance = EditorAssistance() {
        didSet {
            editor.closeCompletions()
            editor.updateHint()
        }
    }
    /// The names to complete from, asked for each time.
    var names: (() -> SQLCompletion.Names)?

    init(_ editor: CodeTextView = CodeTextView(), languages: EditorLanguages = .standard) {
        self.editor = editor
        self.languages = languages
        readAgain()
    }

    /// There are more names than when the last key was pressed. The list
    /// waits for the next one, not to move under the user's hand.
    func namesArrived() { editor.updateHint() }

    /// For another dialect, or other things to mark: the text is read differently.
    private func readAgain() {
        editor.language = languages.language(.sql, SQLContext(
            dialect: dialect, marksMacroValues: marksMacroValues, assistance: { [weak self] in self?.assistance ?? .init() },
            names: { [weak self] in self?.names?() }))
    }
}

@MainActor
extension CodeEditor.Language {
    /// SQL in a dialect. `editing` is for an owner that has to reach the
    /// editor; `names` are what it completes from, unless that owner has
    /// set them there.
    static func sql(
        _ editing: SQLEditing? = nil, dialect: SQLDialect?, assistance: EditorAssistance,
        names: (() -> SQLCompletion.Names)? = nil, languages: EditorLanguages = .standard
    ) -> Self {
        .init(
            view: editing?.editor, make: { editing ?? SQLEditing($0, languages: languages) },
            update: { made in
                guard let sql = made as? SQLEditing else { return }
                if let names { sql.names = names }
                if sql.assistance != assistance { sql.assistance = assistance }
                // Only when it is another: reading the text again closes the list of completions.
                if sql.dialect != dialect { sql.dialect = dialect }
            })
    }
}

extension EditorLanguage {
    /// SQL in a dialect: Return and Tab write the completion that is selected.
    static func sql(_ context: SQLContext) -> EditorLanguage {
        EditorLanguage(
            id: LanguageKey.sql.id, syntax: .byPart(SQLPartSyntax(dialect: context.dialect, marksMacroValues: context.marksMacroValues)),
            completer: SQLCompleter(context), hinter: SQLHinter(context),
            // Without a dialect nothing says what is a string, and a bracket would be closed in one.
            pairs: context.dialect == nil ? [] : CodePair.standard,
            blocks: context.dialect.map(sqlBlocks) ?? CodeBlocks(),
            returnAccepts: true)
    }

    /// SQL's words, in either case. `BEGIN` opens a block only in a
    /// routine's code: anywhere else it starts a transaction. So do MySQL's
    /// `DO` of a `WHILE` and its `REPEAT`, which are a statement and a
    /// function elsewhere. `END` closes, and with it `END IF`, `END LOOP`
    /// and the like: it goes under the line with the word that opened its
    /// block, and stays where it is with none (`SQLBlockReader`). So does
    /// `UNTIL`, for its `REPEAT`. A branch's word closes
    /// only under a line that ends in `THEN`, so that the `ELSE` of a `CASE`
    /// written in one line each stays too.
    ///
    /// In T-SQL every `BEGIN` opens a block, and so does the `TRY` or the `CATCH` after one.
    private static func sqlBlocks(_ dialect: SQLDialect) -> CodeBlocks {
        let branch = ["then"]
        let inRoutine: @MainActor (String, Int) -> Bool = { SQLScript.isRoutineCode(at: $1, in: $0, dialect: dialect) }
        let isTransact = dialect.statementsWithBegin != nil
        let isAfterBegin: @MainActor (String, Int) -> Bool = { text, at in
            (text as NSString).substring(to: at).range(of: #"\bbegin\s+$"#, options: [.regularExpression, .caseInsensitive]) != nil
        }
        let ofTry: [CodeBlocks.Word] = isTransact ? ["try", "catch"].map { .init(text: $0, opens: true, counts: isAfterBegin) } : []
        return CodeBlocks(
            words: [
                .init(text: "begin", opens: true, counts: isTransact ? nil : inRoutine),
                .init(text: "do", opens: true, counts: inRoutine), .init(text: "repeat", opens: true, counts: inRoutine),
                .init(text: "then", opens: true), .init(text: "loop", opens: true), .init(text: "case", opens: true),
                .init(text: "else", opens: true, closes: true, after: branch),
                .init(text: "end", closes: true, opener: { SQLBlockReader.opener(of: "end", at: $1, in: $0, $2, dialect: dialect) }),
                .init(text: "until", closes: true, opener: { SQLBlockReader.opener(of: "until", at: $1, in: $0, $2, dialect: dialect) }),
                .init(text: "elsif", closes: true, after: branch), .init(text: "elseif", closes: true, after: branch),
                .init(text: "when", closes: true, after: branch),
            ] + ofTry,
            ignoresCase: true)
    }
}

/// The longest text that is helped with as it is typed, in UTF-16 units:
/// each key has all of it read again. Asking for completions still works.
private let longestToHelp = 1_000_000

@MainActor
final class SQLHinter: CodeHinter {
    let context: SQLContext

    init(_ context: SQLContext) { self.context = context }

    func hint(at cursor: Int, in text: String) -> CodeHint? {
        guard text.utf16.count <= longestToHelp, context.assistance().hintsParameters, let dialect = context.dialect, let names = context.names() else { return nil }
        return SQLParameterHint.at(cursor, in: text, dialect: dialect, names: names).map(CodeHint.init)
    }
}

@MainActor
final class SQLCompleter: CodeCompleter {
    let context: SQLContext

    init(_ context: SQLContext) { self.context = context }

    func complete(_ request: CodeRequest, later: @escaping @MainActor (CodeAnswer) -> Void) -> CodeAnswer {
        guard request.isAsked || request.text.utf16.count <= longestToHelp else { return .notHere }
        // A letter opens the list, and anything changes one that is open.
        let opens = request.typed.map { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "." || context.dialect?.nameMarks.contains($0) == true }
        if !request.isAsked, !request.isListOpen {
            guard let opens else { return .unchanged }
            if !opens { return .notHere }
        }
        let assistance = context.assistance()
        var names = context.names() ?? .init()
        if !assistance.completesObjects {
            names.catalog = []
            names.triggerColumns = []
        }
        guard assistance.completes, let dialect = context.dialect,
            !(context.marksMacroValues && MacroPlaceholder.isBeingWritten(at: request.cursor, of: request.text)),
            let found = SQLCompletion.at(request.cursor, in: request.text, dialect: dialect, names: names, isAsked: request.isAsked)
        else { return opens == false ? .notHere : .nothing }
        return .found(CodeCompletions(found))
    }
}

// MARK: What SQL offers, as an editor shows it

extension CodeCompletions {
    init(_ completion: SQLCompletion) {
        self.init(range: completion.range, typed: completion.typed, items: completion.items.map(Item.init))
    }
}

extension CodeCompletions.Item {
    init(_ item: SQLCompletion.Item) {
        self.init(title: item.title, detail: item.detail, text: item.text, caretFromEnd: item.caretFromEnd)
        isGuess = item.isGuess
        switch item.kind {
        case .keyword: color = .keyword
        case .type: color = .typeName
        case .function: icon = CodeIcon(CatalogIcon.style(CatalogNode(name: "", kind: "function")))
        case .object(let node): icon = CodeIcon(CatalogIcon.style(node))
        }
    }
}

extension CodeIcon {
    /// As the Connections panel draws it.
    init(_ style: CatalogIcon.Style) { self.init(icon: style.icon, tint: .color(style.color)) }
}

extension CodeHint {
    init(_ hint: SQLParameterHint) {
        let current = hint.current
        self.init(
            open: hint.open,
            forms: hint.overloads.map { overload in
                Form(
                    name: overload.routine.name, parameters: (overload.routine.parameters ?? []).map(SQLParameterHint.text),
                    current: overload.current, fits: overload.fits)
            },
            current: Current(parameter: current.parameter, place: current.place))
    }
}
