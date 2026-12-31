import DatabaseDriver
import Foundation
import TTYrantKit

/// Finds the word that opened the block an `END` or an `UNTIL` closes, by
/// counting each `END` on the way back against the words that open one.
/// Each word is judged by what is next to it: `end` and `begin` may be names,
/// and `if` and `repeat` functions.
///
/// An `IF` opens only with its `THEN`, and a `WHILE` or MariaDB's `FOR` with
/// its `DO`. PostgreSQL has a `LOOP` for those two.
@MainActor
struct SQLBlockReader {
    private enum Answer {
        case goOn, nothing
        case opener(NSRange)
    }

    /// The word that closes, in lower case.
    private let closer: String
    private let text: String
    private let units: NSString
    private let dialect: SQLDialect

    /// Blocks closed further down whose opening word is still to come.
    private var closed = 0
    /// Each `THEN` and `DO` whose first word is still to come, as how many
    /// blocks were `closed` there: its first word is at the same level, and
    /// not in a `CASE` between the two.
    private var (thens, dos): ([Int], [Int]) = ([], [])
    /// The last code above, a word whose neighbor before it is still to
    /// come, and the two after that one.
    private var last: CodePart?
    private var (current, next, afterNext): (CodePart?, CodePart?, CodePart?)
    /// Whether the last statement above is an `UNTIL`, which has no semicolon.
    private var (isAfterUntil, hasSemicolon) = (false, false)

    private init(_ closer: String, in text: String, dialect: SQLDialect) {
        (self.closer, self.text, self.units, self.dialect) = (closer, text, text as NSString, dialect)
    }

    /// The word that opened the block which `closer`, the first word of the
    /// line at `start`, closes. Nil when it closes none there.
    static func opener(of closer: String, at start: Int, in text: String, _ document: CodeDocument, dialect: SQLDialect) -> NSRange? {
        if let statements = dialect.statementsWithBegin { return opener(at: start, document, notBefore: statements) }
        var reader = SQLBlockReader(closer, in: text, dialect: dialect)
        var answer = Answer.goOn
        document.codeAbove(start, longest: "conflict".utf16.count) { part in
            answer = reader.read(part)
            if case .goOn = answer { return true }
            return false
        }
        // The first word of the text has nothing before it.
        if case .goOn = answer { answer = reader.read(nil) }
        if case .opener(let range) = answer { return range }
        return nil
    }

    /// The same for T-SQL, where `begin`, `case` and `end` are reserved, so none of them is a name, and any `BEGIN` opens a
    /// block that is not one of the statements that start with it.
    private static func opener(at start: Int, _ document: CodeDocument, notBefore statements: Set<String>) -> NSRange? {
        var closed = 0
        var next: String?
        var found: NSRange?
        /// The words before the last `END`, up to three, while nothing else is between them.
        var beforeEnd: [String]?
        document.codeAbove(start, longest: "sequence_number".utf16.count) { part in
            defer { next = part.word }
            if let words = beforeEnd {
                beforeEnd = part.word.flatMap { words.count < 3 ? [$0] + words : nil }
                if let beforeEnd, SQLScript.isColumnEnd(after: beforeEnd) { closed -= 1 }
            }
            guard part.isKeyword, let word = part.word else { return true }
            if word == "end", next != "conversation" {
                closed += 1
                beforeEnd = []
            }
            guard word == "case" || (word == "begin" && !(next.map(statements.contains) ?? false)) else { return true }
            closed -= 1
            if closed < 0 { found = part.range }
            return closed >= 0
        }
        return found
    }

    /// Takes the part before those read so far, and judges the one after it.
    private mutating func read(_ part: CodePart?) -> Answer {
        if last == nil { last = part }
        defer { (current, next, afterNext) = (part, current, next) }
        guard let current else { return .goOn }
        if current.unit == ";" {
            // No `IF` and `THEN`, nor `WHILE` and `DO`, has one between them.
            (thens, dos, hasSemicolon) = ([], [], true)
            // In the middle of a statement only a `CASE` of the same one closes.
            return isAfterStatement || isAfterUntil ? .goOn : .nothing
        }
        // PostgreSQL's dialect does not have `IF` among its keywords.
        guard let word = current.word, current.isKeyword || word == "if" else { return .goOn }
        return judge(word, at: current.range, after: part)
    }

    private mutating func judge(_ word: String, at range: NSRange, after before: CodePart?) -> Answer {
        if let before, before.unit == "." || before.unit == "@" { return .goOn }
        let isSecond = before?.word == "end"
        switch word {
        case "end":
            if !isInExpression(after: before), !isValueOfBranch(after: before) { closed += 1 }
        case "then": thens.append(closed)
        case "do":
            // `DO NOTHING`, and the `DO UPDATE SET` of an `ON CONFLICT`.
            let isOfInsert = next?.word == "nothing" || (next?.word == "update" && afterNext?.word == "set")
            if !isOfInsert { dos.append(closed) }
        case "until":
            if !hasSemicolon { isAfterUntil = true }
        case "when", "elsif", "elseif": _ = takesLast(of: &thens)
        case "if":
            guard !isSecond, !isInExpression(after: before), takesLast(of: &thens) else { return .goOn }
            return opens(word, at: range)
        case "while", "for":
            guard !isSecond, next?.word != "update", next?.word != "share", takesLast(of: &dos) else { return .goOn }
            return opens(word, at: range)
        case "loop":
            if isSecond, isEndOfLoop(range) { return .goOn }
            dos = []
            return opens(word, at: range)
        case "repeat":
            // The function has its bracket after it. So may the loop, when
            // its first statement starts with one: a function has no query
            // there without a bracket of its own.
            let isLoop = next?.unit != "(" || startsStatement(after: before) || ["select", "with"].contains(afterNext?.word)
            guard !isSecond, isLoop, !isInExpression(after: before) else { return .goOn }
            return opens(word, at: range)
        case "case":
            return isSecond ? .goOn : opens(word, at: range)
        case "begin":
            // PostgreSQL's code has a section of declarations, which may be
            // empty. MySQL's `DECLARE` is a statement, with a name after it.
            let isDeclared = before?.word == "declare" && dialect.bodyLanguages.isEmpty
            let isValue = ["when", "else"].contains(next?.word) && ["then", "else"].contains(before?.word)
            return isDeclared || isValue || isInExpression(after: before) || isNameBeforeNext() ? .goOn : opens(word, at: range)
        default: break
        }
        return .goOn
    }

