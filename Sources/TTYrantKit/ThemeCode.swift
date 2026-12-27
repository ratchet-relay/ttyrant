/// How a kind of code is drawn, apart from its color.
public struct CodeStyle: OptionSet, Hashable, Sendable {
    public let rawValue: Int

    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let italic = CodeStyle(rawValue: 1)
    public static let bold = CodeStyle(rawValue: 2)
    public static let underline = CodeStyle(rawValue: 4)
    public static let strikethrough = CodeStyle(rawValue: 8)

    /// Each with its word, as in a theme's file and in a VS Code theme's `fontStyle`.
    public static let all: [(word: String, style: CodeStyle)] = [
        ("italic", .italic), ("bold", .bold), ("underline", .underline), ("strikethrough", .strikethrough),
    ]

    /// The styles named by words with spaces between; none for no words. Nil
    /// when a word is none of them.
    public init?(words: String) {
        var style: CodeStyle = []
        for word in words.split(separator: " ") {
            guard let known = Self.all.first(where: { $0.word == word }) else { return nil }
            style.insert(known.style)
        }
        self = style
    }

    public var words: String { Self.all.filter { contains($0.style) }.map(\.word).joined(separator: " ") }
}

extension CodeToken.Kind {
    /// Which of a theme's sixteen colors it follows when the theme gives it none.
    public var followed: Int {
        switch self {
        case .string: 2
        case .number, .variable: 3
        case .quotedName, .option: 6
        case .comment: 8
        case .parameter: 12
        case .keyword: 13
        case .typeName, .command: 14
        }
    }
}

extension Theme.Colors {
    /// The color of a kind of code: the theme's own, or else one of its sixteen.
    /// The bright magenta and blue of some light themes are too pale to read
    /// on their background, and are moved toward the text as far as it takes.
    public func codeColor(of kind: CodeToken.Kind) -> String {
        if let own = code[kind] { return own }
        guard palette.indices.contains(kind.followed) else { return foreground }
        let followed = palette[kind.followed]
        guard kind == .keyword || kind == .parameter, let color = RGB(hex: followed), let background = RGB(hex: background),
            let text = RGB(hex: foreground)
        else { return followed }
        return color.readable(on: background, toward: text).hex
    }
}

extension Theme {
    /// Whether the half has a color of the user's own for the kind of code.
    public func isSet(_ kind: CodeToken.Kind, in half: KeyPath<Theme, Colors>) -> Bool {
        self[keyPath: half].code[kind] != Theme.builtIn(id)?[keyPath: half].code[kind]
    }

    /// Takes the user's color for the kind of code back out of the half.
    public mutating func reset(_ kind: CodeToken.Kind, in half: WritableKeyPath<Theme, Colors>) {
        self[keyPath: half].code[kind] = Theme.builtIn(id)?[keyPath: half].code[kind]
    }
}
