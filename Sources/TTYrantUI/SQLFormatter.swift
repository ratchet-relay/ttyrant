import DatabaseDriver
import Foundation

/// Lays out one query on lines of its own, as a server that keeps a view
/// gives it back in a layout of its own, or in none. Only the space between
/// tokens changes: no word, name or parenthesis is touched.
enum SQLFormatter {
    private struct Piece {
        enum Kind { case word, symbol, opaque, lineComment }
        var kind: Kind
        var text: String
        /// In lower case, for a bare word.
        var word: String
        var hasSpaceBefore: Bool
    }

    /// What is inside a pair of parentheses, or the whole text.
    private struct Frame {
        /// It starts with SELECT or WITH, so its clauses go on lines of their own.
        var isQuery: Bool
        var indent: Int
        /// The clause it is in now, by its first word.
        var clause = ""
        var closesOnOwnLine = false
        /// A BETWEEN whose AND is still to come.
        var isBetween = false
        /// The indents of the CASEs that are open.
        var cases: [Int] = []
    }

    private static let step = 4
    private static let clauses: Set = [
        "select", "from", "where", "group", "having", "window", "order", "limit", "offset", "fetch", "union", "except",
        "intersect",
    ]
    private static let joinWords: Set = ["natural", "inner", "left", "right", "full", "cross", "outer"]

    static func format(_ query: String, dialect: SQLDialect) -> String {
        let pieces = pieces(of: query, dialect: dialect)
        let closing = closings(in: pieces)
        var output = ""
        var lineIndent = 0
        // `(SELECT 1) UNION SELECT 2` is one too.
        let first = pieces.first { $0.text != "(" }?.word
        var frames = [Frame(isQuery: ["select", "with"].contains(first), indent: 0)]

        for (index, piece) in pieces.enumerated() {
            let previous = index > 0 ? pieces[index - 1] : nil
            let next = index + 1 < pieces.count ? pieces[index + 1] : nil
            var frame = frames[frames.count - 1]
            /// Where the line it starts is indented to, if it starts one.
            var breaksAt: Int?
            if previous?.kind == .lineComment { breaksAt = lineIndent }

            if piece.kind == .symbol, piece.text == ")" {
                if frames.count > 1 { frames.removeLast() }
                if frame.closesOnOwnLine { breaksAt = frame.indent - step }
                frame = frames[frames.count - 1]
            } else if previous?.kind == .symbol, previous?.text == "(", frame.closesOnOwnLine {
                breaksAt = frame.indent
            } else if previous?.kind == .symbol, previous?.text == ",", frame.cases.isEmpty {
                switch frame.clause {
                case "select" where frame.isQuery, "from": breaksAt = frame.indent + step
                case "with": breaksAt = frame.indent
                default: break
                }
            }

            if piece.kind == .word, previous?.text != "." {
                switch piece.word {
                case "case":
                    // A column's own CASE is under the column, not under SELECT.
                    let indent = breaksAt ?? (frame.clause.isEmpty ? lineIndent : max(lineIndent, frame.indent + step))
                    frame.cases.append(indent)
                case "when", "else":
                    if let indent = frame.cases.last { breaksAt = indent + step }
                case "end":
                    if let indent = frame.cases.popLast() { breaksAt = indent }
                case _ where !frame.cases.isEmpty: break
                case "with" where frame.isQuery && frame.clause.isEmpty: frame.clause = "with"
                case _ where frame.isQuery && startsClause(piece.word, after: previous?.word):
                    if index > 0 { breaksAt = frame.indent }
                    frame.clause = piece.word
                case "between": frame.isBetween = true
                case "and" where frame.isBetween: frame.isBetween = false
                case "and", "or":
                    if ["where", "having"].contains(frame.clause) { breaksAt = frame.indent + step }
                case _ where frame.clause == "from" && startsJoin(pieces, at: index): breaksAt = frame.indent + step
                default: break
                }
            }
            frames[frames.count - 1] = frame

            if index > 0 {
                if let breaksAt {
                    output += "\n" + String(repeating: " ", count: breaksAt)
                    lineIndent = breaksAt
                } else if piece.hasSpaceBefore || (piece.text == "(" && previous?.word == "on") {
                    output += " "
                }
            }
            output += piece.text

            if piece.kind == .symbol, piece.text == "(" {
                var inner = Frame(isQuery: false, indent: frame.indent)
                if ["select", "with"].contains(next?.word) {
                    inner = Frame(isQuery: true, indent: lineIndent + step, closesOnOwnLine: true)
                } else if frame.clause == "from",
                    previous.map({ ["from", "join", "straight_join", "(", ","].contains($0.word.isEmpty ? $0.text : $0.word) }) == true
                {
                    // Joined tables, which MySQL puts in parentheses.
                    inner.clause = "from"
                } else if ["where", "having"].contains(frame.clause), wrapsCondition(pieces, from: index, to: closing[index]) {
                    inner.clause = frame.clause
                }
                frames.append(inner)
            }
        }
        return output
    }

