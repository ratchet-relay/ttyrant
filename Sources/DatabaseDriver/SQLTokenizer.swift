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
        var scanner = Scanner(units: units, from: 0, words: Words(dialect), opensBodies: opensBodies)
        scanner.read(to: units.count)
        return scanner.tokens
    }

    /// Whether a read of `units` ends in the code of a function, a procedure
    /// or a `DO` block: in a dollar-quoted string that is opened as code and
    /// has no closing delimiter yet. With nothing after it to name a
    /// language, such a string is read as the dialect's first.
    package static func endsInBody(_ units: [UInt16], dialect: SQLDialect) -> Bool {
        var scanner = Scanner(units: units, from: 0, words: Words(dialect), opensBodies: true)
        scanner.read(to: units.count)
        return scanner.endsInBody
    }

    /// Reads a text a part at a time, and gives for all of them together
    /// what `tokens` with `opensBodies` gives for the whole. It keeps the
    /// words it has met, so that the next part is read faster.
    package final class PartReader {
        /// What the text before a part leaves open for it. Where it is the
        /// same as before an edit, so is all that follows.
        package struct State: Equatable {
            fileprivate var outer: [Level]
            fileprivate var level: Level
            fileprivate var mode: Mode
        }

        private let words: Words

        package init(_ dialect: SQLDialect) { words = Words(dialect) }

        /// The tokens of `part`, which ends after a `\n` or a `\r`, or with
        /// the text. Those of a string or a comment that goes on are cut
        /// there. What is after the part can decide what is in it, such as
        /// the language named after a function's body: `looked` is how far
        /// this read went for that, or the part's end.
        package func read(_ part: Range<Int>, of units: [UInt16], after state: State?) -> (tokens: [SQLToken], end: State, looked: Int) {
            var scanner = Scanner(units: units, from: part.lowerBound, words: words, opensBodies: true)
            if let state { (scanner.outer, scanner.level, scanner.mode) = (state.outer, state.level, state.mode) }
            scanner.read(to: part.upperBound)
            return (scanner.tokens, State(outer: scanner.outer, level: scanner.level, mode: scanner.mode), scanner.looked)
        }
    }

    /// What the scanner asks of a word.
    fileprivate struct Word: OptionSet {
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
    /// for the first of each. A hash table of them.
    private final class Words {
        let dialect: SQLDialect
        let rules: Rules
        /// Each word, in lower case as far as it is ASCII, one after the other.
        private var letters: [UInt16] = []
        /// `range` is in `letters`.
        private var entries: [(hash: UInt32, range: Range<Int>, word: Word)] = []
        /// An index in `entries`, or -1.
        private var slots = [Int32](repeating: -1, count: 256)
        /// Those of the code in each body language, which has more keywords.
        private var bodies: [Int: Words] = [:]

        init(_ dialect: SQLDialect) {
            self.dialect = dialect
            rules = Rules(dialect)
        }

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
                if entry.hash == hash, isSame(entry.range, range, in: units) { return entry.word }
                slot = (slot + 1) & (slots.count - 1)
            }
            let word = Word(String(decoding: units[range], as: UTF16.self).lowercased(), dialect)
            slots[slot] = Int32(entries.count)
            let start = letters.count
            for index in range { letters.append(Self.lowercased(units[index])) }
            entries.append((hash, start..<letters.count, word))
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

        private func isSame(_ known: Range<Int>, _ range: Range<Int>, in units: [UInt16]) -> Bool {
            guard known.count == range.count else { return false }
            for offset in 0..<known.count
            where letters[known.lowerBound + offset] != Self.lowercased(units[range.lowerBound + offset]) {
                return false
            }
            return true
        }

        /// ASCII only.
        static func lowercased(_ unit: UInt16) -> UInt16 { unit >= 65 && unit <= 90 ? unit + 32 : unit }
    }

    /// A dialect's rules in UTF-16 units. Those of a body are the same.
    private struct Rules {
        let lineComments: [[UInt16]]
        let quotes: [(open: UInt16, close: UInt16)]
        let escapePrefixes: [UInt16]
        let stringQuotes: [UInt16]
        let stringsUseBackslashEscapes: Bool
        let hasDollarQuotedStrings: Bool
        let blockCommentsNest: Bool
        let nameMarks: [UInt16]
        let stringPrefixes: [UInt16]
        /// For each ASCII unit, whether it can only start a word: a letter
        /// or `_` that starts no comment and has no part in quoting.
        let startsOnlyWord: [Bool]

        init(_ dialect: SQLDialect) {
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
            startsOnlyWord = (0..<128).map { isWordStart($0) && !others.contains($0) }
        }
    }

    /// Letters, `_`, and anything past ASCII, which names may hold.
    private static func isWordStart(_ unit: UInt16) -> Bool {
        (unit >= 65 && unit <= 90) || (unit >= 97 && unit <= 122) || unit == 95 || unit > 127
    }

    /// What a place is in the middle of.
    fileprivate enum Mode: Equatable {
        case code, lineComment
        case blockComment(depth: Int)
        case string(quote: UInt16, backslashes: Bool)
        case quotedName(close: UInt16)
        /// A dollar-quoted string that is not opened as code.
        case dollarString([UInt16])
    }

    /// Something passed that is no comment: enough to tell where a type goes.
    fileprivate struct Mark: Equatable {
        enum Kind: Equatable {
            case none
            /// A bare word, or a temporary table's name.
            case word
            /// A name in identifier quotes.
            case quotedName
            /// Such as `@id`.
            case variable
            case string
            /// A number, a parameter, an operator.
            case other
            /// `::`, `:=`, `,`, `(`, `)`, `[` and `;`.
            case cast, assignment, comma, open, close, bracket, semicolon
        }

        var kind: Kind
        var word: Word = []
        /// Whether it was a type's name where a type goes.
        var isType = false

        /// A name of the kind a column or argument has: a word that is no keyword, or a quoted one.
        var isName: Bool {
            switch kind {
            case .quotedName, .variable: true
            case .word: !word.contains(.keyword) || word.contains(.name)
            default: false
            }
        }

        /// Whether a type can be right before it in a definition.
        var endsOrContinuesDefinition: Bool {
            switch kind {
            case .none, .assignment, .comma, .open, .close, .bracket, .semicolon: true
            case .word: word.contains(.continuesDefinition) || (word.contains(.typeName) && !word.contains(.keyword))
            case .quotedName, .variable, .string, .other, .cast: false
            }
        }

        /// Whether a type can be right before it in a cast.
        var endsCast: Bool {
            switch kind {
            case .word, .cast, .assignment, .comma, .open, .bracket: false
            case .none, .quotedName, .variable, .string, .other, .close, .semicolon: true
            }
        }
    }

    /// The text itself, or the code in a dollar-quoted string, as far as it was read.
    fileprivate struct Level: Equatable {
        /// The code's language, as an index in the dialect's, and the
        /// delimiter that ends it. The text itself has neither.
        var language: Int?
        var delimiter: [UInt16] = []
        /// What was passed last, and before that.
        var last = Mark(kind: .none)
        var second = Mark(kind: .none)
        var third = Mark(kind: .none)
        /// Whether the statement has `create function` or the like in it.
        var createsRoutine = false
        /// Whether the statement says what language it is in, and which, if
        /// that is a name.
        var saysLanguage = false
        var languageName: String?
    }

    private struct Scanner {
        /// Where a read may stop before its end.
        enum Stop { case never, atType, atLanguage }

        /// A level as it is in the part being read.
        private struct Frame {
            /// Nothing before it counts.
            var first: Int
            var end: Int
            /// Whether the level's own delimiter is at its end.
            var isClosed: Bool
        }

        /// The name of a type that what comes next makes one.
        private struct Waiting {
            var range: NSRange
            /// Where its token goes.
            var place: Int
            var isCast: Bool
            var isDefinition: Bool
        }

        private let units: [UInt16]
        private let rules: Rules
        private let opensBodies: Bool
        /// Whether what a statement creates, and in what language, is asked.
        private let readsStatements: Bool
        private let stop: Stop
        /// Of the text itself, and of the level.
        private let textWords: Words
        private var words: Words
        private(set) var index: Int
        private(set) var tokens: [SQLToken] = []
        var mode = Mode.code
        var level = Level()
        /// Those around `level`, from the text itself on.
        var outer: [Level] = []
        /// How far the units were looked at.
        private(set) var looked = 0

        private var outerWords: [Words] = []
        private var outerFrames: [Frame] = []
        private var frame: Frame
        private var waiting: Waiting?
        private var isStopped = false

        init(units: [UInt16], from start: Int, words: Words, opensBodies: Bool, stop: Stop = .never) {
            self.units = units
            textWords = words
            self.words = words
            self.opensBodies = opensBodies
            self.stop = stop
            rules = words.rules
            readsStatements = !words.dialect.bodyLanguages.isEmpty && (opensBodies || stop == .atLanguage)
            index = start
            frame = Frame(first: start, end: start, isClosed: false)
        }

        /// Whether the text ends in code in a dollar-quoted string.
        var endsInBody: Bool {
            if case .dollarString = mode { return false }
            return !outer.isEmpty
        }

        /// Reads on up to `end`, which is the end of the text or right after
        /// a line break, and then whatever else decides about that.
        mutating func read(to end: Int) {
            readPart(to: end)
            looked = max(looked, end)
            guard waiting != nil else { return }
            if end < units.count { lookForNextMark() } else { settle(before: Mark(kind: .none)) }
        }

        /// What comes after the part tells whether its last word is a type.
        private mutating func lookForNextMark() {
            var ahead = Scanner(units: units, from: index, words: textWords, opensBodies: opensBodies, stop: .atType)
            (ahead.outer, ahead.level, ahead.mode, ahead.waiting) = (outer, level, mode, waiting)
            ahead.waiting?.place = 0
            while ahead.waiting != nil, ahead.index < units.count {
                let end = endOfLine(from: ahead.index)
                ahead.readPart(to: end)
                looked = max(looked, end)
            }
            ahead.settle(before: Mark(kind: .none))
            settle(as: ahead.level.last.isType)
        }

        private func endOfLine(from start: Int) -> Int {
            var end = start
            while end < units.count, units[end] != newline, units[end] != carriageReturn { end += 1 }
            if end + 1 < units.count, units[end] == carriageReturn, units[end + 1] == newline { end += 1 }
            return min(end + 1, units.count)
        }

        private mutating func readPart(to end: Int) {
            frame = Frame(first: index, end: end, isClosed: false)
            outerFrames = []
            outerWords = []
            words = textWords
            // Each level that was open ends where its delimiter is, and no
            // later than the one around it.
            let all = outer + [level]
            for inner in all.dropFirst() {
                outerFrames.append(frame)
                outerWords.append(words)
                if let language = inner.language { words = words.body(language) }
                frame = self.frame(of: inner.delimiter, from: index, within: frame)
            }
            resume(from: index, isWhole: false)
            while !isStopped {
                scan()
                guard !isStopped, !outer.isEmpty, frame.isClosed || outerFrames.contains(where: \.isClosed) else { return }
                close()
            }
        }

        private func frame(of delimiter: [UInt16], from start: Int, within around: Frame) -> Frame {
            let found = position(of: delimiter[...], from: start, to: around.end)
            return Frame(first: start, end: found ?? around.end, isClosed: found != nil)
        }

        /// Leaves the code of a dollar-quoted string, whose end was reached.
        private mutating func close() {
            settle(before: Mark(kind: .none))
            guard !isStopped, let around = outer.popLast(), let aroundFrame = outerFrames.popLast(), let aroundWords = outerWords.popLast()
            else { return }
            mode = .code
            if frame.isClosed {
                index = frame.end + level.delimiter.count
                tokens.append(SQLToken(kind: .string, range: NSRange(location: frame.end, length: level.delimiter.count)))
            }
            (level, frame, words) = (around, aroundFrame, aroundWords)
            pass(Mark(kind: .string))
        }

        /// Reads the code of the level up to its end in this part.
        private mutating func scan() {
            while index < frame.end, !isStopped {
                let start = index
                let unit = units[index]
                if unit < 128, rules.startsOnlyWord[Int(unit)] {
                    word()
                } else if let comment = rules.lineComments.first(where: { matches($0[...], at: index) }) {
                    index += comment.count
                    open(.lineComment, from: start)
                } else if unit == slash, at(index + 1) == star {
                    index += 2
                    open(.blockComment(depth: 1), from: start)
                } else if rules.stringQuotes.contains(unit) {
                    index += 1
                    open(.string(quote: unit, backslashes: rules.stringsUseBackslashEscapes), from: start)
                } else if rules.escapePrefixes.contains(unit), at(index + 1) == apostrophe, !isWordUnit(at(index - 1)) {
                    index += 2
                    open(.string(quote: apostrophe, backslashes: true), from: start)
                } else if rules.stringPrefixes.contains(unit), at(index + 1) == apostrophe, !isWordUnit(at(index - 1)) {
                    index += 2
                    open(.string(quote: apostrophe, backslashes: false), from: start)
                } else if let quote = rules.quotes.first(where: { $0.open == unit }) {
                    index += 1
                    open(.quotedName(close: quote.close), from: start)
                } else if rules.nameMarks.contains(unit) {
                    markedName(from: start)
                } else if unit == dollar, !rules.nameMarks.isEmpty, isDigit(at(index + 1)) {
                    // Money.
                    index += 1
                    number()
                    add(.number, from: start)
                    pass(Mark(kind: .other))
                } else if unit == dollar, rules.hasDollarQuotedStrings || isDigit(at(index + 1)) {
                    dollarToken(from: start)
                } else if isDigit(unit) || (unit == dot && isDigit(at(index + 1))), !isWordUnit(at(index - 1)) {
                    number()
                    add(.number, from: start)
                    pass(Mark(kind: .other))
                } else if isWordStart(unit) {
                    word()
                } else if unit == colon, at(index + 1) == colon {
                    index += 2
                    pass(Mark(kind: .cast))
                } else if unit == colon, at(index + 1) == equals {
                    index += 2
                    pass(Mark(kind: .assignment))
                } else {
                    index += 1
                    switch unit {
                    // Only ASCII gets here, and these are its spaces and newlines.
                    case 9...13, 32: break
                    case comma: pass(Mark(kind: .comma))
                    case openParenthesis: pass(Mark(kind: .open))
                    case closeParenthesis: pass(Mark(kind: .close))
                    case openBracket: pass(Mark(kind: .bracket))
                    case semicolon: pass(Mark(kind: .semicolon))
                    default: pass(Mark(kind: .other))
                    }
                }
            }
        }

        // MARK: Marks

        /// Something other than a comment was passed. `text` is where it is,
        /// if it can name a language.
        private mutating func pass(_ mark: Mark, text: Range<Int>? = nil) {
            settle(before: mark)
            if isStopped { return }
            var mark = mark
            if mark.word.contains(.typeName), !mark.word.contains(.keyword), let text { mark.isType = isType(at: text) }
            if readsStatements { readStatement(mark, text) }
            level.third = level.second
            level.second = level.last
            level.last = mark
        }

        /// A type name is one where a type goes: after `::`, `returns`,
        /// `setof` or `type`; after `as` in a cast; after a column's or
        /// argument's name, followed by what ends or continues a definition;
        /// and the rest of a type written in several words, as `timestamp
        /// with time zone`. For some of these it waits for what comes next.
        private mutating func isType(at text: Range<Int>) -> Bool {
            let (last, second) = (level.last, level.second)
            let range = NSRange(location: text.lowerBound, length: text.count)
            let isType =
                last.kind == .cast
                || last.word.contains(.comesBeforeType)
                || last.isType
                // `declare @a int = 1`, and `declare @a as int = 1`.
                || last.kind == .variable || (last.word.contains(.as) && second.kind == .variable)
                || (last.kind == .open && second.word.contains(.convert))
                || (last.word.contains(.with) && second.isType)
            if isType {
                tokens.append(SQLToken(kind: .typeName, range: range))
            } else if last.word.contains(.as) || last.isName {
                waiting = Waiting(range: range, place: tokens.count, isCast: last.word.contains(.as), isDefinition: last.isName)
            }
            return isType
        }

        private mutating func settle(before next: Mark) {
            guard let waiting else { return }
            settle(as: (waiting.isCast && next.endsCast) || (waiting.isDefinition && next.endsOrContinuesDefinition))
        }

        private mutating func settle(as isType: Bool) {
            guard let waiting else { return }
            self.waiting = nil
            level.last.isType = isType
            if isType { tokens.insert(SQLToken(kind: .typeName, range: waiting.range), at: waiting.place) }
            if stop == .atType { isStopped = true }
        }

        private mutating func readStatement(_ mark: Mark, _ text: Range<Int>?) {
            // An argument may be called `language`.
            if !level.saysLanguage, level.last.word.contains(.language), level.second.kind != .open, level.second.kind != .comma {
                level.saysLanguage = true
                level.languageName = languageName(mark, text)
                if stop == .atLanguage { isStopped = true }
            }
            // `create function` or `create or replace procedure`, wherever it
            // starts: inside a block, other words come before it.
            if mark.word.contains(.routine), level.last.word.contains(.create) { level.createsRoutine = true }
            if mark.kind == .semicolon {
                (level.createsRoutine, level.saysLanguage, level.languageName) = (false, false, nil)
                if stop == .atLanguage { isStopped = true }
            }
        }

        /// The name after `language`, which may be in quotes of either kind.
        private func languageName(_ mark: Mark, _ text: Range<Int>?) -> String? {
            switch mark.kind {
            case .word: return text.map { String(decoding: units[$0], as: UTF16.self).lowercased() }
            case .quotedName, .string:
                // One that goes over lines is the name of none.
                guard let text else { return "" }
                guard text.count >= 2 else { return nil }
                return String(decoding: units[(text.lowerBound + 1)..<(text.upperBound - 1)], as: UTF16.self).lowercased()
            default: return nil
            }
        }

        // MARK: Pieces

        private mutating func word() {
            let start = index
            // FNV-1a.
            var hash: UInt32 = 2_166_136_261
            while index < frame.end, isWordUnit(units[index]) {
                hash = (hash ^ UInt32(Words.lowercased(units[index]))) &* 16_777_619
                index += 1
            }
            let word = words.word(at: start..<index, hash: hash, in: units)
            if word.contains(.keyword) { add(.keyword, from: start) }
            pass(Mark(kind: .word, word: word), text: start..<index)
        }

        /// `@id`, a variable, or `#orders`, a temporary table: a plain name, whatever word it has in it.
        private mutating func markedName(from start: Int) {
            index += 1
            while index < frame.end, isWordUnit(units[index]) { index += 1 }
            if units[start] == atSign {
                add(.parameter, from: start)
                pass(Mark(kind: .variable))
            } else {
                pass(Mark(kind: .word), text: start..<index)
            }
        }

        /// Starts a string, a comment or a name in quotes, whose opening was
        /// passed, and reads it as far as it goes here.
        private mutating func open(_ mode: Mode, from start: Int) {
            self.mode = mode
            switch mode {
            case .lineComment, .blockComment, .code: break
            // What is before it need not wait for its end.
            case .quotedName: settle(before: Mark(kind: .quotedName))
            case .string, .dollarString: settle(before: Mark(kind: .string))
            }
            if !isStopped { resume(from: start, isWhole: true) }
        }

        /// Reads the string, comment or name in quotes that `index` is in.
        /// `isWhole` is whether it starts at `start`, and not before this part.
        private mutating func resume(from start: Int, isWhole: Bool) {
            let (kind, isOver): (SQLToken.Kind, Bool)
            switch mode {
            case .code: return
            case .lineComment:
                while index < frame.end, units[index] != newline { index += 1 }
                (kind, isOver) = (.comment, index < frame.end)
            case .blockComment(let depth): (kind, isOver) = (.comment, blockComment(depth))
            case .string(let quote, let backslashes): (kind, isOver) = (.string, string(until: quote, backslashes: backslashes))
            case .quotedName(let close): (kind, isOver) = (.quotedIdentifier, quoted(until: close))
            case .dollarString(let delimiter):
                let found = position(of: delimiter[...], from: index, to: frame.end)
                index = found.map { $0 + delimiter.count } ?? frame.end
                (kind, isOver) = (.string, found != nil)
            }
            if index > start { add(kind, from: start) }
            // A language's name still being typed counts as it is.
            guard isOver || (stop == .atLanguage && index == frame.end) else { return }
            mode = .code
            let text = isWhole ? start..<index : nil
            switch kind {
            case .string: pass(Mark(kind: .string), text: text)
            case .quotedIdentifier: pass(Mark(kind: .quotedName), text: text)
            default: break
            }
        }

        /// `/* ... */`, nested when the dialect says so.
        private mutating func blockComment(_ depth: Int) -> Bool {
            var depth = depth
            while index < frame.end {
                if units[index] == star, at(index + 1) == slash {
                    index += 2
                    depth -= 1
                    if depth == 0 { return true }
                } else if rules.blockCommentsNest, units[index] == slash, at(index + 1) == star {
                    index += 2
                    depth += 1
                } else {
                    index += 1
                }
            }
            mode = .blockComment(depth: depth)
            return false
        }

        /// To the closing quote, or not. A doubled quote is one quote inside.
        private mutating func string(until quote: UInt16, backslashes: Bool) -> Bool {
            while index < frame.end {
                let unit = units[index]
                if backslashes, unit == backslash {
                    index = min(index + 2, frame.end)
                } else if unit == quote {
                    index += 1
                    guard at(index) == quote else { return true }
                    index += 1
                } else {
                    index += 1
                }
            }
            return false
        }

        private mutating func quoted(until close: UInt16) -> Bool {
            while index < frame.end {
                if units[index] == close {
                    index += 1
                    guard at(index) == close else { return true }
                }
                index += 1
            }
            return false
        }

        /// `$1`, or a dollar-quoted string `$tag$ ... $tag$`.
        private mutating func dollarToken(from start: Int) {
            index += 1
            if isDigit(at(index)) {
                while isDigit(at(index)) { index += 1 }
                add(.parameter, from: start)
                pass(Mark(kind: .other))
                return
            }
            // The tag: a name that does not start with a digit, or nothing.
            var tagEnd = index
            while tagEnd < frame.end, isWordUnit(units[tagEnd]), units[tagEnd] != dollar { tagEnd += 1 }
            guard at(tagEnd) == dollar else { return }
            let delimiter = Array(units[start...tagEnd])
            index = tagEnd + 1
            settle(before: Mark(kind: .string))
            if isStopped { return }
            guard opensBodies, let language = bodyLanguage(until: delimiter) else {
                open(.dollarString(delimiter), from: start)
                return
            }
            add(.string, from: start)
            outer.append(level)
            outerFrames.append(frame)
            outerWords.append(words)
            level = Level(language: language, delimiter: delimiter)
            frame = self.frame(of: delimiter, from: index, within: frame)
            words = words.body(language)
        }

        /// The language of the code in the dollar-quoted string that starts
        /// at `index`, as an index in the dialect's: what follows `as` where
        /// a function or a procedure is created, or follows `do`. Nil when it
        /// is no code, or is in a language not colored here.
        private mutating func bodyLanguage(until delimiter: [UInt16]) -> Int? {
            let languages = words.dialect.bodyLanguages
            guard !languages.isEmpty else { return nil }
            let isBlock =
                level.last.word.contains(.do)
                || (level.second.word.contains(.language) && level.third.word.contains(.do) && level.last.kind != .semicolon)
            guard isBlock || (level.last.word.contains(.as) && level.createsRoutine) else { return nil }
            // It may be named after the code instead.
            guard let name = level.languageName ?? nameAfterBody(until: delimiter) else { return 0 }
            return languages.firstIndex { $0.name == name }
        }

        /// The language that the rest of the statement names, after the code that starts at `index`.
        private mutating func nameAfterBody(until delimiter: [UInt16]) -> String? {
            // Where the code around it ends, which can be after this part.
            var end = units.count
            for level in (outer + [level]).dropFirst() {
                let found = position(of: level.delimiter[...], from: index, to: end)
                looked = max(looked, found.map { $0 + level.delimiter.count } ?? end)
                end = found ?? end
            }
            guard let close = position(of: delimiter[...], from: index, to: end) else {
                looked = max(looked, end)
                return nil
            }
            var rest = Scanner(units: units, from: close + delimiter.count, words: words, opensBodies: false, stop: .atLanguage)
            rest.readPart(to: end)
            looked = max(looked, endOfLine(from: rest.index))
            return rest.level.languageName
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
        }

        private func at(_ position: Int) -> UInt16? {
            position >= frame.first && position < frame.end ? units[position] : nil
        }

        private func matches(_ pattern: ArraySlice<UInt16>, at position: Int) -> Bool {
            guard position + pattern.count <= frame.end else { return false }
            for offset in 0..<pattern.count where units[position + offset] != pattern[pattern.startIndex + offset] { return false }
            return true
        }

        /// Where `pattern`, which starts with a `$`, is first.
        private func position(of pattern: ArraySlice<UInt16>, from start: Int, to end: Int) -> Int? {
            var at = start
            search: while at + pattern.count <= end {
                if units[at] == dollar {
                    for offset in 1..<pattern.count where units[at + offset] != pattern[pattern.startIndex + offset] {
                        at += 1
                        continue search
                    }
                    return at
                }
                at += 1
            }
            return nil
        }

        private func isDigit(_ unit: UInt16?) -> Bool {
            guard let unit else { return false }
            return unit >= 48 && unit <= 57
        }

        private func isWordUnit(_ unit: UInt16?) -> Bool {
            guard let unit else { return false }
            return isWordStart(unit) || isDigit(unit) || unit == dollar || rules.nameMarks.contains(unit)
        }

        private let newline: UInt16 = 10
        private let carriageReturn: UInt16 = 13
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
