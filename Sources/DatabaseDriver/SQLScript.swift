import Foundation

/// The statements of a script, for a driver to send one at a time.
package enum SQLScript {
    package struct Statement: Equatable {
        /// As it was written, without its semicolon.
        package var text: String
        /// Where `text` starts in the script, in code points, as a database
        /// counts an error's position.
        package var offset: Int
        /// Its bare words, in lower case: none from strings, comments and
        /// quoted names.
        package var words: [String]
        /// True for the rest of a script from a routine on whose code is not
        /// in quotes. Where that code ends is not known, so it goes in one
        /// piece and may hold several statements.
        package var isRest = false
    }

    /// Splits at the semicolons between statements: not those in a string, a
    /// comment, a quoted name, parentheses or a `BEGIN ATOMIC` body. A comment
    /// after the last statement stays with it, as alone it is no statement.
    package static func statements(in sql: String, dialect: SQLDialect) -> [Statement] {
        let units = Array(sql.utf16)
        var bare = units
        /// Where a comment starts that MySQL runs: `/*! ... */`.
        var executable: [Int] = []
        for token in SQLTokenizer.tokens(in: sql, dialect: dialect)
        where [.string, .comment, .quotedIdentifier].contains(token.kind) {
            let range = token.range.location..<min(NSMaxRange(token.range), units.count)
            if token.kind == .comment, units[range].starts(with: "/*!".utf16) { executable.append(range.lowerBound) }
            // Something other than a space, so that `'a'` still counts as text.
            for index in range { bare[index] = token.kind == .comment ? 0x20 : 0x27 }
        }

        var found: [(range: Range<Int>, words: [String], isRest: Bool)] = []
        var start = 0
        var words: [String] = []
        var parentheses = 0
        /// How many `END`s the `BEGIN ATOMIC` body still needs.
        var atomic = 0
        var hasAtomicBody = false

        func close(at end: Int, isRest: Bool = false) {
            let isBlank = String(decoding: bare[start..<end], as: UTF16.self).allSatisfy(\.isWhitespace)
            if !isBlank || executable.contains(where: (start..<end).contains) {
                found.append((start..<end, words, isRest))
            } else if end == units.count, let last = found.indices.last {
                found[last].range = found[last].range.lowerBound..<end
            }
            start = min(end + 1, units.count)
            words = []
            parentheses = 0
            atomic = 0
            hasAtomicBody = false
        }

        var index = 0
        while index < bare.count {
            if isWordUnit(bare[index]) {
                let wordStart = index
                while index < bare.count, isWordUnit(bare[index]) { index += 1 }
                let word = String(decoding: bare[wordStart..<index], as: UTF16.self).lowercased()
                // `as end` and `t.end` are names.
                let isName = words.last == "as" || (wordStart > 0 && bare[wordStart - 1] == 0x2E)
                if atomic > 0, !isName {
                    if word == "case" { atomic += 1 }
                    if word == "end" { atomic -= 1 }
                } else if word == "atomic", words.last == "begin", words.first == "create" {
                    atomic = 1
                    hasAtomicBody = true
                }
                words.append(word)
                continue
            }
            switch bare[index] {
            case 0x28: parentheses += 1
            case 0x29: parentheses = max(0, parentheses - 1)
            case 0x3B where parentheses == 0 && atomic == 0:
                if !hasAtomicBody, hasBareBody(words) {
                    close(at: units.count, isRest: true)
                    index = units.count
                    continue
                }
                close(at: index)
            default: break
            }
            index += 1
        }
        if start < units.count { close(at: units.count) }

        return found.map { piece in
            Statement(
                text: String(decoding: units[piece.range], as: UTF16.self),
                offset: String(decoding: units[..<piece.range.lowerBound], as: UTF16.self).unicodeScalars.count,
                words: piece.words, isRest: piece.isRest)
        }
    }

    /// Whether a statement, read up to a semicolon, makes a routine whose code
    /// is several statements without quotes, as MySQL's are.
    private static func hasBareBody(_ words: [String]) -> Bool {
        guard words.first == "create" || words.first == "alter" else { return false }
        let routines: Set = ["function", "procedure", "trigger", "event"]
        let others: Set = ["table", "view", "index", "database", "schema", "user", "role", "server", "tablespace"]
        guard let kind = words.first(where: { routines.contains($0) || others.contains($0) }), routines.contains(kind)
        else { return false }
        return !Set(["begin", "then", "loop", "while", "repeat"]).isDisjoint(with: words)
    }

    private static func isWordUnit(_ unit: UInt16) -> Bool {
        (unit >= 48 && unit <= 57) || (unit >= 65 && unit <= 90) || (unit >= 97 && unit <= 122)
            || unit == 95 || unit == 36 || unit > 127
    }
}
