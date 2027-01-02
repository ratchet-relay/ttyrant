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
        /// True when all of a rest is known to be the one routine.
        package var isOneRoutine = false
        /// Where `text` starts in the script, in UTF-16 units, as an editor counts.
        package var start: Int
        /// The statement itself in the script, in UTF-16 units: without the
        /// space and the comments around it, and with the semicolon that ends it.
        package var range: Range<Int>
    }

    /// Splits at the semicolons between statements: not those in a string, a
    /// comment, a quoted name, parentheses or a `BEGIN ATOMIC` body. A comment
    /// after the last statement stays with it, as alone it is no statement.
    package static func statements(in sql: String, dialect: SQLDialect) -> [Statement] {
        let units = Array(sql.utf16)
        var bare = units
        /// The comments that MySQL runs: `/*! ... */`.
        var executable: [Range<Int>] = []
        for token in SQLTokenizer.tokens(in: sql, dialect: dialect)
        where [.string, .comment, .quotedIdentifier].contains(token.kind) {
            let range = token.range.location..<min(NSMaxRange(token.range), units.count)
            if token.kind == .comment, units[range].starts(with: "/*!".utf16) { executable.append(range) }
            // Something other than a space, so that `'a'` still counts as text.
            for index in range { bare[index] = token.kind == .comment ? 0x20 : 0x27 }
        }

        var found: [(range: Range<Int>, own: Range<Int>, words: [String], isRest: Bool)] = []
        var start = 0
        var words: [String] = []
        var parentheses = 0
        /// How many `END`s the `BEGIN ATOMIC` body still needs.
        var atomic = 0
        var hasAtomicBody = false

        /// The first of `executable` that no statement closed so far holds.
        /// They are in the order of the text, as the statements are.
        var nextExecutable = 0

        func close(at end: Int, isRest: Bool = false) {
            while nextExecutable < executable.count, executable[nextExecutable].lowerBound < start { nextExecutable += 1 }
            let firstExecutable = nextExecutable
            while nextExecutable < executable.count, executable[nextExecutable].lowerBound < end { nextExecutable += 1 }
            let run = executable[firstExecutable..<nextExecutable]
            let firsts = [bare[start..<end].firstIndex { !isSpace($0) }, run.first?.lowerBound].compactMap { $0 }
            let lasts = [bare[start..<end].lastIndex { !isSpace($0) }.map { $0 + 1 }, run.last?.upperBound].compactMap { $0 }
            if let first = firsts.min(), let last = lasts.max() {
                found.append((start..<end, first..<(end < units.count ? end + 1 : last), words, isRest))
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

        // The pieces are in the order of the text, so the code points before
        // each are counted on from the one before it. A surrogate without its
        // pair is one code point, as it is when the text is decoded.
        var counted = 0
        var offset = 0
        return found.map { piece in
            while counted < piece.range.lowerBound {
                let isSecondOfPair =
                    UTF16.isTrailSurrogate(units[counted]) && counted > 0 && UTF16.isLeadSurrogate(units[counted - 1])
                if !isSecondOfPair { offset += 1 }
                counted += 1
            }
            return Statement(
                text: String(decoding: units[piece.range], as: UTF16.self),
                offset: offset,
                words: piece.words, isRest: piece.isRest,
                isOneRoutine: piece.isRest && isOneRoutine(bare[piece.own])
                    && !executable.contains { piece.own.contains($0.lowerBound) },
                start: piece.range.lowerBound, range: piece.own)
        }
    }

    /// Whether an `END` after `words`, in lower case, is of a column of T-SQL and no block's: `generated always as row end`,
    /// or one of a ledger table. `select 1 as row` before a block's `END` is not.
    package static func isColumnEnd(after words: some BidirectionalCollection<String>) -> Bool {
        let last = Array(words.suffix(3))
        return last.count == 3 && last[0] == "always" && last[1] == "as" && ["row", "transaction_id", "sequence_number"].contains(last[2])
    }

    /// Whether a statement, read up to a semicolon, makes a routine whose code
    /// is several statements without quotes, as MySQL's are.
    private static func hasBareBody(_ words: [String]) -> Bool {
        makesRoutine(words) && !Set(["begin", "then", "loop", "while", "repeat"]).isDisjoint(with: words)
    }

    static func makesRoutine(_ words: [String]) -> Bool {
        guard words.first == "create" || words.first == "alter" else { return false }
        let routines: Set = ["function", "procedure", "trigger", "event"]
        let others: Set = ["table", "view", "index", "database", "schema", "user", "role", "server", "tablespace"]
        return words.first { routines.contains($0) || others.contains($0) }.map(routines.contains) ?? false
    }

    /// Whether a rest, which starts with a routine, is nothing but that one.
    /// Only a routine's code has an `END` right after a semicolon, and no
    /// routine makes another: when the last piece is such an `END` and no
    /// other piece makes a routine, nothing comes after the first. False when
    /// that cannot be told.
    private static func isOneRoutine(_ bare: ArraySlice<UInt16>) -> Bool {
        let pieces = bare.split(separator: 0x3B).map { piece in
            piece.split { !isWordUnit($0) }.map { String(decoding: $0, as: UTF16.self).lowercased() }
        }.filter { !$0.isEmpty }
        // `end`, or with a label, or `end if`.
        guard let last = pieces.last, last.first == "end", last.count <= 2 else { return false }
        return !pieces.dropFirst().contains(where: makesRoutine)
    }

    package static func isSpace(_ unit: UInt16) -> Bool {
        UnicodeScalar(unit).map(Character.init)?.isWhitespace ?? false
    }

    private static func isWordUnit(_ unit: UInt16) -> Bool {
        (unit >= 48 && unit <= 57) || (unit >= 65 && unit <= 90) || (unit >= 97 && unit <= 122)
            || unit == 95 || unit == 36 || unit > 127
    }
}