    /// Whether the word being read is the first one of the last `THEN` or `DO`.
    private func takesLast(of levels: inout [Int]) -> Bool {
        while let last = levels.last, last > closed { levels.removeLast() }
        guard levels.last == closed else { return false }
        levels.removeLast()
        return true
    }

    private mutating func opens(_ word: String, at range: NSRange) -> Answer {
        guard closed == 0 else {
            closed -= 1
            return .goOn
        }
        return closes(word, at: range) ? .opener(range) : .nothing
    }

    /// Whether a statement can start, or a block end, after the last code above.
    private var isAfterStatement: Bool {
        last?.unit == ";" || last?.word.map { ["begin", "atomic", "then", "else", "do", "loop", "repeat"].contains($0) } == true
    }

    /// Whether the word being typed closes the block of this one. Any but a
    /// `CASE` ends only where a statement does: elsewhere it is a name.
    private func closes(_ opener: String, at range: NSRange) -> Bool {
        if closer == "until", opener != "repeat" { return false }
        if isInExpression(after: last) { return false }
        if opener == "case" { return true }
        guard isAfterStatement || (closer == "end" && opener == "repeat" && isAfterUntil) else { return false }
        // Anywhere but in a routine it starts a transaction. This reads the
        // text again, so it is asked for the one word only.
        guard opener == "begin", next?.word != "atomic" else { return true }
        return SQLScript.isRoutineCode(at: range.location, in: text, dialect: dialect)
    }

    // MARK: What is next to a word

    /// Words that a value comes after, or a name.
    private static let beforeValue: Set<String> = [
        "add", "all", "and", "as", "between", "by", "case", "change", "column", "distinct", "drop", "elseif", "elsif", "from", "having", "if",
        "in", "into", "is", "like", "modify", "not", "on", "or", "return", "select", "set", "until", "when", "where", "while",
    ]
    /// Words that come after a value, and start no statement.
    private static let afterValue: Set<String> = [
        "and", "as", "asc", "between", "desc", "from", "in", "is", "like", "not", "or",
    ]

    /// Whether a word after `before` is a value or a name there, as after a
    /// comma: no statement starts in that place, and no block ends.
    private func isInExpression(after before: CodePart?) -> Bool {
        guard let before else { return false }
        if let word = before.word { return Self.beforeValue.contains(word) }
        // The end of a `<<label>>` is no operator.
        if before.unit == ">", before.range.location > 0, units.character(at: before.range.location - 1) == 62 { return false }
        return before.unit.map { ",(=<>+-*/%|!&^~".unicodeScalars.contains($0) } ?? false
    }

    /// Whether an `end` after `before` is a column or a variable: the value
    /// of a branch, by what is after it, or the name in MySQL's `DECLARE`.
    private func isValueOfBranch(after before: CodePart?) -> Bool {
        switch before?.word {
        case "declare": true
        // With nothing after it, the `END` being typed is.
        case "then", "else":
            next.map { ["else", "when", "end"].contains($0.word) || isNameBeforeNext() } ?? (closer == "end")
        default: false
        }
    }

    /// Whether a statement can start after `before`, and no value.
    private func startsStatement(after before: CodePart?) -> Bool {
        guard let before else { return true }
        if let word = before.word { return ["begin", "do", "loop", "repeat"].contains(word) }
        return before.unit == ";" || before.unit == ":"
    }

    /// Whether what follows makes a name of the word: a comma or an operator.
    /// A bracket does not, as a statement may start with one.
    private func isNameBeforeNext() -> Bool {
        guard let next else { return false }
        if let word = next.word { return Self.afterValue.contains(word) }
        // A block may start with a `<<label>>`.
        if next.unit == "<", afterNext?.unit == "<" { return false }
        return next.unit.map { ",.)=<>+-*/%|!&^~".unicodeScalars.contains($0) } ?? false
    }

    /// Whether a `LOOP` after an `end` is of an `END LOOP`, which has a
    /// semicolon after it, or a label and one. In the header of a loop the
    /// `end` is of a `CASE`, or a name.
    private func isEndOfLoop(_ loop: NSRange) -> Bool {
        guard let next else { return false }
        if next.unit == ";" { return true }
        guard next.word != nil || next.isText, afterNext?.unit == ";" else { return false }
        let between = NSRange(location: NSMaxRange(loop), length: next.range.location - NSMaxRange(loop))
        return units.rangeOfCharacter(from: .newlines, range: between).location == NSNotFound
    }
}
