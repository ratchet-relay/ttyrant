import Foundation

/// A line that ends a batch, `GO`, where a script goes to the server in batches.
extension SQLScript {
    package struct Separator: Equatable {
        /// The line, in UTF-16 units, without the line end.
        package var line: Range<Int>
        /// How many times the batch before it runs: the number after the `GO`.
        package var count: Int
    }

    /// Whether `sql` has such a line, as `GO`.
    package static func hasSeparator(_ sql: String, dialect: SQLDialect) -> Bool {
        let units = Array(sql.utf16)
        return !separators(in: units, tokens: SQLTokenizer.tokens(in: units, dialect: dialect), dialect: dialect).isEmpty
    }

    /// The lines of `units` that are only the dialect's separator, with or without a count: not those in a string, a
    /// comment or a quoted name. Only a comment may follow it. `tokens` are those of `units`.
    package static func separators(in units: [UInt16], tokens: [SQLToken], dialect: SQLDialect) -> [Separator] {
        guard let separator = dialect.batchSeparator else { return [] }
        let (comment, quoted): (UInt16, UInt16) = (1, 2)
        var bare = units
        for token in tokens where [.string, .comment, .quotedIdentifier].contains(token.kind) {
            // Something other than a space for each, so that no separator stands alone beside it.
            for index in token.range.location..<min(NSMaxRange(token.range), units.count) { bare[index] = token.kind == .comment ? comment : quoted }
        }
        let starts = Set([separator.lowercased(), separator.uppercased()].compactMap(\.utf16.first))

        /// 1 without a number, nil for any other line.
        func count(_ line: ArraySlice<UInt16>) -> Int? {
            guard let first = line.first(where: { !isSpace($0) }), starts.contains(first) else { return nil }
            var code = line
            while let last = code.last, last == comment || isSpace(last) { code.removeLast() }
            let parts = String(decoding: code, as: UTF16.self).split(whereSeparator: \.isWhitespace)
            guard parts.first?.lowercased() == separator, parts.count <= 2 else { return nil }
            guard parts.count == 2 else { return 1 }
            return parts[1].allSatisfy { $0.isASCII && $0.isNumber } ? Int(parts[1]) : nil
        }

        var found: [Separator] = []
        var start = 0
        while start <= units.count {
            let end = units[start...].firstIndex { $0 == 10 || $0 == 13 } ?? units.count
            if let count = count(bare[start..<end]) { found.append(Separator(line: start..<end, count: count)) }
            start = end + 1
        }
        return found
    }
}
