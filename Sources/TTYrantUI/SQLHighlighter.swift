import AppKit
import DatabaseDriver
import TTYrantKit

extension EditorColors {
    func color(_ kind: SQLToken.Kind) -> NSColor { color(CodeToken.Kind(kind)) }
}

extension CodeToken.Kind {
    init(_ kind: SQLToken.Kind) {
        self =
            switch kind {
            case .keyword: .keyword
            case .string: .string
            case .number: .number
            case .comment: .comment
            case .quotedIdentifier: .quotedName
            case .parameter: .parameter
            case .typeName: .typeName
            }
    }
}

/// SQL is read as a whole: what language a function's body is in can come
/// after it.
struct SQLSyntax: TextSyntax {
    /// Without one the SQL stays plain.
    var dialect: SQLDialect?
    /// Whether each `{$name}` is a token, in a macro's query.
    var marksMacroValues = false

    func read(_ text: String) -> [CodeToken] {
        var tokens: [CodeToken] = []
        if let dialect {
            tokens = SQLTokenizer.tokens(in: text, dialect: dialect, opensBodies: true).map {
                CodeToken(kind: .init($0.kind), range: $0.range)
            }
        }
        if marksMacroValues {
            tokens += MacroPlaceholder.all(in: text).map { CodeToken(kind: .parameter, range: $0.range) }
        }
        return tokens
    }
}
