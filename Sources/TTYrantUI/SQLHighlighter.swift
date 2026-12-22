import AppKit
import DatabaseDriver
import TTYrantKit

/// One stretch of SQL worth coloring. Plain names, operators and
/// punctuation are not tokens: they keep the text color.
struct SQLToken: Equatable {
    enum Kind: Equatable {
        case keyword
        case string
        case number
        case comment
        /// A name in identifier quotes, such as `"Order"`.
        case quotedIdentifier
        /// A positional parameter, such as `$1`.
        case parameter
        /// A type's name where a type goes, such as `text` in `name text`.
        case typeName
    }

    let kind: Kind
    /// In UTF-16 units, as the editor counts.
    let range: NSRange
}

/// Splits SQL into tokens by the rules a dialect gives. It names no
/// database: what differs between them is in the `SQLDialect`. Text that
/// is not finished, such as a string still being typed, runs to the end.
enum SQLTokenizer {
    /// A dollar-quoted string is one token, as the database reads it. With
    /// `opensBodies`, for coloring, one that holds the code of a function, a
    /// procedure or a `DO` block is split into that code's own tokens, with
    /// a string token for each of its delimiters.
    static func tokens(in text: String, dialect: SQLDialect, opensBodies: Bool = false) -> [SQLToken] {
        var scanner = Scanner(units: Array(text.utf16), dialect: dialect, opensBodies: opensBodies)
        return scanner.run()
    }

    private struct Scanner {
        let units: [UInt16]
        let dialect: SQLDialect
        let opensBodies: Bool
        var index = 0
        var tokens: [SQLToken] = []
        /// Whether to go no further than the end of the statement.
        var stopsAtSemicolon = false
        /// What was passed, comments left out: enough to tell where a type goes.
        private var marks: [Mark] = []

        private enum Mark {
            /// A bare word, lowercased.
            case word(String, NSRange)
            /// A name in identifier quotes.
            case quotedName(NSRange)
            case string(NSRange)
            /// `::`, `:=`, `,`, `(`, `)`, `[` or `;`.
            case punctuation(String)
            /// A number, a parameter, an operator.
            case other
        }

        private let lineComments: [[UInt16]]
        private let quotes: [(open: UInt16, close: UInt16)]
        private let escapePrefixes: Set<UInt16>
        private let stringQuotes: Set<UInt16>

        init(units: [UInt16], dialect: SQLDialect, opensBodies: Bool = false) {
            self.units = units
            self.dialect = dialect
            self.opensBodies = opensBodies
            lineComments = dialect.lineCommentStarts.map { Array($0.utf16) }.filter { !$0.isEmpty }
            quotes = dialect.identifierQuotes.compactMap { pair in
                guard let open = String(pair.open).utf16.first, let close = String(pair.close).utf16.first else {
                    return nil
                }
                return (open, close)
            }
            escapePrefixes = Set(dialect.escapeStringPrefixes.compactMap { String($0).utf16.first })
            stringQuotes = Set(dialect.stringQuotes.compactMap { String($0).utf16.first })
        }