    private static func startsClause(_ word: String, after previous: String?) -> Bool {
        switch (previous, word) {
        // `a IS DISTINCT FROM b`, and `WITHIN GROUP (ORDER BY c)`.
        case ("distinct", "from"), ("within", "group"): false
        default: clauses.contains(word)
        }
    }

    /// At the first word of a join, and not at a function such as `left(a, 1)`.
    private static func startsJoin(_ pieces: [Piece], at index: Int) -> Bool {
        if index > 0, joinWords.contains(pieces[index - 1].word) { return false }
        let word = pieces[index...].first { !joinWords.contains($0.word) }?.word
        return word == "join" || word == "straight_join"
    }

    /// Whether parentheses hold all of a WHERE or a HAVING, as MySQL has them.
    private static func wrapsCondition(_ pieces: [Piece], from open: Int, to close: Int?) -> Bool {
        guard let close, open > 0 else { return false }
        let before = pieces[open - 1]
        guard before.text == "(" || ["where", "having"].contains(before.word) else { return false }
        guard close + 1 < pieces.count else { return true }
        return pieces[close + 1].text == ")" || clauses.contains(pieces[close + 1].word)
    }

    /// Where each parenthesis that opens is closed.
    private static func closings(in pieces: [Piece]) -> [Int: Int] {
        var (open, found) = ([Int](), [Int: Int]())
        for (index, piece) in pieces.enumerated() where piece.kind == .symbol {
            if piece.text == "(" { open.append(index) }
            if piece.text == ")", let start = open.popLast() { found[start] = index }
        }
        return found
    }

    private static func pieces(of query: String, dialect: SQLDialect) -> [Piece] {
        let units = Array(query.utf16)
        let opaque = SQLTokenizer.tokens(in: query, dialect: dialect).filter {
            [.string, .comment, .quotedIdentifier].contains($0.kind)
        }
        var pieces: [Piece] = []
        var (index, token, hasSpace) = (0, 0, false)
        func isSpace(_ unit: UInt16) -> Bool { unit == 32 || (9...13).contains(unit) }
        func isWord(_ unit: UInt16) -> Bool {
            (48...57).contains(unit) || (65...90).contains(unit) || (97...122).contains(unit) || unit == 95 || unit == 36
                || unit >= 128
        }
        func add(_ kind: Piece.Kind, _ end: Int) {
            let text = String(decoding: units[index..<end], as: UTF16.self)
            pieces.append(Piece(kind: kind, text: text, word: kind == .word ? text.lowercased() : "", hasSpaceBefore: hasSpace))
            (index, hasSpace) = (end, false)
        }
        while index < units.count {
            while token < opaque.count, opaque[token].range.location < index { token += 1 }
            let start = token < opaque.count ? opaque[token].range.location : units.count
            if index == start {
                let range = opaque[token].range
                let isLineComment = opaque[token].kind == .comment && !query.utf16.dropFirst(index).starts(with: "/*".utf16)
                add(isLineComment ? .lineComment : .opaque, max(range.location + range.length, index + 1))
            } else if isSpace(units[index]) {
                hasSpace = true
                index += 1
            } else if isWord(units[index]) {
                add(.word, units[index..<start].firstIndex { !isWord($0) } ?? start)
            } else {
                add(.symbol, index + 1)
            }
        }
        return pieces
    }
}
