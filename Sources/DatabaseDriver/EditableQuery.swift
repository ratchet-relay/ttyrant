import Foundation

/// Reads whether each row a query gives is one row of one table, which a
/// result's own description cannot tell: a table joined to itself looks there
/// like the table alone. It takes only what it knows, so a query it cannot
/// read with certainty counts as one whose rows cannot be edited.
package enum EditableQuery {
    package struct Refusal: Error, Equatable {
        /// Why, to go after `Read-only: `.
        package var reason: String
        init(_ reason: String) { self.reason = reason }
    }

    /// The table that `sql` reads, as the parts of its name without quotes:
    /// `["public", "users"]`.
    package static func table(in sql: String, dialect: SQLDialect) throws -> [String] {
        var reader = Reader(pieces: try pieces(of: sql, dialect: dialect), isTransact: dialect.batchSeparator != nil)
        return try reader.table()
    }

    private enum Piece: Equatable {
        /// Without quotes, so it may be a keyword. In lower case with `lowercased`.
        case word(String)
        case quotedName(String)
        case string
        case symbol(Character)

        var word: String? { if case .word(let word) = self { word.lowercased() } else { nil } }
        var name: String? {
            switch self {
            case .word(let name), .quotedName(let name): name
            case .string, .symbol: nil
            }
        }
    }

    private static let unreadable = Refusal("the query is not a plain SELECT from one table")
    private static let joins = Refusal("the query joins tables")
    private static let groups = Refusal("the query combines rows")

    private static func pieces(of sql: String, dialect: SQLDialect) throws -> [Piece] {
        let units = Array(sql.utf16)
        var pieces: [Piece] = []
        func scan(_ range: Range<Int>) {
            var index = range.lowerBound
            while index < range.upperBound {
                let start = index
                while index < range.upperBound, isWordUnit(units[index], dialect) { index += 1 }
                if index > start {
                    pieces.append(.word(String(decoding: units[start..<index], as: UTF16.self)))
                } else {
                    let character = UnicodeScalar(units[index]).map(Character.init) ?? "?"
                    if !character.isWhitespace { pieces.append(.symbol(character)) }
                    index += 1
                }
            }
        }
        var end = 0
        for token in SQLTokenizer.tokens(in: units, dialect: dialect)
        where [.string, .comment, .quotedIdentifier].contains(token.kind) {
            let range = token.range.location..<min(NSMaxRange(token.range), units.count)
            scan(end..<range.lowerBound)
            end = range.upperBound
            let text = String(decoding: units[range], as: UTF16.self)
            switch token.kind {
            // MySQL runs what is in it.
            case .comment: if text.hasPrefix("/*!") || text.hasPrefix("/*M!") { throw unreadable }
            case .quotedIdentifier:
                guard let quotes = dialect.identifierQuotes.first(where: { text.first == $0.open && text.last == $0.close }),
                    text.count > 2
                else { throw unreadable }
                let close = String(quotes.close)
                pieces.append(.quotedName(text.dropFirst().dropLast().replacingOccurrences(of: close + close, with: close)))
            default: pieces.append(.string)
            }
        }
        scan(end..<units.count)
        return pieces
    }

    /// `#` and `@` are parts of a name in SQL Server: `#temporary`, `@variable`.
    private static func isWordUnit(_ unit: UInt16, _ dialect: SQLDialect) -> Bool {
        (unit >= 48 && unit <= 57) || (unit >= 65 && unit <= 90) || (unit >= 97 && unit <= 122)
            || unit == 95 || unit == 36 || unit > 127 || UnicodeScalar(unit).map { dialect.nameMarks.contains(Character($0)) } == true
    }

    private struct Reader {
        let pieces: [Piece]
        /// SQL Server's: a statement can follow another with nothing between them.
        let isTransact: Bool
        var index = 0

        init(pieces: [Piece], isTransact: Bool) {
            self.pieces = pieces
            self.isTransact = isTransact
        }

        private static let joinWords: Set = [
            "join", "natural", "inner", "left", "right", "full", "cross", "straight_join", "lateral",
        ]
        /// What may come after the table and its alias.
        private static let clauses: Set = ["where", "order", "limit", "offset", "fetch", "for", "lock"]
        private static let aggregates: Set = [
            "any_value", "array_agg", "avg", "bit_and", "bit_or", "bit_xor", "bool_and", "bool_or", "count", "every",
            "group_concat", "json_agg", "json_arrayagg", "json_object_agg", "json_objectagg", "jsonb_agg",
            "jsonb_object_agg", "max", "min", "std", "stddev", "stddev_pop", "stddev_samp", "string_agg", "sum",
            "var_pop", "var_samp", "variance", "xmlagg", "approx_count_distinct", "checksum_agg", "count_big", "stdev", "stdevp", "varp",
        ]
        /// What starts another statement in SQL Server. All but `receive` and `throw` are reserved there.
        private static let starting: Set = [
            "alter", "backup", "begin", "bulk", "checkpoint", "close", "commit", "create", "dbcc", "deallocate", "declare", "delete", "deny",
            "drop", "exec", "execute", "goto", "grant", "if", "insert", "kill", "merge", "open", "print", "raiserror", "readtext", "receive",
            "reconfigure", "restore", "return", "revert", "revoke", "rollback", "save", "select", "set", "setuser", "shutdown", "throw",
            "truncate", "update", "updatetext", "use", "waitfor", "while", "writetext",
        ]
        /// Those of PostgreSQL that give a row several times over. There are
        /// others, the user's own among them: `RowSyntax.script` refuses to
        /// change one row twice.
        private static let repeating: Set = [
            "unnest", "generate_series", "generate_subscripts", "regexp_matches", "regexp_split_to_table", "string_to_table",
            "json_array_elements", "json_array_elements_text", "jsonb_array_elements", "jsonb_array_elements_text", "json_each",
            "json_each_text", "jsonb_each", "jsonb_each_text", "json_object_keys", "jsonb_object_keys", "jsonb_path_query",
        ]

        private var next: Piece? { pieces.indices.contains(index) ? pieces[index] : nil }

        /// Whether the word here is a name whatever it says, as in `t.group` and `as group`.
        private func isName(at place: Int) -> Bool {
            guard place > 0 else { return false }
            return pieces[place - 1] == .symbol(".") || pieces[place - 1].word == "as"
        }

        /// Whether another statement of SQL Server's starts here.
        private func startsAnother(at place: Int) -> Bool {
            guard isTransact, pieces.indices.contains(place), let word = pieces[place].word, !isName(at: place) else { return false }
            let after = pieces.indices.contains(place + 1) ? pieces[place + 1].word : nil
            switch word {
            case "enable", "disable": return after == "trigger"
            // `FETCH NEXT 5 ROWS` is the query's own. That of a cursor has a `FROM`, or only its name.
            case "fetch": return after != "next" && after != "first"
            case "from": return !(pieces[place - 1].word == "distinct" && isComparison(at: place - 1))
            default: return Self.starting.contains(word)
            }
        }

        mutating func table() throws -> [String] {
            guard next?.word == "select" else {
                throw next?.word == "with" ? Refusal("the query starts with WITH") : unreadable
            }
            index += 1
            try readSelectList()
            // It stopped at `from`.
            index += 1
            if next?.word == "only" { index += 1 }
            if next == .symbol("(") { throw Refusal("the query reads from another query") }
            if let word = next?.word, Self.joinWords.contains(word) { throw joins }
            var name: [String] = []
            while let part = next?.name {
                name.append(part)
                index += 1
                guard next == .symbol(".") else { break }
                index += 1
                // `sales..orders`: in the user's own schema there.
                if isTransact, name.count == 1, next == .symbol(".") {
                    name.append("")
                    index += 1
                }
            }
            guard !name.isEmpty, name.count <= 3, pieces[index - 1] != .symbol(".") else { throw unreadable }
            if isTransact, let last = name.last {
                if last.hasPrefix("#") { throw Refusal("“\(last)” is a temporary table") }
                if last.hasPrefix("@") { throw Refusal("“\(last)” is a variable") }
            }
            if next == .symbol("(") { throw Refusal("the query reads from a function") }
            if next == .symbol("*") { index += 1 }
            try readAfterTable()
            try readClauses()
            return name
        }

        /// Up to the `from` of the query itself.
        private mutating func readSelectList() throws {
            /// For each open parenthesis, whether a query of its own is in it.
            var open: [Bool] = []
            while let piece = next {
                let isInQuery = open.contains(true)
                if piece == .symbol("(") {
                    open.append(pieces.indices.contains(index + 1) && ["select", "with", "values"].contains(pieces[index + 1].word))
                } else if piece == .symbol(")") {
                    guard open.popLast() != nil else { throw unreadable }
                } else if piece == .symbol(";") {
                    throw unreadable
                } else if let word = piece.word, !isName(at: index), !isInQuery {
                    let before = index > 0 ? pieces[index - 1].word : nil
                    let after = pieces.indices.contains(index + 1) ? pieces[index + 1] : nil
                    if Self.aggregates.contains(word), after == .symbol("(") { throw groups }
                    if Self.repeating.contains(word), after == .symbol("(") {
                        throw Refusal("the query can show a row more than once")
                    }
                    if open.isEmpty {
                        if word != "from", startsAnother(at: index) { throw unreadable }
                        switch word {
                        // `a is distinct from b` compares.
                        case "distinct" where before != "is" && before != "not", "distinctrow": throw groups
                        case "from" where before != "distinct" || !isComparison(at: index - 1): return
                        case "over": throw Refusal("the query uses a window function")
                        case "union", "intersect", "except", "minus": throw groups
                        case "into", "sql_calc_found_rows": throw unreadable
                        default: break
                        }
                    }
                }
                index += 1
            }
            throw unreadable
        }

        /// Whether the `distinct` here is that of `is distinct from`.
        private func isComparison(at place: Int) -> Bool {
            place > 0 && ["is", "not"].contains(pieces[place - 1].word)
        }

        /// An alias, and what MySQL and PostgreSQL let stand there: index
        /// hints, partitions and a sample.
        private mutating func readAfterTable() throws {
            var hasAlias = false
            while let piece = next {
                if piece == .symbol(",") { throw joins }
                if piece == .symbol(";") { return }
                guard let name = piece.name else { throw unreadable }
                if let word = piece.word {
                    if Self.joinWords.contains(word) { throw joins }
                    if isTransact {
                        let after = pieces.indices.contains(index + 1) ? pieces[index + 1] : nil
                        if startsAnother(at: index) { throw unreadable }
                        if word == "for", after?.word == "system_time" { throw Refusal("the query reads the table's history") }
                        if word == "outer", after?.word == "apply" { throw joins }
                        if word == "option", after == .symbol("(") { return }
                        if word == "with", after == .symbol("(") {
                            index += 1
                            try skipParentheses()
                            continue
                        }
                    }
                    if Self.clauses.contains(word) || Self.combining(word) { return }
                    if ["use", "force", "ignore", "partition", "tablesample"].contains(word) {
                        while next?.word != nil { index += 1 }
                        guard next == .symbol("(") else { throw unreadable }
                        try skipParentheses()
                        continue
                    }
                    if word == "as" {
                        index += 1
                        guard next?.name != nil else { throw unreadable }
                    }
                }
                guard !hasAlias, !name.isEmpty else { throw unreadable }
                hasAlias = true
                index += 1
            }
        }

        private static func combining(_ word: String) -> Bool {
            ["group", "having", "window", "union", "intersect", "except", "minus", "into"].contains(word)
        }

        private mutating func skipParentheses() throws {
            var depth = 0
            repeat {
                if next == .symbol("(") { depth += 1 }
                if next == .symbol(")") { depth -= 1 }
                guard next != nil else { throw unreadable }
                index += 1
            } while depth > 0
        }

        /// From `where` on, where nothing may combine rows after all.
        private mutating func readClauses() throws {
            while let piece = next {
                if piece == .symbol("(") {
                    try skipParentheses()
                    continue
                }
                if piece == .symbol(")") { throw unreadable }
                if piece == .symbol(";") {
                    guard pieces[index...].allSatisfy({ $0 == .symbol(";") }) else { throw unreadable }
                    return
                }
                if let word = piece.word, !isName(at: index), Self.combining(word) {
                    throw word == "into" ? unreadable : groups
                }
                if startsAnother(at: index) { throw unreadable }
                index += 1
            }
        }
    }
}
