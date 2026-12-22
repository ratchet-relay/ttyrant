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
    static func footer(_ result: QueryResult, cap: RowCap, elapsed: Duration) -> String {
        var parts: [String] = []
        if !result.columns.isEmpty {
            let count = result.rows.count
            var rows = "\(count.formatted()) \(count == 1 ? "row" : "rows")"
            if result.isCutShort { rows += ", " + cap.stopped }
            parts.append(rows)
        } else {
            parts.append(result.status.isEmpty ? "Done" : result.status)
        }
        parts.append(time(elapsed))
        return parts.joined(separator: " · ")
    }

    /// How many rows a run of `sql` may bring back: the LIMIT it ends in
    /// when it is one statement, else the default, and never more than
    /// the maximum.
    static func rowCap(for sql: String, dialect: SQLDialect, rowLimit: Int, maxRows: Int) -> RowCap {
        let byDefault = rowLimit <= maxRows
            ? RowCap(count: rowLimit, reason: .byDefault(maxRows: maxRows))
            : RowCap(count: maxRows, reason: .maximum)
        guard let clause = exportQuery(sql, dialect: dialect).limitClause,
            let match = try! NSRegularExpression(pattern: #"(?i)\blimit\s+(\d+|all)\b"#)
                .firstMatch(in: clause, range: NSRange(location: 0, length: (clause as NSString).length))
        else { return byDefault }
        let written = (clause as NSString).substring(with: match.range(at: 1))
        // `limit all`, or a number past what an Int holds, asks for every row.
        guard let count = Int(written), count <= maxRows else { return RowCap(count: maxRows, reason: .maximum) }
        return RowCap(count: count, reason: .query)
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

    /// How long something has been waited on, in whole seconds: `12 s`, `1 min 5 s`.
    static func waited(_ elapsed: Duration) -> String {
        let seconds = Int(elapsed.components.seconds)
        if seconds < 60 { return "\(seconds) s" }
        return "\(seconds / 60) min \(seconds % 60) s"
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

    /// The names written before a dot, as in `sales.orders` or
    /// `"Sales".orders.id`, in order and once each: the schemas a query
    /// names, along with table names and aliases that qualify columns.
    /// Strings and comments are skipped. Unquoted names are lowercased,
    /// as `identifier` takes a lowercase name to need no quotes.
    static func qualifiers(in sql: String, dialect: SQLDialect) -> [String] {
        var units = Array(sql.utf16)
        for token in SQLTokenizer.tokens(in: sql, dialect: dialect) where token.kind != .quotedIdentifier && token.kind != .keyword {
            for index in token.range.location..<min(token.range.location + token.range.length, units.count) {
                units[index] = 0x20
            }
        }
        let text = Array(String(decoding: units, as: UTF16.self))
        var index = 0
        func isWordStart(_ c: Character) -> Bool { c == "_" || c.isLetter }
        func isWord(_ c: Character) -> Bool { c == "_" || c == "$" || c.isLetter || c.isNumber }
        func skipSpace() { while index < text.count, text[index].isWhitespace { index += 1 } }
        /// A name at `index`, read past; nil, and nothing read, when there is none.
        func name() -> String? {
            guard index < text.count else { return nil }
            if let quote = dialect.identifierQuotes.first(where: { $0.open == text[index] }) {
                var read = ""
                var at = index + 1
                while at < text.count {
                    if text[at] == quote.close {
                        if at + 1 < text.count, text[at + 1] == quote.close {
                            read.append(quote.close)
                            at += 2
                            continue
                        }
                        index = at + 1
                        return read
                    }
                    read.append(text[at])
                    at += 1
                }
                return nil
            }
            guard isWordStart(text[index]) else { return nil }
            let start = index
            while index < text.count, isWord(text[index]) { index += 1 }
            return String(text[start..<index]).lowercased()
        }
        var found: [String] = []
        while index < text.count {
            guard var current = name() else {
                // Inside a word that starts with a digit, or anything else: step over it.
                index += 1
                while index < text.count, isWord(text[index]), index > 0, isWord(text[index - 1]) { index += 1 }
                continue
            }
            while true {
                let before = index
                skipSpace()
                guard index < text.count, text[index] == "." else {
                    index = before
                    break
                }
                index += 1
                skipSpace()
                if !found.contains(current) { found.append(current) }
                guard let next = name() else { break }
                current = next
            }
        }
        return found
    }

    /// What opening a table from the schema tree puts in a new query tab. It
    /// names no LIMIT, so the usual row limit stops it.
    static func preview(schema: String?, table: String, in dialect: SQLDialect) -> String {
        "select * from \(qualified(table, schema: schema, in: dialect));"
    }

    /// A name with its schema before it, each quoted where it has to be.
    static func qualified(_ name: String, schema: String?, in dialect: SQLDialect) -> String {
        [schema, name].compactMap { $0 }.map { identifier($0, in: dialect) }.joined(separator: ".")
    }
}

/// The most rows one run brings back, and what set that number.
struct RowCap: Equatable {
    enum Reason: Equatable {
        /// The `database.rowLimit` setting, as the query ends in no LIMIT.
        case byDefault(maxRows: Int)
        /// The LIMIT the query ends in.
        case query
        /// The `database.maxRows` setting.
        case maximum
    }

    var count: Int
    var reason: Reason

    /// What the footer says when a result stopped at it.
    var stopped: String {
        switch reason {
        case .byDefault(let maxRows):
            "stopped at the default of \(count.formatted()); end the query in a LIMIT to see up to \(maxRows.formatted())"
        case .query:
            "stopped at the query's LIMIT of \(count.formatted())"
        case .maximum:
            "stopped at the maximum of \(count.formatted()), set in Settings, Databases"
        }
    }
}

/// A query as an export runs it: one statement, without its closing
/// semicolon, and the LIMIT and OFFSET it ends in, if any, apart.
struct ExportQuery: Equatable {
    /// The query without its closing semicolons and what follows them.
    var sql: String
    /// The query without its LIMIT and OFFSET; `sql` when it has none.
    var withoutLimit: String
    /// `limit 100 offset 20` as written, or nil.
    var limitClause: String?
    /// More than one statement: an export runs one.
    var hasSeveralStatements: Bool
}

extension QueryText {
    static func exportQuery(_ sql: String, dialect: SQLDialect) -> ExportQuery {
        let original = sql as NSString
        // Strings, comments and quoted names blanked, so what is left is the query's own words.
        var units = Array(sql.utf16)
        for token in SQLTokenizer.tokens(in: sql, dialect: dialect)
        where [.string, .comment, .quotedIdentifier].contains(token.kind) {
            for index in token.range.location..<min(NSMaxRange(token.range), units.count) { units[index] = 0x20 }
        }
        let blank = String(decoding: units, as: UTF16.self) as NSString
        // The end of the last statement: past trailing space and semicolons.
        var end = blank.length
        while end > 0 {
            let unit = blank.character(at: end - 1)
            guard unit == 0x3B || (Character(UnicodeScalar(unit) ?? " ")).isWhitespace else { break }
            end -= 1
        }
        let hasSeveral = blank.substring(to: end).contains(";")
        let body = original.substring(to: end)
        let pattern = #"(?i)(?:^|\s)((?:limit\s+(?:\d+|all)(?:\s+offset\s+\d+(?:\s+rows?)?)?|offset\s+\d+(?:\s+rows?)?(?:\s+limit\s+(?:\d+|all))?))$"#
        let regex = try! NSRegularExpression(pattern: pattern)
        guard !hasSeveral, let match = regex.firstMatch(in: blank.substring(to: end), range: NSRange(location: 0, length: end)) else {
            return ExportQuery(sql: body, withoutLimit: body, limitClause: nil, hasSeveralStatements: hasSeveral)
        }
        let clause = match.range(at: 1)
        let without = original.substring(to: clause.location).trimmingCharacters(in: .whitespacesAndNewlines)
        return ExportQuery(sql: body, withoutLimit: without, limitClause: original.substring(with: clause), hasSeveralStatements: false)
    }
}

extension QueryText {
    /// A plain file name for an export: `database-schema-table`, from the
    /// first table the query reads, letters, digits, `_` and `-` only.
    /// A schema the query names wins over the one it ran in; `results`
    /// stands in for a table when none is found.
    static func exportFileName(database: String?, schema: String?, sql: String, dialect: SQLDialect) -> String {
        let source = firstTable(in: sql, dialect: dialect)
        let parts = [database, source?.schema ?? schema, source?.table ?? "results"]
            .compactMap { $0 }
            .map { part in
                part.unicodeScalars
                    .map { CharacterSet.alphanumerics.contains($0) && $0.isASCII || $0 == "_" ? String($0) : "-" }
                    .joined()
                    .split(separator: "-", omittingEmptySubsequences: true)
                    .joined(separator: "-")
            }
            .filter { !$0.isEmpty }
        return parts.isEmpty ? "results" : parts.joined(separator: "-")
    }

    /// The schema, if written, and name of the first table after a FROM,
    /// past strings and comments, quotes taken off.
    static func firstTable(in sql: String, dialect: SQLDialect) -> (schema: String?, table: String)? {
        var units = Array(sql.utf16)
        for token in SQLTokenizer.tokens(in: sql, dialect: dialect) where [.string, .comment].contains(token.kind) {
            for index in token.range.location..<min(NSMaxRange(token.range), units.count) { units[index] = 0x20 }
        }
        let text = String(decoding: units, as: UTF16.self)
        let quotes = dialect.identifierQuotes.map { quote -> String in
            let open = NSRegularExpression.escapedPattern(for: String(quote.open))
            let close = NSRegularExpression.escapedPattern(for: String(quote.close))
            return "\(open)(?:[^\(close)]|\(close)\(close))+\(close)"
        }
        let name = "(" + (quotes + ["[A-Za-z_][A-Za-z0-9_$]*"]).joined(separator: "|") + ")"
        let pattern = "(?i)\\bfrom\\s+" + name + "(?:\\s*\\.\\s*" + name + ")?"
        guard let regex = try? NSRegularExpression(pattern: pattern),
            let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length))
        else { return nil }
        func unquoted(_ range: NSRange) -> String? {
            guard range.location != NSNotFound else { return nil }
            let raw = (text as NSString).substring(with: range)
            guard let quote = dialect.identifierQuotes.first(where: { raw.first == $0.open }) else { return raw.lowercased() }
            return String(raw.dropFirst().dropLast())
                .replacingOccurrences(of: String(quote.close) + String(quote.close), with: String(quote.close))
        }
        guard let first = unquoted(match.range(at: 1)) else { return nil }
        if let second = unquoted(match.range(at: 2)) { return (first, second) }
        return (nil, first)
    }
}