        mutating func run() -> [SQLToken] {
            while index < units.count {
                let start = index
                let unit = units[index]
                if let comment = lineComments.first(where: { matches($0, at: index) }) {
                    index += comment.count
                    while index < units.count, units[index] != newline { index += 1 }
                    add(.comment, from: start)
                } else if unit == slash, at(index + 1) == star {
                    blockComment()
                    add(.comment, from: start)
                } else if stringQuotes.contains(unit) {
                    index += 1
                    string(until: unit, backslashes: dialect.stringsUseBackslashEscapes)
                    add(.string, from: start)
                } else if escapePrefixes.contains(unit), at(index + 1) == apostrophe, !isWordUnit(at(index - 1)) {
                    index += 2
                    string(until: apostrophe, backslashes: true)
                    add(.string, from: start)
                } else if let quote = quotes.first(where: { $0.open == unit }) {
                    index += 1
                    quoted(until: quote.close)
                    add(.quotedIdentifier, from: start)
                } else if unit == dollar, dialect.hasDollarQuotedStrings || isDigit(at(index + 1)) {
                    dollarToken(from: start)
                } else if isDigit(unit) || (unit == dot && isDigit(at(index + 1))), !isWordUnit(at(index - 1)) {
                    number()
                    add(.number, from: start)
                } else if isWordStart(unit) {
                    while index < units.count, isWordUnit(units[index]) { index += 1 }
                    let word = String(decoding: units[start..<index], as: UTF16.self).lowercased()
                    marks.append(.word(word, NSRange(location: start, length: index - start)))
                    if dialect.keywords.contains(word) || dialect.unreservedKeywords.contains(word) {
                        add(.keyword, from: start)
                    }
                } else if unit == colon, at(index + 1) == colon {
                    index += 2
                    marks.append(.punctuation("::"))
                } else if unit == colon, at(index + 1) == equals {
                    index += 2
                    marks.append(.punctuation(":="))
                } else {
                    index += 1
                    let character = String(decoding: [unit], as: UTF16.self)
                    if [",", "(", ")", "[", ";"].contains(character) {
                        marks.append(.punctuation(character))
                        if stopsAtSemicolon, character == ";" { break }
                    } else if !(UnicodeScalar(unit).map { CharacterSet.whitespacesAndNewlines.contains($0) } ?? false) {
                        marks.append(.other)
                    }
                }
            }
            if !dialect.typeNames.isEmpty {
                tokens += typeNames()
                tokens.sort { $0.range.location < $1.range.location }
            }
            return tokens
        }

        /// Type names where a type goes: after `::`, `returns`, `setof` or
        /// `type`; after `as` in a cast; after a column's or argument's name,
        /// followed by what ends or continues a definition; and the rest of
        /// a type written in several words, as `timestamp with time zone`.
        private func typeNames() -> [SQLToken] {
            let before: Set<String> = ["returns", "setof", "type"]
            let continues: Set<String> = [
                "not", "null", "default", "primary", "references", "unique", "check", "constraint",
                "generated", "collate", "array", "with", "without",
            ]
            func word(_ index: Int) -> String? {
                guard marks.indices.contains(index), case .word(let word, _) = marks[index] else { return nil }
                return word
            }
            func punctuation(_ index: Int) -> String? {
                guard marks.indices.contains(index), case .punctuation(let mark) = marks[index] else { return nil }
                return mark
            }
            func isKeyword(_ word: String) -> Bool {
                dialect.keywords.contains(word) || dialect.unreservedKeywords.contains(word)
            }
            /// A name of the kind a column or argument has: a word that is no keyword, or a quoted one.
            func isName(_ index: Int) -> Bool {
                if marks.indices.contains(index), case .quotedName = marks[index] { return true }
                return word(index).map { !isKeyword($0) } ?? false
            }
            func endsOrContinues(_ index: Int) -> Bool {
                guard marks.indices.contains(index) else { return true }
                if let mark = punctuation(index) { return mark != "::" }
                guard let next = word(index) else { return false }
                return continues.contains(next) || (dialect.typeNames.contains(next) && !isKeyword(next))
            }
            var colored: Set<Int> = []
            var found: [SQLToken] = []
            for (index, mark) in marks.enumerated() {
                guard case .word(let name, let range) = mark, dialect.typeNames.contains(name), !isKeyword(name) else {
                    continue
                }
                let previous = word(index - 1)
                let isType =
                    punctuation(index - 1) == "::"
                    || previous.map(before.contains) == true
                    || (previous == "as" && [")", ";", nil].contains(punctuation(index + 1)) && word(index + 1) == nil)
                    || colored.contains(index - 1)
                    || (["with", "without"].contains(previous) && colored.contains(index - 2))
                    || (isName(index - 1) && endsOrContinues(index + 1))
                if isType {
                    colored.insert(index)
                    found.append(SQLToken(kind: .typeName, range: range))
                }
            }
            return found
        }

        // MARK: Pieces

