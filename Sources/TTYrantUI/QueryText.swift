import DatabaseDriver
import Foundation

/// What the query tab works out from text alone: what to send, what to
/// say about it, and where an error points.
enum QueryText {
    /// What a run of the selection sends, or of the whole text when there is
    /// none. Nil when that is only blank. The offset is where it starts
    /// in the editor, in UTF-16 units, for pointing at an error.
    static func toRun(_ text: String, selection: NSRange) -> (sql: String, offset: Int)? {
        let whole = text as NSString
        let range = selection.length > 0 ? selection : NSRange(location: 0, length: whole.length)
        let sql = whole.substring(with: range)
        guard !sql.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return (sql, range.location)
    }

    /// What Command-Return sends when nothing is selected.
    enum AtCursor: Equatable {
        /// The offset is as in `toRun`. `range` is the statement in the
        /// editor, without the comments before it that are sent with it.
        case statement(sql: String, offset: Int, range: NSRange)
        /// The cursor is in or after a routine or a `DELIMITER`, and where its code ends
        /// cannot be told: anything sent might be a part of it, or too much.
        case unclear
        /// The dialect runs whole batches, and the statement is not all of one: without the rest it could do something else.
        case partOfBatch
    }

    /// The statement the cursor is in, or right after the semicolon of. From
    /// between statements it is one on the cursor's line, the one before the
    /// cursor first, else the last one before that line, else the first there
    /// is. Nil when there is none.
    static func atCursor(_ cursor: Int, in text: String, dialect: SQLDialect) -> AtCursor? {
        let statements = SQLScript.statements(in: text, dialect: dialect)
        let whole = text as NSString
        let line = whole.lineRange(for: NSRange(location: min(cursor, whole.length), length: 0))
        let before = statements.last { $0.range.upperBound < cursor }
        let after = statements.first { $0.range.lowerBound > cursor }
        let found: SQLScript.Statement?
        if let at = statements.first(where: { $0.range.lowerBound <= cursor && cursor <= $0.range.upperBound }) {
            found = at
        } else if let after, after.range.lowerBound < NSMaxRange(line), (before?.range.upperBound ?? 0) <= line.location {
            found = after
        } else {
            found = before ?? after
        }
        guard let found else { return nil }
        if let separator = dialect.batchSeparator,
            statements.count > 1 || hasLine(of: separator, in: text, dialect) || hasChangeBesideAnother(outerWords(in: text, dialect)) {
            return .partOfBatch
        }
        if found.isRest && !found.isOneRoutine { return .unclear }
        // `DELIMITER` is for MySQL's own client: from there on, a semicolon
        // need not end a statement.
        if statements.contains(where: { $0.start <= found.start && $0.words.first == "delimiter" }) { return .unclear }
        // With the comments before it, as some are hints to the server.
        var start = found.start
        while start < found.range.lowerBound, let unit = UnicodeScalar(whole.character(at: start)),
            CharacterSet.whitespacesAndNewlines.contains(unit) { start += 1 }
        return .statement(
            sql: whole.substring(with: NSRange(start..<found.range.upperBound)), offset: start, range: NSRange(found.range))
    }

