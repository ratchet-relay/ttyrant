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

/// SQL as a whole text, for one that is only shown.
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

/// The same a part at a time, for an editor: a key has only what it changes read again.
struct SQLPartSyntax: PartSyntax {
    struct State: Equatable {
        /// Without a dialect there is none.
        fileprivate var sql: SQLTokenizer.PartReader.State?
    }

    private let reader: SQLTokenizer.PartReader?
    private let marksMacroValues: Bool

    init(dialect: SQLDialect?, marksMacroValues: Bool = false) {
        reader = dialect.map(SQLTokenizer.PartReader.init)
        self.marksMacroValues = marksMacroValues
    }

    func read(_ part: Range<Int>, of units: [UInt16], after state: State?) -> (tokens: [CodeToken], end: State, looked: Int) {
        var tokens: [CodeToken] = []
        var (end, looked) = (State(), part.upperBound)
        if let reader {
            let read = reader.read(part, of: units, after: state?.sql)
            tokens = read.tokens.map { CodeToken(kind: .init($0.kind), range: $0.range) }
            (end.sql, looked) = (read.end, read.looked)
        }
        // One has no line break in it. Most lines have no brace either.
        if marksMacroValues, units[part].contains(123) {
            let text = String(decoding: units[part], as: UTF16.self)
            tokens += MacroPlaceholder.all(in: text).map {
                CodeToken(kind: .parameter, range: NSRange(location: part.lowerBound + $0.range.location, length: $0.range.length))
            }
        }
        return (tokens, end, looked)
    }
}