        /// `/* ... */`, nested when the dialect says so.
        private mutating func blockComment() {
            index += 2
            var depth = 1
            while index < units.count {
                if units[index] == star, at(index + 1) == slash {
                    index += 2
                    depth -= 1
                    if depth == 0 { return }
                } else if dialect.blockCommentsNest, units[index] == slash, at(index + 1) == star {
                    index += 2
                    depth += 1
                } else {
                    index += 1
                }
            }
        }

        /// After the opening quote: to the closing one. A doubled quote is
        /// one quote inside.
        private mutating func string(until quote: UInt16, backslashes: Bool) {
            while index < units.count {
                let unit = units[index]
                if backslashes, unit == backslash {
                    index = min(index + 2, units.count)
                } else if unit == quote {
                    index += 1
                    guard at(index) == quote else { return }
                    index += 1
                } else {
                    index += 1
                }
            }
        }

        private mutating func quoted(until close: UInt16) {
            while index < units.count {
                if units[index] == close {
                    index += 1
                    guard at(index) == close else { return }
                }
                index += 1
            }
        }

        /// `$1`, or a dollar-quoted string `$tag$ ... $tag$`.
        private mutating func dollarToken(from start: Int) {
            index += 1
            if isDigit(at(index)) {
                while isDigit(at(index)) { index += 1 }
                add(.parameter, from: start)
                return
            }
            // The tag: a name that does not start with a digit, or nothing.
            var end = index
            while end < units.count, isWordUnit(units[end]), units[end] != dollar { end += 1 }
            guard at(end) == dollar else { return }
            let delimiter = Array(units[start...end])
            let body = end + 1
            index = body
            while index < units.count, !matches(delimiter, at: index) { index += 1 }
            let bodyEnd = index
            index = min(index + delimiter.count, units.count)
            guard opensBodies, let language = bodyLanguage(closedAt: index) else {
                add(.string, from: start)
                return
            }
            tokens.append(SQLToken(kind: .string, range: NSRange(location: start, length: body - start)))
            var inner = dialect
            inner.unreservedKeywords.formUnion(language.keywords)
            var scanner = Scanner(units: Array(units[body..<bodyEnd]), dialect: inner, opensBodies: true)
            tokens += scanner.run().map {
                SQLToken(kind: $0.kind, range: NSRange(location: $0.range.location + body, length: $0.range.length))
            }
            // Still being typed, it has no closing delimiter.
            if index > bodyEnd {
                tokens.append(SQLToken(kind: .string, range: NSRange(location: bodyEnd, length: index - bodyEnd)))
            }
            marks.append(.string(NSRange(location: start, length: index - start)))
        }

        /// The language of the code in the dollar-quoted string just passed,
        /// which ended at `end`: what follows `as` where a function or a
        /// procedure is created, or follows `do`. Nil when it is no code, or
        /// is in a language not colored here.
        private func bodyLanguage(closedAt end: Int) -> SQLDialect.BodyLanguage? {
            guard let standard = dialect.bodyLanguages.first else { return nil }
            let statement = Array(marks[(marks.lastIndex(where: Self.isSemicolon).map { $0 + 1 } ?? 0)...])
            func word(fromEnd offset: Int) -> String? {
                guard statement.count >= offset, case .word(let word, _) = statement[statement.count - offset] else {
                    return nil
                }
                return word
            }
            let isBlock = word(fromEnd: 1) == "do" || (word(fromEnd: 2) == "language" && word(fromEnd: 3) == "do")
            guard isBlock || (word(fromEnd: 1) == "as" && Self.createsRoutine(statement)) else { return nil }
            var named = language(in: statement)
            if named == nil {
                // It may be named after the code instead.
                var rest = Scanner(units: Array(units[end...]), dialect: dialect)
                rest.stopsAtSemicolon = true
                _ = rest.run()
                named = rest.language(in: rest.marks)
            }
            guard let named else { return standard }
            return dialect.bodyLanguages.first { $0.name == named }
        }

        /// The name after `language`, which may be in quotes of either kind.
        private func language(in marks: [Mark]) -> String? {
            for index in marks.indices.dropLast() {
                guard case .word("language", _) = marks[index] else { continue }
                // An argument may be called that.
                if index > 0, case .punctuation(let mark) = marks[index - 1], mark == "(" || mark == "," { continue }
                switch marks[index + 1] {
                case .word(let name, _): return name
                case .quotedName(let range), .string(let range):
                    guard range.length >= 2 else { return nil }
                    return String(decoding: units[(range.location + 1)..<(NSMaxRange(range) - 1)], as: UTF16.self)
                        .lowercased()
                default: return nil
                }
            }
            return nil
        }

