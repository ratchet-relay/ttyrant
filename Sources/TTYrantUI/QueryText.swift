import DatabaseDriver
import Foundation

/// What the query tab works out from text alone: what to send, what to
/// say about it, and where an error points.
enum QueryText {
    /// What Command-Return sends: the selection when there is one, else the
    /// whole text. Nil when that is only blank. The offset is where it starts
    /// in the editor, in UTF-16 units, for pointing at an error.
    static func toRun(_ text: String, selection: NSRange) -> (sql: String, offset: Int)? {
        let whole = text as NSString
        let range = selection.length > 0 ? selection : NSRange(location: 0, length: whole.length)
        let sql = whole.substring(with: range)
        guard !sql.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return (sql, range.location)
    }

    /// Where an error's 1-based position falls in the editor, one character
    /// long. The database counts characters as code points.
    static func errorRange(position: Int, in sql: String, offset: Int) -> NSRange? {
        let scalars = sql.unicodeScalars
        guard position >= 1, position <= scalars.count else { return nil }
        let index = scalars.index(scalars.startIndex, offsetBy: position - 1)
        let start = sql.utf16.distance(from: sql.utf16.startIndex, to: index)
        let length = String(scalars[index]).utf16.count
        return NSRange(location: offset + start, length: length)
    }

    /// What to mark for an error at `range`: the whole name it falls in,
    /// such as `shop.ordrs` or `"Order"`, or the one character when it is
    /// not in a name.
    static func errorMark(_ range: NSRange, in text: String) -> NSRange {
        let units = Array(text.utf16)
        func isNameUnit(_ unit: UInt16) -> Bool {
            switch unit {
            case 48...57, 65...90, 97...122, 95, 36, 46, 34: true  // digits, letters, _ $ . "
            default: unit > 127
            }
        }
        guard range.location < units.count, isNameUnit(units[range.location]) else { return range }
        var start = range.location
        var end = range.location
        while start > 0, isNameUnit(units[start - 1]) { start -= 1 }
        while end < units.count, isNameUnit(units[end]) { end += 1 }
        return NSRange(location: start, length: end - start)
    }

    /// The line under the grid for one result.
    static func footer(_ result: QueryResult, rowLimit: Int, elapsed: Duration) -> String {
        var parts: [String] = []
        if !result.columns.isEmpty {
            let count = result.rows.count
            var rows = "\(count.formatted()) \(count == 1 ? "row" : "rows")"
            if result.isCutShort { rows += ", stopped at the limit of \(rowLimit.formatted()); add a LIMIT to see others" }
            parts.append(rows)
        } else {
            parts.append(result.status.isEmpty ? "Done" : result.status)
        }
        parts.append(time(elapsed))
        return parts.joined(separator: " · ")
    }

    /// The error as the user reads it, with the line and column it points at.
    static func describe(_ error: DatabaseError, in sql: String) -> String {
        var lines = [error.kind == .canceled ? "Canceled." : error.message]
        if error.kind != .canceled {
            if let detail = error.detail { lines.append("Detail: \(detail)") }
            if let hint = error.hint { lines.append("Hint: \(hint)") }
            if let position = error.position, let (line, column) = lineAndColumn(position, in: sql) {
                lines.append("At line \(line), column \(column).")
            }
        }
        return lines.joined(separator: "\n")
    }

    static func lineAndColumn(_ position: Int, in sql: String) -> (Int, Int)? {
        let scalars = Array(sql.unicodeScalars)
        guard position >= 1, position <= scalars.count else { return nil }
        var line = 1
        var column = 1
        for scalar in scalars[..<(position - 1)] {
            if scalar == "\n" {
                line += 1
                column = 1
            } else {
                column += 1
            }
        }
        return (line, column)
    }

    static func time(_ elapsed: Duration) -> String {
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        if seconds < 1 { return "\(Int((seconds * 1000).rounded())) ms" }
        return String(format: "%.2f s", seconds)
    }

    /// A value as one line of a grid cell. The whole value is still what is copied.
    static func cell(_ value: String) -> String {
        let limit = 500
        var line = value.count > limit ? String(value.prefix(limit)) + "…" : value
        if line.contains(where: \.isNewline) {
            line = line.replacingOccurrences(of: "\r\n", with: "↵").replacingOccurrences(of: "\n", with: "↵")
                .replacingOccurrences(of: "\r", with: "↵")
        }
        return line.replacingOccurrences(of: "\t", with: "    ")
    }

    /// Rows as tab-separated lines, as a spreadsheet takes them. NULL is empty.
    static func tabSeparated(_ rows: [[String?]]) -> String {
        rows.map { row in row.map { $0 ?? "" }.joined(separator: "\t") }.joined(separator: "\n")
    }
}

extension QueryText {
    /// An identifier as the dialect writes it: bare when it is a plain
    /// lower-case word that is not a keyword, quoted otherwise.
    static func identifier(_ name: String, in dialect: SQLDialect) -> String {
        let plain = name.first.map { $0 == "_" || ($0.isASCII && $0.isLowercase) } ?? false
            && name.allSatisfy { $0 == "_" || ($0.isASCII && ($0.isLowercase || $0.isNumber)) }
        guard !plain || dialect.keywords.contains(name) else { return name }
        let quote = dialect.identifierQuotes.first ?? SQLDialect.QuotePair("\"", "\"")
        let doubled = name.replacingOccurrences(of: String(quote.close), with: String(quote.close) + String(quote.close))
        return "\(quote.open)\(doubled)\(quote.close)"
    }

    /// What opening a table from the schema tree puts in a new query tab.
    static func preview(schema: String?, table: String, in dialect: SQLDialect) -> String {
        let name = [schema, table].compactMap { $0 }.map { identifier($0, in: dialect) }.joined(separator: ".")
        return "select * from \(name) limit 100;"
    }
}
