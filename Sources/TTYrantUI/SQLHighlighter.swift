import AppKit
import DatabaseDriver
import TTYrantKit

/// The colors tokens are drawn in, from the theme's sixteen colors, so SQL
/// follows the theme as the terminal does.
struct SQLColors: Equatable {
    var text: NSColor
    var keyword: NSColor
    var string: NSColor
    var number: NSColor
    var comment: NSColor
    var quotedIdentifier: NSColor
    var parameter: NSColor
    var typeName: NSColor

    init(_ appearance: Appearance) {
        let text = NSColor(hex: appearance.textHex) ?? .textColor
        let palette = appearance.ansiHexes
        func color(_ index: Int, _ fallback: NSColor) -> NSColor {
            palette.indices.contains(index) ? NSColor(hex: palette[index]) ?? fallback : fallback
        }
        self.text = text
        keyword = color(12, .systemBlue)
        string = color(2, .systemGreen)
        number = color(3, .systemYellow)
        comment = color(8, text.withAlphaComponent(0.5))
        quotedIdentifier = color(6, .systemTeal)
        parameter = color(13, .systemPurple)
        typeName = color(14, .systemCyan)
    }

    func color(_ kind: CodeToken.Kind) -> NSColor {
        switch kind {
        case .keyword: keyword
        case .string: string
        case .number, .variable: number
        case .comment: comment
        case .quotedName, .option: quotedIdentifier
        case .parameter: parameter
        case .typeName, .command: typeName
        }
    }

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