    /// Whether a line is only `word`, with or without a number after it.
    private static func hasLine(of word: String, in text: String, _ dialect: SQLDialect) -> Bool {
        String(decoding: bareUnits(text, dialect), as: UTF16.self).split(whereSeparator: \.isNewline).contains { line in
            let words = line.split(whereSeparator: \.isWhitespace)
            return words.first?.lowercased() == word && words.count <= 2 && words.dropFirst().allSatisfy { $0.allSatisfy(\.isNumber) }
        }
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

    /// What to mark in `text` for an error of `statement`, which is all of it
    /// but for what is around it. One past the end, where something is
    /// missing, marks the last there is.
    static func mark(_ position: Int, of statement: String, in text: String) -> NSRange? {
        guard let found = text.range(of: statement) else { return nil }
        let end = statement.unicodeScalars.lastIndex { !$0.properties.isWhitespace }
            .map { statement.unicodeScalars.distance(from: statement.unicodeScalars.startIndex, to: $0) + 1 } ?? 0
        return errorRange(position: min(position, end), in: statement, offset: found.lowerBound.utf16Offset(in: text))
            .map { errorMark($0, in: text) }
    }

    /// Whether what the server said is all a result has, so that it is shown where rows would be.
    static func isOnlyMessages(_ result: QueryResult) -> Bool { result.columns.isEmpty && !result.messages.isEmpty }

    /// The line under the grid for one result, and what the server said with its rows.
    static func footer(_ result: QueryResult, cap: RowCap, elapsed: Duration) -> String {
        var parts: [String] = []
        if !result.columns.isEmpty {
            let count = result.rows.count
            var rows = "\(count.formatted()) \(count == 1 ? "row" : "rows")"
            if result.isCutShort { rows += ", " + cap.stopped }
            if result.skippedRest { rows += "; any statements after it did not run" }
            if result.mayHaveSkippedRest { rows += "; any statements after it may not have run" }
            parts.append(rows)
        } else {
            parts.append(result.status.isEmpty ? "Done" : result.status)
        }
        parts.append(time(elapsed))
        return ([parts.joined(separator: " · ")] + messageLines(isOnlyMessages(result) ? [] : result.messages, room: footerLines - 1)).joined(separator: "\n")
    }

    /// The same for an error, with what the server said besides it: the error stands where a result would show that.
    /// `shown` is which of its results the grid shows, whose messages may be there.
    static func footer(_ error: DatabaseError, in sql: String, after before: String, shown: Int? = nil) -> String {
        let text = describe(error, in: sql, after: before)
        let used = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).count
        let others = error.resultsBefore.enumerated().filter { $0.offset != shown || !isOnlyMessages($0.element) }.map(\.element)
        let said = messageLines(others.flatMap(\.messages), room: max(footerLines - used, 2))
        return ([text] + said).joined(separator: "\n")
    }

    /// The most lines under the grid.
    static let footerLines = 9

    /// What the server said, in as many lines as there is room for.
    private static func messageLines(_ messages: [ServerMessage], room most: Int) -> [String] {
        let lines = messages.flatMap { $0.text.split(whereSeparator: \.isNewline).map(String.init) }
        guard lines.count > most else { return lines }
        return lines.prefix(most - 1) + ["and \((lines.count - most + 1).formatted()) more lines"]
    }

    /// How many rows a run of `sql` may bring back: the LIMIT it ends in, or its TOP,
    /// when it is one statement, else the default, and never more than
    /// the maximum.
    static func rowCap(for sql: String, dialect: SQLDialect, rowLimit: Int, maxRows: Int) -> RowCap {
        var cap = cap(for: sql, dialect: dialect, rowLimit: rowLimit, maxRows: maxRows)
        cap.isTop = dialect.limitsWithTop
        return cap
    }

