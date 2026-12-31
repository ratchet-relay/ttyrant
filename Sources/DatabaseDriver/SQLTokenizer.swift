import Foundation

/// One stretch of SQL worth coloring. Plain names, operators and
/// punctuation are not tokens: they keep the text color.
package struct SQLToken: Equatable {
    package enum Kind: Equatable {
        case keyword
        case string
        case number
        case comment
        /// A name in identifier quotes, such as `"Order"`.
        case quotedIdentifier
        /// A positional parameter, such as `$1`, or a variable, such as `@id`.
        case parameter
        /// A type's name where a type goes, such as `text` in `name text`.
        case typeName
    }

    package let kind: Kind
    /// In UTF-16 units, as the editor counts.
    package let range: NSRange

    package init(kind: Kind, range: NSRange) {
        self.kind = kind
        self.range = range
    }
}

/// Splits SQL into tokens by the rules a dialect gives. It names no
/// database: what differs between them is in the `SQLDialect`. Text that
/// is not finished, such as a string still being typed, runs to the end.
package enum SQLTokenizer {
    /// A dollar-quoted string is one token, as the database reads it. With
    /// `opensBodies`, for coloring, one that holds the code of a function, a
    /// procedure or a `DO` block is split into that code's own tokens, with
    /// a string token for each of its delimiters.
    package static func tokens(in text: String, dialect: SQLDialect, opensBodies: Bool = false) -> [SQLToken] {
        tokens(in: Array(text.utf16), dialect: dialect, opensBodies: opensBodies)
    }

    package static func tokens(in units: [UInt16], dialect: SQLDialect, opensBodies: Bool = false) -> [SQLToken] {
        var scanner = Scanner(units: units, within: 0..<units.count, words: Words(dialect), opensBodies: opensBodies)
        scanner.run()
        return scanner.tokens
    }

    /// Whether a read of `units` ends in the code of a function, a procedure
    /// or a `DO` block: in a dollar-quoted string that is opened as code and
    /// has no closing delimiter yet. With nothing after it to name a
    /// language, such a string is read as the dialect's first.
    package static func endsInBody(_ units: [UInt16], dialect: SQLDialect) -> Bool {
        var scanner = Scanner(units: units, within: 0..<units.count, words: Words(dialect), opensBodies: true)
        scanner.run()
        return scanner.unclosed == .body
    }

    /// What the scanner asks of a word.
    private struct Word: OptionSet {
        let rawValue: UInt16

        static let keyword = Word(rawValue: 1)
        static let typeName = Word(rawValue: 1 << 1)
        /// `returns`, `setof` or `type`.
        static let comesBeforeType = Word(rawValue: 1 << 2)
        /// What can follow the type in a definition, such as `not` or `default`.
        static let continuesDefinition = Word(rawValue: 1 << 3)
        /// `with` or `without`.
        static let with = Word(rawValue: 1 << 4)
        static let `as` = Word(rawValue: 1 << 5)
        static let `do` = Word(rawValue: 1 << 6)
        static let language = Word(rawValue: 1 << 7)
        /// `create` or `replace`.
        static let create = Word(rawValue: 1 << 8)
        /// `function` or `procedure`.
        static let routine = Word(rawValue: 1 << 9)
        /// A function of T-SQL that takes a type first: `convert(int, a)`.
        static let convert = Word(rawValue: 1 << 10)
        /// A keyword of T-SQL that is a plain name where a name goes, such as `sequence`.
        static let name = Word(rawValue: 1 << 11)

        /// Of a word in lower case.
        init(_ word: String, _ dialect: SQLDialect) {
            var kinds: Word =
                switch word {
                case "returns", "setof", "type": .comesBeforeType
                case "not", "null", "default", "primary", "references", "unique", "check", "constraint", "generated", "collate",
                    "array":
                    .continuesDefinition
                case "with", "without": [.continuesDefinition, .with]
                case "as": .as
                case "do": .do
                case "language": .language
                case "create", "replace": .create
                case "function", "procedure": .routine
                default: []
                }
            if !dialect.nameMarks.isEmpty {
                if ["identity", "rowguidcol", "sparse", "persisted", "masked", "output", "out", "readonly"].contains(word) {
                    kinds.insert(.continuesDefinition)
                }
                if ["convert", "try_convert"].contains(word) { kinds.insert(.convert) }
                if dialect.unreservedKeywords.contains(word) { kinds.insert(.name) }
            }
            if dialect.keywords.contains(word) || dialect.unreservedKeywords.contains(word) { kinds.insert(.keyword) }
            if dialect.typeNames.contains(word) { kinds.insert(.typeName) }
            self = kinds
        }

        init(rawValue: UInt16) { self.rawValue = rawValue }
    }

    /// The words met in a text, so that a string is made and looked up only
    /// for the first of each. A hash table of where they are in the text.
    private final class Words {
        let dialect: SQLDialect
        private var entries: [(hash: UInt32, range: Range<Int>, word: Word)] = []
        /// An index in `entries`, or -1.
        private var slots = [Int32](repeating: -1, count: 256)
        /// Those of the code in each body language, which has more keywords.
        private var bodies: [Int: Words] = [:]

        init(_ dialect: SQLDialect) { self.dialect = dialect }

        func body(_ language: Int) -> Words {
            if let words = bodies[language] { return words }
            var inner = dialect
            inner.unreservedKeywords.formUnion(dialect.bodyLanguages[language].keywords)
            let words = Words(inner)
            bodies[language] = words
            return words
        }

        /// The word at `range`, whose hash does not depend on the case of its ASCII letters.
        func word(at range: Range<Int>, hash: UInt32, in units: [UInt16]) -> Word {
            var slot = Int(hash) & (slots.count - 1)
            while slots[slot] >= 0 {
                let entry = entries[Int(slots[slot])]
                if entry.hash == hash, Self.isSame(entry.range, range, in: units) { return entry.word }
                slot = (slot + 1) & (slots.count - 1)
            }
            let word = Word(String(decoding: units[range], as: UTF16.self).lowercased(), dialect)
            slots[slot] = Int32(entries.count)
            entries.append((hash, range, word))
            if entries.count * 2 > slots.count { grow() }
            return word
        }

        private func grow() {
            slots = [Int32](repeating: -1, count: slots.count * 4)
            for (index, entry) in entries.enumerated() {
                var slot = Int(entry.hash) & (slots.count - 1)
                while slots[slot] >= 0 { slot = (slot + 1) & (slots.count - 1) }
                slots[slot] = Int32(index)
            }
        }

        private static func isSame(_ one: Range<Int>, _ other: Range<Int>, in units: [UInt16]) -> Bool {
            guard one.count == other.count else { return false }
            for offset in 0..<one.count
            where lowercased(units[one.lowerBound + offset]) != lowercased(units[other.lowerBound + offset]) {
                return false
            }
            return true
        }

        /// ASCII only.
        static func lowercased(_ unit: UInt16) -> UInt16 { unit >= 65 && unit <= 90 ? unit + 32 : unit }
    }

    private struct Scanner {
        let units: [UInt16]
        /// What it reads of `units`: all, or the code in a dollar-quoted string.
        let first: Int
        let end: Int
        let words: Words
        let opensBodies: Bool
        var index: Int
        var tokens: [SQLToken] = []
        /// Whether to go no further than the end of the statement.
        var stopsAtSemicolon = false
        /// The dollar-quoted string the text ends in, if it ends in one.
        private(set) var unclosed: Unclosed?

        /// A dollar-quoted string with no closing delimiter: a plain one, or
        /// one opened as code. Inside code, what the code ends in counts.
        enum Unclosed { case string, body }
        /// What was passed, comments left out: enough to tell where a type goes.
        private var marks: [Mark] = []
        private var dialect: SQLDialect { words.dialect }

        private enum Mark {
            /// A bare word.
            case word(Word, NSRange)
            /// A name in identifier quotes.
            case quotedName(NSRange)
            /// Such as `@id`.
            case variable
            case string(NSRange)
            case punctuation(Punctuation)
            /// A number, a parameter, an operator.
            case other
        }

        /// `::`, `:=`, `,`, `(`, `)`, `[` or `;`.
        private enum Punctuation { case cast, assignment, comma, open, close, bracket, semicolon }

        private let lineComments: [[UInt16]]
        private let quotes: [(open: UInt16, close: UInt16)]
        private let escapePrefixes: [UInt16]
        private let stringQuotes: [UInt16]
        private let stringsUseBackslashEscapes: Bool
        private let hasDollarQuotedStrings: Bool
        private let blockCommentsNest: Bool
        private let nameMarks: [UInt16]
        private let stringPrefixes: [UInt16]
        /// For each ASCII unit, whether it can only start a word: a letter
        /// or `_` that starts no comment and has no part in quoting.
        private let startsOnlyWord: [Bool]

        init(units: [UInt16], within range: Range<Int>, words: Words, opensBodies: Bool = false) {
            self.units = units
            (first, end, index) = (range.lowerBound, range.upperBound, range.lowerBound)
            self.words = words
            self.opensBodies = opensBodies
            let dialect = words.dialect
            lineComments = dialect.lineCommentStarts.map { Array($0.utf16) }.filter { !$0.isEmpty }
            quotes = dialect.identifierQuotes.compactMap { pair in
                guard let open = String(pair.open).utf16.first, let close = String(pair.close).utf16.first else {
                    return nil
                }
                return (open, close)
            }
            escapePrefixes = dialect.escapeStringPrefixes.compactMap { String($0).utf16.first }
            stringQuotes = dialect.stringQuotes.compactMap { String($0).utf16.first }
            stringsUseBackslashEscapes = dialect.stringsUseBackslashEscapes
            hasDollarQuotedStrings = dialect.hasDollarQuotedStrings
            blockCommentsNest = dialect.blockCommentsNest
            nameMarks = dialect.nameMarks.compactMap { String($0).utf16.first }
            stringPrefixes = dialect.stringPrefixes.compactMap { String($0).utf16.first }
            let others = lineComments.map { $0[0] } + quotes.map(\.open) + escapePrefixes + stringPrefixes + stringQuotes
            startsOnlyWord = (0..<128).map { Self.isWordStart($0) && !others.contains($0) }
        }

        mutating func run() {
            while index < end {
                let start = index
                let unit = units[index]
                if unit < 128, startsOnlyWord[Int(unit)] {
                    word()
                } else if let comment = lineComments.first(where: { matches($0[...], at: index) }) {
                    index += comment.count
                    while index < end, units[index] != newline { index += 1 }
                    add(.comment, from: start)
                } else if unit == slash, at(index + 1) == star {
                    blockComment()
                    add(.comment, from: start)
                } else if stringQuotes.contains(unit) {
                    index += 1
                    string(until: unit, backslashes: stringsUseBackslashEscapes)
                    add(.string, from: start)
                } else if escapePrefixes.contains(unit), at(index + 1) == apostrophe, !isWordUnit(at(index - 1)) {
                    index += 2
                    string(until: apostrophe, backslashes: true)
                    add(.string, from: start)
                } else if stringPrefixes.contains(unit), at(index + 1) == apostrophe, !isWordUnit(at(index - 1)) {
                    index += 2
                    string(until: apostrophe, backslashes: false)
                    add(.string, from: start)
                } else if let quote = quotes.first(where: { $0.open == unit }) {
                    index += 1
                    quoted(until: quote.close)
                    add(.quotedIdentifier, from: start)
                } else if nameMarks.contains(unit) {
                    markedName(from: start)
                } else if unit == dollar, !nameMarks.isEmpty, isDigit(at(index + 1)) {
                    // Money.
                    index += 1
                    number()
                    add(.number, from: start)
                } else if unit == dollar, hasDollarQuotedStrings || isDigit(at(index + 1)) {
                    dollarToken(from: start)
                } else if isDigit(unit) || (unit == dot && isDigit(at(index + 1))), !isWordUnit(at(index - 1)) {
                    number()
                    add(.number, from: start)
                } else if Self.isWordStart(unit) {
                    word()
                } else if unit == colon, at(index + 1) == colon {
                    index += 2
                    marks.append(.punctuation(.cast))
                } else if unit == colon, at(index + 1) == equals {
                    index += 2
                    marks.append(.punctuation(.assignment))
                } else {
                    index += 1
                    switch unit {
                    // Only ASCII gets here, and these are its spaces and newlines.
                    case 9...13, 32: break
                    case comma: marks.append(.punctuation(.comma))
                    case openParenthesis: marks.append(.punctuation(.open))
                    case closeParenthesis: marks.append(.punctuation(.close))
                    case openBracket: marks.append(.punctuation(.bracket))
                    case semicolon:
                        marks.append(.punctuation(.semicolon))
                        if stopsAtSemicolon { return }
                    default: marks.append(.other)
                    }
                }
            }
            if !dialect.typeNames.isEmpty { addTypeNames() }
        }

        /// Type names where a type goes: after `::`, `returns`, `setof` or
        /// `type`; after `as` in a cast; after a column's or argument's name,
        /// followed by what ends or continues a definition; and the rest of
        /// a type written in several words, as `timestamp with time zone`.
        private mutating func addTypeNames() {
            func word(_ index: Int) -> Word? {
                guard marks.indices.contains(index), case .word(let word, _) = marks[index] else { return nil }
                return word
            }
            func punctuation(_ index: Int) -> Punctuation? {
                guard marks.indices.contains(index), case .punctuation(let mark) = marks[index] else { return nil }
                return mark
            }
            func isVariable(_ index: Int) -> Bool {
                if marks.indices.contains(index), case .variable = marks[index] { true } else { false }
            }
            /// A name of the kind a column or argument has: a word that is no keyword, or a quoted one.
            func isName(_ index: Int) -> Bool {
                if marks.indices.contains(index), case .quotedName = marks[index] { return true }
                if isVariable(index) { return true }
                return word(index).map { !$0.contains(.keyword) || $0.contains(.name) } ?? false
            }
            func endsOrContinues(_ index: Int) -> Bool {
                guard marks.indices.contains(index) else { return true }
                if let mark = punctuation(index) { return mark != .cast }
                guard let next = word(index) else { return false }
                return next.contains(.continuesDefinition) || (next.contains(.typeName) && !next.contains(.keyword))
            }
            func endsCast(_ index: Int) -> Bool {
                word(index) == nil && [.close, .semicolon, nil].contains(punctuation(index))
            }
            /// The last one that was a type.
            var last = -3
            var found: [SQLToken] = []
            for (index, mark) in marks.enumerated() {
                guard case .word(let name, let range) = mark, name.contains(.typeName), !name.contains(.keyword) else {
                    continue
                }
                let previous = word(index - 1) ?? []
                let isType =
                    punctuation(index - 1) == .cast
                    || previous.contains(.comesBeforeType)
                    || (previous.contains(.as) && endsCast(index + 1))
                    || last == index - 1
                    // `declare @a int = 1`, and `declare @a as int = 1`.
                    || isVariable(index - 1) || (previous.contains(.as) && isVariable(index - 2))
                    || (punctuation(index - 1) == .open && word(index - 2)?.contains(.convert) == true)
                    || (previous.contains(.with) && last == index - 2)
                    || (isName(index - 1) && endsOrContinues(index + 1))
                if isType {
                    last = index
                    found.append(SQLToken(kind: .typeName, range: range))
                }
            }
            guard !found.isEmpty else { return }
            // Both are in the order of the text.
            var merged: [SQLToken] = []
            merged.reserveCapacity(tokens.count + found.count)
            var next = 0
            for token in tokens {
                while next < found.count, found[next].range.location < token.range.location {
                    merged.append(found[next])
                    next += 1
                }
                merged.append(token)
            }
            tokens = merged + found[next...]
        }

        // MARK: Pieces

        private mutating func word() {
            let start = index
            // FNV-1a.
            var hash: UInt32 = 2_166_136_261
            while index < end, isWordUnit(units[index]) {
                hash = (hash ^ UInt32(Words.lowercased(units[index]))) &* 16_777_619
                index += 1
            }
            let word = words.word(at: start..<index, hash: hash, in: units)
            marks.append(.word(word, NSRange(location: start, length: index - start)))
            if word.contains(.keyword) { add(.keyword, from: start) }
        }

        /// `@id`, a variable, or `#orders`, a temporary table: a plain name, whatever word it has in it.
        private mutating func markedName(from start: Int) {
            index += 1
            while index < end, isWordUnit(units[index]) { index += 1 }
            if units[start] == atSign {
                tokens.append(SQLToken(kind: .parameter, range: NSRange(location: start, length: index - start)))
                marks.append(.variable)
            } else {
                marks.append(.word([], NSRange(location: start, length: index - start)))
            }
        }

        /// `/* ... */`, nested when the dialect says so.
        private mutating func blockComment() {
            index += 2
            var depth = 1
            while index < end {
                if units[index] == star, at(index + 1) == slash {
                    index += 2
                    depth -= 1
                    if depth == 0 { return }
                } else if blockCommentsNest, units[index] == slash, at(index + 1) == star {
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
            while index < end {
                let unit = units[index]
                if backslashes, unit == backslash {
                    index = min(index + 2, end)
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
            while index < end {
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
            var tagEnd = index
            while tagEnd < end, isWordUnit(units[tagEnd]), units[tagEnd] != dollar { tagEnd += 1 }
            guard at(tagEnd) == dollar else { return }
            let delimiter = units[start...tagEnd]
            let body = tagEnd + 1
            index = body
            while index < end, units[index] != dollar || !matches(delimiter, at: index) { index += 1 }
            let bodyEnd = index
            index = min(index + delimiter.count, end)
            guard opensBodies, let language = bodyLanguage(closedAt: index) else {
                if index == bodyEnd { unclosed = .string }
                add(.string, from: start)
                return
            }
            tokens.append(SQLToken(kind: .string, range: NSRange(location: start, length: body - start)))
            var scanner = Scanner(units: units, within: body..<bodyEnd, words: words.body(language), opensBodies: true)
            scanner.run()
            tokens += scanner.tokens
            // Still being typed, it has no closing delimiter.
            if index > bodyEnd {
                tokens.append(SQLToken(kind: .string, range: NSRange(location: bodyEnd, length: index - bodyEnd)))
            } else {
                unclosed = scanner.unclosed ?? .body
            }
            marks.append(.string(NSRange(location: start, length: index - start)))
        }

        /// The language of the code in the dollar-quoted string just passed,
        /// which ended at `position`, as an index in the dialect's: what follows `as` where a function or a
        /// procedure is created, or follows `do`. Nil when it is no code, or
        /// is in a language not colored here.
        private func bodyLanguage(closedAt position: Int) -> Int? {
            guard !dialect.bodyLanguages.isEmpty else { return nil }
            let statement = marks[(marks.lastIndex(where: Self.isSemicolon).map { $0 + 1 } ?? 0)...]
            func word(fromEnd offset: Int) -> Word {
                guard statement.count >= offset, case .word(let word, _) = statement[statement.endIndex - offset] else {
                    return []
                }
                return word
            }
            let isBlock =
                word(fromEnd: 1).contains(.do) || (word(fromEnd: 2).contains(.language) && word(fromEnd: 3).contains(.do))
            guard isBlock || (word(fromEnd: 1).contains(.as) && Self.createsRoutine(statement)) else { return nil }
            var named = language(in: statement)
            if named == nil {
                // It may be named after the code instead.
                var rest = Scanner(units: units, within: position..<end, words: words)
                rest.stopsAtSemicolon = true
                rest.run()
                named = rest.language(in: rest.marks[...])
            }
            guard let named else { return 0 }
            return dialect.bodyLanguages.firstIndex { $0.name == named }
        }

        /// The name after `language`, which may be in quotes of either kind.
        private func language(in marks: ArraySlice<Mark>) -> String? {
            for index in marks.indices.dropLast() {
                guard case .word(let word, _) = marks[index], word.contains(.language) else { continue }
                // An argument may be called that.
                if index > marks.startIndex, case .punctuation(let mark) = marks[index - 1], mark == .open || mark == .comma { continue }
                switch marks[index + 1] {
                case .word(_, let range):
                    return String(decoding: units[range.location..<NSMaxRange(range)], as: UTF16.self).lowercased()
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
        private static func createsRoutine(_ marks: ArraySlice<Mark>) -> Bool {
            marks.indices.dropFirst().contains { index in
                guard case .word(let kind, _) = marks[index], kind.contains(.routine),
                    case .word(let before, _) = marks[index - 1]
                else { return false }
                return before.contains(.create)
            }
        }

        private static func isSemicolon(_ mark: Mark) -> Bool {
            if case .punctuation(.semicolon) = mark { true } else { false }
        }

        /// Digits with a point and an exponent, or a hex, octal or binary
        /// literal; underscores may group digits.
        private mutating func number() {
            if units[index] == zero, let base = at(index + 1), base == x || base == X || base == o || base == O || base == b || base == B {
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
            position >= first && position < end ? units[position] : nil
        }

        private func matches(_ pattern: ArraySlice<UInt16>, at position: Int) -> Bool {
            guard position + pattern.count <= end else { return false }
            for offset in 0..<pattern.count where units[position + offset] != pattern[pattern.startIndex + offset] { return false }
            return true
        }

        private func isDigit(_ unit: UInt16?) -> Bool {
            guard let unit else { return false }
            return unit >= 48 && unit <= 57
        }

        /// Letters, `_`, and anything past ASCII, which names may hold.
        private static func isWordStart(_ unit: UInt16) -> Bool {
            (unit >= 65 && unit <= 90) || (unit >= 97 && unit <= 122) || unit == 95 || unit > 127
        }

        private func isWordUnit(_ unit: UInt16?) -> Bool {
            guard let unit else { return false }
            return Self.isWordStart(unit) || isDigit(unit) || unit == dollar || nameMarks.contains(unit)
        }

        private let newline: UInt16 = 10
        private let slash: UInt16 = 47
        private let star: UInt16 = 42
        private let apostrophe: UInt16 = 39
        private let backslash: UInt16 = 92
        private let dollar: UInt16 = 36
        private let atSign: UInt16 = 64
        private let dot: UInt16 = 46
        private let comma: UInt16 = 44
        private let openParenthesis: UInt16 = 40
        private let closeParenthesis: UInt16 = 41
        private let openBracket: UInt16 = 91
        private let semicolon: UInt16 = 59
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

extension SQLDialect {
    /// A number as SQL Server reads one, for a regular expression: a word can follow it at once, as in `select 1delete from t`,
    /// which is two statements. It takes the `e` of an exponent also when no digit follows, so `1else` is `1e` and `lse`, but
    /// not after a sign of money. Look for it before a word.
    package static let transactNumber =
        #"[$\p{Sc}]\s*[+-]?(?:[0-9]+\.?[0-9]*|\.[0-9]+)|0[xX][0-9a-fA-F]*|(?:[0-9]+\.?[0-9]*|\.[0-9]+)(?:[eE][+-]?[0-9]*)?"#
}