        /// `create function` or `create or replace procedure`, wherever it starts:
        /// inside a block, other words come before it.
        private static func createsRoutine(_ marks: [Mark]) -> Bool {
            marks.indices.dropFirst().contains { index in
                guard case .word(let kind, _) = marks[index], kind == "function" || kind == "procedure",
                    case .word(let before, _) = marks[index - 1]
                else { return false }
                return before == "create" || before == "replace"
            }
        }

        private static func isSemicolon(_ mark: Mark) -> Bool {
            if case .punctuation(";") = mark { true } else { false }
        }

        /// Digits with a point and an exponent, or a hex, octal or binary
        /// literal; underscores may group digits.
        private mutating func number() {
            if units[index] == zero, let base = at(index + 1), [x, X, o, O, b, B].contains(base) {
                index += 2
                while isWordUnit(at(index)) { index += 1 }
                return
            }
            while isDigit(at(index)) || at(index) == underscore || at(index) == dot { index += 1 }
            if let e = at(index), e == lowerE || e == upperE {
                var next = index + 1
                if at(next) == plus || at(next) == minus { next += 1 }
                if isDigit(at(next)) {
                    index = next
                    while isDigit(at(index)) { index += 1 }
                }
            }
        }

        // MARK: Helpers

        private mutating func add(_ kind: SQLToken.Kind, from start: Int) {
            tokens.append(SQLToken(kind: kind, range: NSRange(location: start, length: index - start)))
            switch kind {
            case .comment, .keyword, .typeName: break
            case .quotedIdentifier: marks.append(.quotedName(tokens[tokens.count - 1].range))
            case .string: marks.append(.string(tokens[tokens.count - 1].range))
            case .number, .parameter: marks.append(.other)
            }
        }

        private func at(_ position: Int) -> UInt16? {
            position >= 0 && position < units.count ? units[position] : nil
        }

        private func matches(_ pattern: [UInt16], at position: Int) -> Bool {
            guard position + pattern.count <= units.count else { return false }
            return units[position..<position + pattern.count].elementsEqual(pattern)
        }

        private func isDigit(_ unit: UInt16?) -> Bool {
            guard let unit else { return false }
            return unit >= 48 && unit <= 57
        }

        /// Letters, `_`, and anything past ASCII, which names may hold.
        private func isWordStart(_ unit: UInt16?) -> Bool {
            guard let unit else { return false }
            return (unit >= 65 && unit <= 90) || (unit >= 97 && unit <= 122) || unit == underscore || unit > 127
        }

        private func isWordUnit(_ unit: UInt16?) -> Bool {
            isWordStart(unit) || isDigit(unit) || unit == dollar
        }

        private let newline: UInt16 = 10
        private let slash: UInt16 = 47
        private let star: UInt16 = 42
        private let apostrophe: UInt16 = 39
        private let backslash: UInt16 = 92
        private let dollar: UInt16 = 36
        private let dot: UInt16 = 46
        private let colon: UInt16 = 58
        private let equals: UInt16 = 61
        private let underscore: UInt16 = 95
        private let plus: UInt16 = 43
        private let minus: UInt16 = 45
        private let zero: UInt16 = 48
        private let lowerE: UInt16 = 101
        private let upperE: UInt16 = 69
        private let x: UInt16 = 120
        private let X: UInt16 = 88
        private let o: UInt16 = 111
        private let O: UInt16 = 79
        private let b: UInt16 = 98
        private let B: UInt16 = 66
    }
}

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

    func color(_ kind: SQLToken.Kind) -> NSColor {
        switch kind {
        case .keyword: keyword
        case .string: string
        case .number: number
        case .comment: comment
        case .quotedIdentifier: quotedIdentifier
        case .parameter: parameter
        case .typeName: typeName
        }
    }
}