    private static func cap(for sql: String, dialect: SQLDialect, rowLimit: Int, maxRows: Int) -> RowCap {
        let byDefault = rowLimit <= maxRows
            ? RowCap(count: rowLimit, reason: .byDefault(maxRows: maxRows))
            : RowCap(count: maxRows, reason: .maximum)
        if dialect.limitsWithTop {
            let query = exportQuery(sql, dialect: dialect)
            let isOneBatch = dialect.batchSeparator.map { !hasLine(of: $0, in: query.sql, dialect) } ?? true
            guard !query.hasSeveralStatements, isOneBatch, let asked = topOrFetch(in: query.sql, dialect) else { return byDefault }
            guard let count = Int(asked), count <= maxRows else { return RowCap(count: maxRows, reason: .maximum) }
            return RowCap(count: count, reason: .query)
        }
        guard let clause = exportQuery(sql, dialect: dialect).limitClause,
            let match = try! NSRegularExpression(pattern: #"(?i)\blimit\s+(\d+|all)\b"#)
                .firstMatch(in: clause, range: NSRange(location: 0, length: (clause as NSString).length))
        else { return byDefault }
        let written = (clause as NSString).substring(with: match.range(at: 1))
        // `limit all`, or a number past what an Int holds, asks for every row.
        guard let count = Int(written), count <= maxRows else { return RowCap(count: maxRows, reason: .maximum) }
        return RowCap(count: count, reason: .query)
    }

    /// How many rows the one query in `sql` asks for with `TOP` or `FETCH NEXT`, as written; `all` for
    /// a number that is not known here: a variable, a percentage, or one `WITH TIES`. Nil when it asks for none.
    private static func topOrFetch(in sql: String, _ dialect: SQLDialect) -> String? {
        let words = outerWords(in: sql, dialect)
        guard let first = words.first, first == "select" || first == "with" else { return nil }
        // Of several queries, or the parts of a UNION, each has its own, and another statement can give rows too.
        let selects = words.indices.filter { words[$0] == "select" }
        let isOneQuery = selects.count { $0 == 0 || !["union", "all", "except", "intersect"].contains(words[$0 - 1]) } == 1
        let isAnotherFetch = words.indices.contains { words[$0] == "fetch" && !["row", "rows"].contains(words[max($0 - 1, 0)]) }
        // The end of a transaction gives no rows.
        let others = words.filter { !["commit", "rollback"].contains($0) }
        guard isOneQuery, !isAnotherFetch, !words.contains("dbcc"), !hasChangeBesideAnother(others) else { return nil }
        func number(at index: Int) -> String {
            guard words.indices.contains(index) else { return "all" }
            let written = words[index].trimmingCharacters(in: CharacterSet(charactersIn: "( "))
            return !written.isEmpty && written.allSatisfy(\.isNumber) ? written : "all"
        }
        // At the end of the query, for all of it.
        if let fetch = words.lastIndex(of: "fetch"), words.count > fetch + 4, ["next", "first"].contains(words[fetch + 1]),
            ["row", "rows"].contains(words[fetch + 3]), words[fetch + 4] == "only" { return number(at: fetch + 2) }
        guard selects.count == 1, var next = selects.first.map({ $0 + 1 }) else { return nil }
        if next < words.count, ["all", "distinct"].contains(words[next]) { next += 1 }
        guard next < words.count, words[next] == "top" else { return nil }
        let after = words.dropFirst(next + 2).prefix(3)
        return after.first == "percent" || after.starts(with: ["with", "ties"]) ? "all" : number(at: next + 1)
    }

    /// Each word outside of parentheses in lower case, and what is in a pair of them as one, `(5)`.
    /// None is from a comment, and one from a string or a quoted name is only `_`.
    private static func outerWords(in sql: String, _ dialect: SQLDialect) -> [String] {
        let bare = String(decoding: bareUnits(sql, dialect), as: UTF16.self) as NSString
        let regex = try! NSRegularExpression(pattern: #"[\w@#$.]+|[()]"#)
        var words: [String] = []
        var depth = 0
        for match in regex.matches(in: bare as String, range: NSRange(location: 0, length: bare.length)) {
            let word = bare.substring(with: match.range).lowercased()
            if word == ")" { depth = max(0, depth - 1) }
            if depth > 0 { words[words.count - 1] += word + " " } else if word != ")" { words.append(word) }
            if word == "(" { depth += 1 }
        }
        return words
    }

    /// Whether `words` are several statements and one of them can change something, which would run unseen with
    /// another. T-SQL needs no semicolon between them, and which comes first makes no difference. These words are reserved, so what is left is to know where a statement has one itself, as
    /// in `on delete cascade`. In doubt it is another statement, and one that is not known changes something.
    private static func hasChangeBesideAnother(_ words: [String]) -> Bool {
        let changing: Set = [
            "insert", "update", "delete", "merge", "drop", "truncate", "exec", "execute", "create", "alter", "grant", "deny",
            "revoke", "restore", "backup", "kill", "shutdown", "reconfigure", "bulk", "dbcc", "commit", "rollback", "save",
        ]
        let others: Set = [
            "select", "print", "set", "declare", "return", "raiserror", "goto", "waitfor", "break", "continue", "throw",
            "use", "fetch", "open", "close", "deallocate",
        ]
        let openers: Set = ["with", "if", "while"]
        func word(_ index: Int) -> String { words.indices.contains(index) ? words[index] : "" }
        func beginsTransaction(_ index: Int) -> Bool {
            word(index) == "begin" && ["tran", "transaction", "distributed"].contains(word(index + 1))
        }
        guard let first = words.first else { return false }
        // A routine or a view is all of its batch.
        if first == "create" || first == "alter", let kind = words.dropFirst().first(where: { $0 != "or" && $0 != "alter" }),
            ["procedure", "proc", "function", "trigger", "view"].contains(kind) { return false }

        /// The statement being read, and whether its own verb is still to come.
        var verb = first
        var isOpen = openers.contains(first)
        /// Whether something so far changes something. A name alone runs a procedure.
        var changes = beginsTransaction(0)
            || !(others.contains(first) || isOpen || first == "begin" || first.hasPrefix("("))
        var isLater = false
        /// Whether it is an INSERT that has not said where its rows come from, or an UPDATE without its SET.
        var needsRows = first == "insert"
        var needsSet = first == "update" && word(1) != "statistics"
        // `grant select, insert on t to someone` names them.
        let isPermission = ["grant", "deny", "revoke"].contains(first)
        let start = isPermission ? words.firstIndex { ["on", "to", "from"].contains($0) } ?? words.count : 1
        for index in words.indices.dropFirst(start) {
            let (this, before, next) = (word(index), word(index - 1), word(index + 1))
            let isDefinition = verb == "create" || verb == "alter"
            if this == "values" || needsRows && this.hasPrefix("(select ") {
                isOpen = false
                needsRows = false
            }
            // A SELECT that makes a table.
            if this == "into", verb == "select" {
                if isLater { return true }
                changes = true
            }
            let isChange = changing.contains(this) || beginsTransaction(index)
            guard isChange || others.contains(this) else { continue }
            switch this {
            // `union all`, but not an `all` that ends a statement: `nocheck constraint all`.
            case "select" where ["union", "except", "intersect"].contains(before) || before == "all" && word(index - 2) == "union" || isDefinition && before == "as": continue
            case "select" where needsRows, "exec" where needsRows, "execute" where needsRows:
                needsRows = false
                continue
            // `offset 5 rows fetch next 5 rows only`.
            case "fetch" where ["row", "rows"].contains(before): continue
            case "set" where needsSet:
                needsSet = false
                continue
            case "set" where isDefinition && ["delete", "update"].contains(before): continue
            case "set" where verb == "alter" && (next.hasPrefix("(") || word(index - 2) == "database" && word(index - 3) == "alter"): continue
            case "rollback" where verb == "alter" && before == "with": continue
            case "merge" where ["join", "union"].contains(next): continue
            // `when matched then update`, `cursor for select ... for update`, `foreign key ... on delete cascade`.
            case "update" where before == "then":
                needsSet = true
                continue
            case "insert" where before == "then" || before == "bulk", "delete" where before == "then", "update" where before == "for": continue
            case "update" where isDefinition && before == "on" && ["cascade", "no", "set"].contains(next): continue
            case "delete" where isDefinition && before == "on" && ["cascade", "no", "set"].contains(next): continue
            case "drop" where verb == "alter" && ["column", "constraint", "member"].contains(next): continue
            case "alter" where verb == "alter" && next == "column": continue
            case "execute" where before == "with" && next == "as": continue
            default: break
            }
            // What follows an `else` is a part of its `if`, which may itself come after another statement.
            let isBranch = before == "else" || before == "begin" && word(index - 2) == "else"
            if !isOpen, !isBranch || isLater {
                if isChange || changes { return true }
                isLater = true
            }
            verb = this
            isOpen = false
            changes = changes || isChange
            needsRows = this == "insert"
            needsSet = this == "update" && next != "statistics"
        }
        return false
    }

    /// The text with a space for each unit of a comment, and `_` for each of a string or a quoted name.
    private static func bareUnits(_ sql: String, _ dialect: SQLDialect) -> [UInt16] {
        var units = Array(sql.utf16)
        for token in SQLTokenizer.tokens(in: sql, dialect: dialect) where [.string, .comment, .quotedIdentifier].contains(token.kind) {
            for index in token.range.location..<min(NSMaxRange(token.range), units.count) {
                if token.kind != .comment { units[index] = 0x5F } else if ![10, 13].contains(units[index]) { units[index] = 0x20 }
            }
        }
        return units
    }

    /// The error as the user reads it, with the line and column it points at.
    /// `before` is what the editor has before `sql`, so that the line is the
    /// editor's.
    static func describe(_ error: DatabaseError, in sql: String, after before: String = "") -> String {
        var lines = [error.kind == .canceled ? "Canceled." : error.message]
        if error.kind != .canceled {
            if let detail = error.detail { lines.append("Detail: \(detail)") }
            if let hint = error.hint { lines.append("Hint: \(hint)") }
            if let position = error.position, position >= 1,
                let (line, column) = lineAndColumn(before.unicodeScalars.count + position, in: before + sql) {
                lines.append("At line \(line), column \(column).")
            }
        }
        if error.rolledBackBefore { lines.append("The statements before it in the same transaction were rolled back.") }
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
        dialect.identifier(name)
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
        qualified([schema, name], in: dialect)
    }

    /// The names there are, outermost first, each quoted where it has to be.
    static func qualified(_ names: [String?], in dialect: SQLDialect) -> String {
        names.compactMap { $0 }.map { identifier($0, in: dialect) }.joined(separator: ".")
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
    /// Whether the database has `TOP` and not `LIMIT`.
    var isTop = false

    /// What the footer says when a result stopped at it.
    var stopped: String {
        switch reason {
        case .byDefault(let maxRows):
            "stopped at the default of \(count.formatted()); \(isTop ? "use TOP" : "end the query in a LIMIT") to see up to \(maxRows.formatted())"
        case .query:
            "stopped at the query's \(isTop ? "TOP" : "LIMIT") of \(count.formatted())"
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
        // So what is left is the query's own words.
        let blank = String(decoding: bareUnits(sql, dialect), as: UTF16.self) as NSString
        // The end of the last statement: past trailing space and semicolons.
        var end = blank.length
        func trim() {
            while end > 0 {
                let unit = blank.character(at: end - 1)
                guard unit == 0x3B || (Character(UnicodeScalar(unit) ?? " ")).isWhitespace else { break }
                end -= 1
            }
        }
        trim()
        // The `GO` it ran with is not a part of it.
        while let separator = dialect.batchSeparator {
            let line = blank.lineRange(for: NSRange(location: end, length: 0)).location
            guard line > 0, blank.substring(with: NSRange(line..<end)).trimmingCharacters(in: .whitespaces).lowercased() == separator else { break }
            end = line
            trim()
        }
        // One before it, as in `;with`, ends nothing.
        var start = 0
        while start < end, let unit = UnicodeScalar(blank.character(at: start)), unit == ";" || Character(unit).isWhitespace { start += 1 }
        if !blank.substring(to: start).contains(";") { start = 0 }
        let range = NSRange(start..<max(start, end))
        let hasSeveral = blank.substring(with: range).contains(";")
        let body = original.substring(with: range)
        let pattern = #"(?i)(?:^|\s)((?:limit\s+(?:\d+|all)(?:\s+offset\s+\d+(?:\s+rows?)?)?|offset\s+\d+(?:\s+rows?)?(?:\s+limit\s+(?:\d+|all))?))$"#
        let regex = try! NSRegularExpression(pattern: pattern)
        guard !hasSeveral, let match = regex.firstMatch(in: blank as String, range: range) else {
            return ExportQuery(sql: body, withoutLimit: body, limitClause: nil, hasSeveralStatements: hasSeveral)
        }
        let clause = match.range(at: 1)
        let without = original.substring(with: NSRange(start..<clause.location)).trimmingCharacters(in: .whitespacesAndNewlines)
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
    /// past strings and comments, quotes taken off. A database or a server
    /// before the schema is left out, and in `shop..orders` there is no schema.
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
        let pattern = "(?i)\\bfrom\\s+(" + name + "(?:\\s*\\.\\s*" + name + "?){0,3})"
        guard let regex = try? NSRegularExpression(pattern: pattern),
            let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length))
        else { return nil }
        func unquoted(_ range: NSRange) -> String? {
            guard range.location != NSNotFound else { return nil }
            let raw = (text as NSString).substring(with: range)
            guard let quote = dialect.identifierQuotes.first(where: { raw.first == $0.open }) else {
                return dialect.foldsBareNames ? raw.lowercased() : raw
            }
            return String(raw.dropFirst().dropLast())
                .replacingOccurrences(of: String(quote.close) + String(quote.close), with: String(quote.close))
        }
        // Each name, and an empty one between two dots.
        var names: [String?] = [nil]
        for part in (try? NSRegularExpression(pattern: "(?i)" + name + "|\\."))?.matches(in: text, range: match.range(at: 1)) ?? [] {
            if (text as NSString).substring(with: part.range) == "." { names.append(nil) } else { names[names.count - 1] = unquoted(part.range) }
        }
        while names.count > 1, names.last == .some(nil) { names.removeLast() }
        guard let table = names.last ?? nil else { return nil }
        return (names.count > 1 ? names[names.count - 2] : nil, table)
    }
}
