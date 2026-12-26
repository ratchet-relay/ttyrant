import AppKit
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

extension EditorLanguage {
    /// SQL in a dialect: Return and Tab write the completion that is selected.
    static func sql(_ context: SQLContext) -> EditorLanguage {
        EditorLanguage(
            id: "sql", syntax: .byText(SQLSyntax(dialect: context.dialect, marksMacroValues: context.marksMacroValues)),
            completer: SQLCompleter(context), hinter: SQLHinter(context),
            closesWhatIsAround: { text in context.dialect.map { SQLCompletion.closesWhatIsAround(text, dialect: $0) } ?? false },
            returnAccepts: true)
    }
}

@MainActor
final class SQLHinter: CodeHinter {
    private let context: SQLContext

    init(_ context: SQLContext) { self.context = context }

    func hint(at cursor: Int, in text: String) -> CodeHint? {
        guard context.assistance().hintsParameters, let dialect = context.dialect, let names = context.names() else { return nil }
        return SQLParameterHint.at(cursor, in: text, dialect: dialect, names: names).map(CodeHint.init)
    }
}

@MainActor
final class SQLCompleter: CodeCompleter {
    private let context: SQLContext

    init(_ context: SQLContext) { self.context = context }

    func complete(_ request: CodeRequest, later: @escaping @MainActor (CodeAnswer) -> Void) -> CodeAnswer {
        // A letter opens the list, and anything changes one that is open.
        let opens = request.typed.map { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "." }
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
