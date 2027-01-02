import Foundation

/// `DELIMITER`, a command of the `mysql` client and not of the server: it names what ends a
/// statement from there on, so that one can have semicolons in it.
extension SQLScript {
    /// What is between two delimiters, or the script up to a `DELIMITER` line.
    package struct Piece: Equatable {
        package var text: String
        /// Where `text` starts in the script, in code points.
        package var offset: Int
        /// Where it starts, in UTF-16 units.
        package var start: Int
        /// True where a delimiter of its own ends it: it goes to the server in one go, as semicolons
        /// end nothing in it. False where they do.
        package var isWhole: Bool

        /// What to send of it, placed in the script.
        package func statements(dialect: SQLDialect) -> [Statement] {
            var found = SQLScript.statements(in: text, dialect: dialect)
            if isWhole, let first = found.first, let last = found.last {
                let isSeveral = found.count > 1
                found = [first]
                (found[0].text, found[0].offset, found[0].start) = (text, 0, 0)
                found[0].range = first.range.lowerBound..<last.range.upperBound
                if isSeveral { (found[0].isRest, found[0].isOneRoutine) = (true, false) }
            }
            return found.map { statement in
                var statement = statement
                statement.offset += offset
                statement.start += start
                statement.range = (statement.range.lowerBound + start)..<(statement.range.upperBound + start)
                return statement
            }
        }
    }

    /// The script cut where the `mysql` client would cut it, without the `DELIMITER` lines. Nil when it has none.
    ///
    /// Read as the client does, not with the tokenizer: a delimiter counts before a comment does, so that it can be
    /// `#`, and what is in `/*! ... */` is code, with comments of its own.
    package static func pieces(in sql: String, dialect: SQLDialect) -> [Piece]? {
        guard dialect.hasDelimiterCommand, sql.range(of: "delimiter", options: .caseInsensitive) != nil else { return nil }
        let units = Array(sql.utf16)
        func has(_ text: [UInt16], at index: Int) -> Bool {
            units[index] == text[0] && units[index...].starts(with: text)
        }
        func lineEnd(from index: Int) -> Int { units[index...].firstIndex { $0 == 10 || $0 == 13 } ?? units.count }

        let semicolon = Array(";".utf16)
        let (commentStart, commentEnd, executable) = (Array("/*".utf16), Array("*/".utf16), Array("/*!".utf16))
        var delimiter = semicolon
        var found: [Piece] = []
        var hasCommand = false
        var start = 0
        /// The code points before `counted`.
        var (counted, offset) = (0, 0)
        func close(at end: Int) {
            guard start < end else { return }
            offset += String(decoding: units[counted..<start], as: UTF16.self).unicodeScalars.count
            counted = start
            let text = String(decoding: units[start..<end], as: UTF16.self)
            found.append(Piece(text: text, offset: offset, start: start, isWhole: delimiter != semicolon))
        }

        // Only there is it the command: a column can have that name.
        var startsStatement = true
        var index = 0
        while index < units.count {
            if startsStatement, let named = delimiterNamed(at: index, in: units, lineEnd: lineEnd) {
                close(at: index)
                (delimiter, hasCommand) = (named, true)
                index = lineEnd(from: index)
                start = index
            } else if has(delimiter, at: index) {
                // The semicolons between two lines are for `statements`, which knows a routine without a delimiter.
                let end = index + delimiter.count
                if delimiter != semicolon {
                    close(at: index)
                    start = end
                }
                index = end
                startsStatement = true
            } else if has(executable, at: index) {
                index += executable.count
                startsStatement = false
            } else if has(commentEnd, at: index) {
                index += commentEnd.count
            } else if has(commentStart, at: index) {
                index += commentStart.count
                while index < units.count, !has(commentEnd, at: index) { index += 1 }
                index = min(index + commentEnd.count, units.count)
            } else if startsLineComment(at: index, in: units) {
                index = lineEnd(from: index)
            } else if [0x27, 0x22, 0x60].contains(units[index]) {
                let quote = units[index]
                let escapes = quote != 0x60 && dialect.stringsUseBackslashEscapes
                index += 1
                while index < units.count, units[index] != quote { index += escapes && units[index] == 0x5C ? 2 : 1 }
                index = min(index + 1, units.count)
                startsStatement = false
            } else {
                if !isSpace(units[index]) { startsStatement = false }
                index += 1
            }
        }
        guard hasCommand else { return nil }
        close(at: units.count)
        return found
    }

    /// The delimiter that a command at `start` names, without the quotes it can have around it.
    private static func delimiterNamed(at start: Int, in units: [UInt16], lineEnd: (Int) -> Int) -> [UInt16]? {
        let word = Array("delimiter".utf16)
        guard units[start] | 0x20 == word[0], units[start...].prefix(word.count).map({ $0 | 0x20 }) == word else { return nil }
        let rest = units[(start + word.count)..<lineEnd(start)]
        guard let space = rest.first, isSpace(space) else { return nil }
        let name = rest.drop(while: isSpace)
        guard let first = name.first else { return nil }
        let isQuoted = [0x27, 0x22, 0x60].contains(first)
        let named = isQuoted ? name.dropFirst().prefix { $0 != first } : name.prefix { !isSpace($0) }
        return named.isEmpty ? nil : Array(named)
    }

    /// `#`, or `--` with a space or nothing after it.
    private static func startsLineComment(at index: Int, in units: [UInt16]) -> Bool {
        if units[index] == 0x23 { return true }
        guard units[index] == 0x2D, index + 1 < units.count, units[index + 1] == 0x2D else { return false }
        return index + 2 == units.count || isSpace(units[index + 2])
    }
}
