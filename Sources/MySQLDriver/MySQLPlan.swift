import DatabaseDriver
import Foundation

/// Table sizes and query plans, on a connection held to looking.
extension MySQLConnection {
    /// Not on MariaDB. It does not mark a quote inside a value in a plan, so
    /// a row could pass for a part of one, and it runs functions while it only
    /// prepares a statement.
    func restrict(to limits: ReadLimits) async throws {
        try await onQueue {
            guard !self.isMariaDB else { throw Self.ownError("Plans and table sizes are not available for MariaDB.") }
            self.limits = limits
            do { try self.setLimits(limits) } catch {
                self.limits = nil
                throw error
            }
        }
    }

    /// `run` and its like are not for a connection held to looking.
    func checkMayRun() throws {
        guard limits != nil else { return }
        throw Self.ownError("This connection only reads table sizes and plans.")
    }

    private func checkIsRestricted() throws {
        guard limits == nil else { return }
        throw Self.ownError("Table sizes and plans are read on a connection of their own.")
    }

    static func ownError(_ message: String, code: String? = nil) -> DatabaseError {
        var error = DatabaseError(kind: .query, message: message, code: code)
        error.isMessageFreeOfValues = true
        return error
    }

    /// These last for the session, as there is no setting for one transaction.
    private func setLimits(_ limits: ReadLimits) throws {
        // MariaDB has no `max_execution_time`, so one that is not known for
        // what it is fails here.
        _ = try runBlocking(
            """
            SET SESSION max_execution_time = \(limits.seconds * 1000), SESSION lock_wait_timeout = \(limits.lockSeconds),
                SESSION innodb_lock_wait_timeout = \(limits.lockSeconds), SESSION sql_notes = 1
            """, rowLimit: 0)
        _ = try runBlocking("SET SESSION TRANSACTION READ ONLY", rowLimit: 0)
        // MySQL gives sizes as they were up to a day ago, and has two ways to
        // write a plan. Versions without these settings have neither.
        for setting in ["information_schema_stats_expiry = 0", "explain_json_format_version = 1"] {
            do { _ = try runBlocking("SET SESSION \(setting)", rowLimit: 0) } catch let error as DatabaseError where error.kind == .query {}
        }
    }

    /// Sets the limits anew, as a function that planning ran can have changed
    /// them, and says which of them it was that ended something.
    func withinLimits<T>(_ body: () throws -> T) throws -> T {
        guard let limits else { return try body() }
        func time(_ seconds: Int) -> String { "\(seconds) \(seconds == 1 ? "second" : "seconds")" }
        try setLimits(limits)
        do { return try body() } catch let error as DatabaseError where error.kind == .query {
            switch error.code {
            case "3024": throw Self.ownError("It was stopped after \(time(limits.seconds)).", code: error.code)
            case "1205":
                throw Self.ownError("The table is locked. It was given up after \(time(limits.lockSeconds)).", code: error.code)
            case "1792":
                throw Self.ownError("Planning this would change the database, by itself or in a function it calls.", code: error.code)
            default: throw error
            }
        }
    }

    // MARK: Statistics

    func statistics(of table: CatalogObject) async throws -> TableStatistics {
        try await reading {
            try self.checkIsRestricted()
            let schema = table.schema.map(Self.literal) ?? "DATABASE()"
            let found = try self.records(
                """
                SELECT TABLE_ROWS, DATA_LENGTH + INDEX_LENGTH AS BYTES FROM information_schema.TABLES
                WHERE TABLE_SCHEMA = \(schema) AND TABLE_NAME = \(Self.literal(table.name))
                """)
            guard let record = found.first else { throw Self.missing(table) }
            // A view has neither.
            return TableStatistics(rowCount: record["TABLE_ROWS"].flatMap(Int.init), bytes: record["BYTES"].flatMap(Int.init))
        }
    }

    /// A text that is compared with a number is read as one, row by row, and
    /// no index serves that. A long text can only have a part of it indexed:
    /// how long depends on how the table stores its rows, and on the size of a page.
    /// Without a histogram, the server guesses how many rows have a value.
    func indexStatement(for condition: QueryPlan.Step.Condition, on table: CatalogObject) async throws -> PlanAdvice.Index? {
        try await reading {
            try self.checkIsRestricted()
            let numbers = "'tinyint', 'smallint', 'mediumint', 'int', 'bigint', 'decimal', 'float', 'double', 'year'"
            let times = "'date', 'datetime', 'timestamp', 'time'"
            let types =
                switch condition.comparison {
                case .number: numbers
                case .itself: times
                case .text: "'char', 'varchar', 'enum', " + times
                }
            let found = try self.records(
                """
                SELECT c.TABLE_SCHEMA AS PLACE, c.COLUMN_NAME AS NAME
                FROM information_schema.COLUMNS c JOIN information_schema.TABLES t USING (TABLE_SCHEMA, TABLE_NAME)
                WHERE c.TABLE_SCHEMA = \(table.schema.map(Self.literal) ?? "DATABASE()") AND c.TABLE_NAME = \(Self.literal(table.name))
                  AND c.COLUMN_NAME = \(Self.literal(condition.column)) AND t.TABLE_TYPE = 'BASE TABLE' AND t.ENGINE = 'InnoDB'
                  AND c.TABLE_SCHEMA NOT IN ('mysql', 'sys') AND c.DATA_TYPE IN (\(types))
                  AND COALESCE(c.CHARACTER_OCTET_LENGTH, 0)
                      <= \(Self.mostIndexedBytes)
                """)
            guard let record = found.first, let column = record["NAME"] else { return nil }
            // Version 5.7 has no histograms, and no such table.
            let histograms = try? self.records(
                """
                SELECT COLUMN_NAME FROM information_schema.COLUMN_STATISTICS
                WHERE SCHEMA_NAME = \(Self.literal(record["PLACE"] ?? "")) AND TABLE_NAME = \(Self.literal(table.name))
                  AND COLUMN_NAME = \(Self.literal(column))
                """)
            return .init(
                sql: try self.newIndex(on: table, in: record["PLACE"] ?? "", named: column, of: Self.quoted(column)),
                isGuess: histograms?.isEmpty != false)
        }
    }

    /// How long a value in an index can be, by how the table `t` stores its rows and the size of a page.
    private static let mostIndexedBytes = "IF(t.ROW_FORMAT IN ('Dynamic', 'Compressed'), LEAST(3072, @@innodb_page_size * 3 DIV 16), 767)"

    /// The statement for an index with a name that is free.
    private func newIndex(on table: CatalogObject, in schema: String, named column: String, of part: String) throws -> String {
        let place = table.schema.map { Self.quoted($0) + "." } ?? ""
        let inTable = "TABLE_SCHEMA = \(Self.literal(schema)) AND TABLE_NAME = \(Self.literal(table.name))"
        let taken = Set(
            try records("SELECT DISTINCT INDEX_NAME FROM information_schema.STATISTICS WHERE \(inTable)")
                .compactMap { $0["INDEX_NAME"]?.lowercased() })
        // A name has 64 characters at most.
        let start = String("\(table.name)_\(column)".prefix(56)) + "_idx"
        var name = start, number = 2
        while taken.contains(name.lowercased()) {
            name = "\(start)\(number)"
            number += 1
        }
        return "CREATE INDEX \(Self.quoted(name)) ON \(place)\(Self.quoted(table.name)) (\(part));"
    }

    /// The server has no idea how many rows such a condition keeps, and says
    /// all of them. What it does know is how many values the column's index
    /// has: with few, no index on them helps. Of the days of a time it knows
    /// nothing. A text without regard to case needs no `lower`, and one that
    /// is compared with a number is read as one, row by row.
    func unusedIndex(for condition: QueryPlan.Step.Condition, on table: CatalogObject) async throws -> PlanAdvice.UnusedIndex? {
        let isReadAsNumber = condition.wrapper == nil && condition.comparison == .number
        guard condition.wrapper != nil || isReadAsNumber else { return nil }
        let integers = "'tinyint', 'smallint', 'mediumint', 'int', 'bigint'"
        let types =
            switch condition.wrapper {
            case .lower, .upper, .trim, nil: "'char', 'varchar'"
            case .day: "'datetime', 'timestamp'"
            case .cast: integers
            // An integer compared with a text, or a text with a number, is converted without the `coalesce`.
            case .fallback: condition.comparison == .number ? integers : "'char', 'varchar'"
            }
        return try await reading {
            try self.checkIsRestricted()
            let found = try self.records(
                """
                SELECT c.TABLE_SCHEMA AS PLACE, c.COLUMN_NAME AS NAME, c.COLLATION_NAME AS COLLATED, c.CHARACTER_MAXIMUM_LENGTH AS LENGTH, c.CHARACTER_SET_NAME AS LETTERS,
                       COALESCE(c.CHARACTER_OCTET_LENGTH, 0) AS BYTES,
                       \(Self.mostIndexedBytes) AS MOST_BYTES,
                       (SELECT COUNT(*) FROM information_schema.COLUMNS e WHERE e.TABLE_SCHEMA = 'information_schema'
                            AND e.TABLE_NAME = 'STATISTICS' AND e.COLUMN_NAME = 'EXPRESSION') AS EXPRESSIONS
                FROM information_schema.COLUMNS c JOIN information_schema.TABLES t USING (TABLE_SCHEMA, TABLE_NAME)
                WHERE c.TABLE_SCHEMA = \(table.schema.map(Self.literal) ?? "DATABASE()") AND c.TABLE_NAME = \(Self.literal(table.name))
                  AND c.COLUMN_NAME = \(Self.literal(condition.column)) AND t.TABLE_TYPE = 'BASE TABLE' AND t.ENGINE = 'InnoDB'
                  AND c.TABLE_SCHEMA NOT IN ('mysql', 'sys') AND c.DATA_TYPE IN (\(types))
                  \(condition.wrapper == .cast ? "AND c.COLUMN_TYPE NOT LIKE '%zerofill%'" : "")
                  AND (SELECT MAX(s.CARDINALITY) FROM information_schema.STATISTICS s
                       WHERE s.TABLE_SCHEMA = c.TABLE_SCHEMA AND s.TABLE_NAME = c.TABLE_NAME AND s.COLUMN_NAME = c.COLUMN_NAME
                         AND s.SEQ_IN_INDEX = 1 AND s.INDEX_TYPE = 'BTREE') >= \(Int((1 / PlanAdvice.mostKept).rounded()))
                """)
            guard let record = found.first, let column = record["NAME"] else { return nil }
            let ignoresCase = MySQLPlan.ignoresCase(record["COLLATED"] ?? "")
            func index(_ function: String, _ other: String) throws -> PlanAdvice.UnusedIndex? {
                // Since version 8.0.13. What a function gives of a longer text is a `TEXT`, which cannot be in an index.
                // In some character sets a letter can take more bytes in the other case, and half of that is the most.
                let grows = ["gb18030", "ujis", "eucjpms"].contains(record["LETTERS"] ?? "")
                let times = grows && function != "trim" ? 2 : 1
                guard record["EXPRESSIONS"] == "1", let length = record["LENGTH"].flatMap(Int.init), length * times <= 512,
                    let bytes = record["BYTES"].flatMap(Int.init), let most = record["MOST_BYTES"].flatMap(Int.init), bytes * times <= most else { return nil }
                return .init(
                    subject: "\(function)(\(column))",
                    remedy: "An index on \(function)(\(column)) may help, but makes writes to the table slower. \(other)",
                    sql: try self.newIndex(on: table, in: record["PLACE"] ?? "", named: column, of: "(\(function)(\(Self.quoted(column))))"),
                    isGuess: true)
            }
            switch condition.wrapper {
            case .lower, .upper:
                let function = condition.wrapper == .lower ? "lower" : "upper"
                guard ignoresCase else {
                    return try index(function, "If all values are in \(function) case already, compare \(column) itself instead.")
                }
                return .init(
                    subject: "\(function)(\(column))",
                    remedy: "Compare \(column) itself instead: its collation ignores case already.", isGuess: true)
            case .trim: return try index("trim", "If no value has spaces around it, compare \(column) itself instead.")
            case .day: return .init(subject: "the date of \(column)", remedy: PlanAdvice.dayRemedy(column), isGuess: true)
            case .fallback: return .init(subject: "coalesce(\(column), …)", remedy: PlanAdvice.fallbackRemedy(column), isGuess: true)
            case .cast:
                return .init(
                    subject: "\(column) converted to text", remedy: "Compare \(column) itself with a number instead.", isGuess: true)
            case nil:
                return .init(
                    subject: "\(column) converted to a number, as it is compared with one",
                    remedy: "Write the value as text instead, in quotes. That finds only the values written the same way: '5' does not match '05'.",
                    isGuess: true)
            }
        }
    }

    // MARK: The list of tables

    /// The schema is the database here, so there is none to name.
    func tables(inSchema schema: String?) async throws -> TableList {
        try await reading {
            try self.checkIsRestricted()
            let schema = schema.map(Self.literal) ?? "DATABASE()"
            let columns: [(column: TableList.Column, field: String)] = [
                (.init("Engine"), "ENGINE"), (.init("Rows", .estimate), "TABLE_ROWS"),
                (.init("Data size", .bytes), "DATA_LENGTH"), (.init("Index size", .bytes), "INDEX_LENGTH"),
                (.init("Free space", .bytes), "DATA_FREE"), (.init("Collation"), "TABLE_COLLATION"),
                (.init("Next auto-increment", .number), "AUTO_INCREMENT"), (.init("Created"), "CREATE_TIME"),
            ]
            // Views as the tree tells them: the server's own say `SYSTEM VIEW`.
            let found = try self.records(
                """
                SELECT TABLE_NAME, \(columns.map(\.field).joined(separator: ", ")) FROM information_schema.TABLES
                WHERE TABLE_SCHEMA = \(schema) AND TABLE_TYPE NOT LIKE '%VIEW' ORDER BY TABLE_NAME
                """)
            return TableList(
                columns: columns.map(\.column),
                rows: found.compactMap { record in
                    record["TABLE_NAME"].map { name in
                        .init(table: CatalogObject(kind: .table, name: name), values: columns.map { record[$0.field] })
                    }
                })
        }
    }

    // MARK: Plans

    func plan(_ sql: String, values: [SampleValue]) async throws -> QueryPlan {
        try await reading {
            try self.checkIsRestricted()
            return try self.planBlocking(sql, values)
        }
    }

    /// `PREPARE` takes one statement only. That it is a query is checked
    /// here: `EXPLAIN` can also be asked for another session's statement.
    private func planBlocking(_ sql: String, _ values: [SampleValue]) throws -> QueryPlan {
        let dialect = Self.dialect(of: try open())
        let statement = try MySQLPlan.query(in: sql, dialect: dialect)
        let literals = try values.map { value in
            switch value {
            case .null: "NULL"
            case .number(let number):
                if number.wholeMatch(of: /[+-]?([0-9]+(\.[0-9]*)?|\.[0-9]+)([eE][+-]?[0-9]+)?/) != nil { number } else {
                    throw Self.ownError("A sample value given as a number is not one.")
                }
            case .text(let text): Self.literal(text)
            }
        }
        _ = try runBlocking("START TRANSACTION READ ONLY", rowLimit: 0)
        defer {
            _ = try? runBlocking("ROLLBACK", rowLimit: 0, isCleanup: true)
            _ = try? runBlocking("DEALLOCATE PREPARE ttyrant_plan", rowLimit: 0, isCleanup: true)
        }
        for (place, literal) in literals.enumerated() {
            _ = try runBlocking("SET @ttyrant_value_\(place) = \(literal)", rowLimit: 0)
        }
        do {
            _ = try runBlocking("SET @ttyrant_plan = \(Self.literal("EXPLAIN FORMAT=JSON " + statement.text))", rowLimit: 0)
            _ = try runBlocking("PREPARE ttyrant_plan FROM @ttyrant_plan", rowLimit: 0)
        } catch var error as DatabaseError {
            error.position = Self.position(of: error.message, in: statement.text, dialect: dialect).map { $0 + statement.offset }
            if !error.isMessageFreeOfValues { MySQLPlan.describe(&error, in: sql) }
            throw error
        }
        let using = literals.isEmpty ? "" : " USING " + literals.indices.map { "@ttyrant_value_\($0)" }.joined(separator: ", ")
        let text: String?
        do {
            text = try runBlocking("EXECUTE ttyrant_plan\(using)", rowLimit: .max).first?.rows.first?.first ?? nil
        } catch let error as DatabaseError where error.code == "1210" {
            throw Self.ownError("Each parameter of the statement needs a sample value, and there can be no others.", code: "1210")
        }
        // What the server made of the statement comes as a note on its plan.
        let notes = (try? runBlocking("SHOW WARNINGS", rowLimit: .max).first?.rows) ?? []
        let rewritten = notes.first { $0.count > 2 && $0[1] == "1003" }?[2]
        let names = MySQLTableNames(in: statement.text, dialect: dialect)
        let steps = MySQLPlan.leavingOutStopped(
            try MySQLPlan.steps(fromJSON: text ?? "", names: names, selects: rewritten.map(MySQLSelects.init)), stop: names.stop)
        return QueryPlan(steps: steps, dependsOnValues: !values.isEmpty)
    }
}

/// Reads what `EXPLAIN FORMAT=JSON` says, in the first version of it. That nests
/// objects in ways that differ by query and by version of the server, so an object of a kind not known here is a step named after it.
enum MySQLPlan {
    static let changesRefusal =
        "MySQL plans a change only where it could be made. Plan a SELECT with the same tables and conditions instead."

    /// What is wrong with a statement that the server could not prepare. Not
    /// in the server's words: a function chooses its own message and code, and
    /// no server says whether one ran. None was seen to on MySQL 8.0 to 9.
    static func describe(_ error: inout DatabaseError, in sql: String) {
        let problem: String? =
            switch error.code {
            case "1064": "It has a syntax error"
            case "1146", "1051": "There is no such table"
            case "1049": "There is no such database"
            case "1054": "There is no such column"
            case "1305": "There is no such function"
            case "1044", "1142", "1143", "1370": "This user has no right to something it reads"
            case "1046": "No database is chosen"
            case "1052": "More than one table has this column"
            case "1055": "A column is neither grouped nor aggregated"
            case "1066": "Two tables have the same name here"
            case "1222": "The queries of a union have different numbers of columns"
            default: nil
            }
        guard let problem else { return }
        // `Table 'shop.orders' doesn't exist`, `FUNCTION shop.f does not exist`.
        let isNamed = ["1146", "1051", "1049", "1054", "1305", "1052", "1066"].contains(error.code)
        let named = isNamed ? error.message.firstMatch(of: /(?:'|FUNCTION )([^' ]+)/)?.output.1 : nil
        error.setMessageForReview(problem, in: sql, name: named?.split(separator: ".").last.map(String.init))
    }

    static func query(in sql: String, dialect: SQLDialect) throws -> SQLScript.Statement {
        // The server starts a comment at `--` before any of these.
        guard !sql.unicodeScalars.contains(where: { ($0.value < 0x20 && !(0x09...0x0D).contains($0.value)) || $0.value == 0x7F })
        else { throw MySQLConnection.ownError("A statement with control characters in it is not planned.") }
        // A hint goes before what the session has set.
        guard sql.firstMatch(of: /(?is)\/\*\+(?:(?!\*\/).)*(?:max_execution_time|set_var)/) == nil else {
            throw MySQLConnection.ownError("A statement with a hint that sets a time limit or a variable is not planned.")
        }
        // Code in a `/*! ... */` is run.
        let units = Array(sql.utf16)
        for token in SQLTokenizer.tokens(in: units, dialect: dialect) where token.kind == .comment {
            let comment = units[token.range.location..<min(NSMaxRange(token.range), units.count)]
            if comment.starts(with: "/*!".utf16) {
                throw MySQLConnection.ownError("A statement with code in a comment is not planned.")
            }
        }
        let statements = SQLScript.statements(in: sql, dialect: dialect)
        guard let statement = statements.first, statements.count == 1, !statement.isRest else {
            throw MySQLConnection.ownError("One statement can be planned at a time.")
        }
        switch statement.words.first {
        case "select", "with", "table", "values": return statement
        case "insert", "update", "delete", "replace": throw MySQLConnection.ownError(changesRefusal)
        default: throw MySQLConnection.ownError("Only a query has a plan.")
        }
    }

    static func steps(fromJSON text: String, names: MySQLTableNames, selects: MySQLSelects? = nil) throws -> [QueryPlan.Step] {
        guard let block = PlanJSON(text)?.object?["query_block"]?.object else {
            throw MySQLConnection.ownError("The server's plan could not be read.")
        }
        var names = names
        names.keepOwnNames(in: tableNames(in: .object(block)))
        return Reader(names: names, selects: selects).parts(of: "query_block", .object(block), Reader.Around(conditions: conditions(in: .object(block)))).all
    }

    /// The steps without the conditions of those that may not read all of
    /// their table, and without the counts made for the rows of such a one, which a plan does not show. Under a limit, a sort and a
    /// temporary table are made of all the rows, and what else there is stops with it.
    static func leavingOutStopped(_ steps: [QueryPlan.Step], stop: MySQLTableNames.Stop) -> [QueryPlan.Step] {
        /// Which of the tables inside a step are read whole.
        enum Whole { case none, first, all }
        func checked(_ step: QueryPlan.Step, _ whole: Whole, isForAllRows: Bool = false) -> QueryPlan.Step {
            var step = step
            let isReadWhole = whole != .none
            if stop == .atAMatch || (stop == .atALimit && !isReadWhole) { step.conditions = [] }
            if stop == .atAMatch || (stop == .atALimit && !isForAllRows) { step.testedCount = nil }
            func uses(_ label: String) -> Bool { step.details.contains { $0.label == label && $0.value == "yes" } }
            // Without a temporary table it sorts the first table of a join, and then joins the others row by row.
            let inside: Whole = whole == .all || uses("using temporary table") ? .all : uses("using filesort") ? .first : whole
            // What is in a table's step is another query.
            let passesOn = [.join, .sort, .aggregate].contains(step.role)
            // Those of a table that the server makes of a subquery can be for the rows of that subquery.
            let isForAllRows = !passesOn && isReadWhole && step.table != nil
            step.steps = step.steps.enumerated().map { place, each in
                let isLeftOut = !passesOn || (step.role == .join && inside == .first && place > 0)
                return checked(each, isLeftOut ? .none : inside, isForAllRows: isForAllRows)
            }
            return step
        }
        return steps.map { checked($0, .none) }
    }

    /// The column in "(`shop`.`o`.`id` = 5)", or in two such with `and` between them.
    static func column(in condition: String) -> (name: String, as: QueryPlan.Step.Condition.Comparison, isRange: Bool)? {
        let pattern =
            /\((?:`(?:[^`]|``)+`\.){0,2}`(?<name>(?:[^`]|``)+)` (?<sign>=|<=|>=|<|>) (?:(?<number>-?[0-9.]+(?:e[+-]?[0-9]+)?)|(?<time>DATE|TIME|TIMESTAMP)?'(?:[^'\\]|\\.|'')*')\)/
        return QueryPlan.Step.Condition.column(in: condition, and: " and ") { text in
            guard let match = text.prefixMatch(of: pattern) else { return nil }
            let kind: QueryPlan.Step.Condition.Comparison = match.number != nil ? .number : match.time != nil ? .itself : .text
            return (match.name.replacingOccurrences(of: "``", with: "`"), kind, match.sign != "=", match.range.upperBound)
        }
    }

    /// Whether a collation takes each letter for the same as what `lower` and
    /// `upper` make of it. Not all that end in `_ci` do: the Turkish one tells `I`
    /// from `i`, and many of the older character sets tell Greek, Cyrillic or accented letters
    /// apart. These were tried on MySQL 8.4, and differ on rare letters only, such as `ı`.
    static func ignoresCase(_ collation: String) -> Bool {
        collation.wholeMatch(of: /(?:utf8mb4|utf8mb3|utf8|latin1|ascii)_.*ci/) != nil
            && !collation.contains("_tr_0900_") && !collation.hasSuffix("_tolower_ci")
    }

    /// The column in "(lower(`shop`.`o`.`name`) = 'x')", or in another
    /// expression on one column alone that something better can be said for.
    /// Only where it is compared with one value by `=`, and not for a text
    /// compared with a number or a date: that is read as one row by row, by any index.
    static func wrappedColumn(in condition: String) -> (name: String, as: QueryPlan.Step.Condition.Comparison, wrapper: QueryPlan.Step.Condition.Wrapper)? {
        let pattern =
            /\((?:(?<call>lower|upper|trim|cast|coalesce|ifnull)\((?:`(?:[^`]|``)+`\.){0,2}`(?<name>(?:[^`]|``)+)`(?<rest> as date| as char charset [a-z0-9_]+|,(?<other>-?[0-9]+|'(?:[^'\\]|\\.|'')*'))?\)) = (?<value>-?[0-9]+|(?:DATE)?'(?:[^'\\]|\\.|'')*')\)/
        guard let match = condition.wholeMatch(of: pattern) else { return nil }
        let wrapper: QueryPlan.Step.Condition.Wrapper, isText = match.value.hasSuffix("'")
        switch (match.call, match.rest) {
        case ("lower", nil) where match.value.hasPrefix("'"): wrapper = .lower
        case ("upper", nil) where match.value.hasPrefix("'"): wrapper = .upper
        case ("trim", nil) where match.value.hasPrefix("'"): wrapper = .trim
        // No day is the same as a time of day.
        case ("cast", " as date") where match.value.wholeMatch(of: /(?:DATE)?'[0-9]{4}-[0-9]{1,2}-[0-9]{1,2}'/) != nil: wrapper = .day
        // A text that is no number would be 0 for the column itself.
        case ("cast", let rest?) where rest.hasPrefix(" as char") && !rest.hasSuffix(" binary") && match.value.wholeMatch(of: /'?(?:0|-?[1-9][0-9]*)'?/) != nil:
            wrapper = .cast
        case ("coalesce", _), ("ifnull", _):
            guard let other = match.other, QueryPlan.Step.Condition.areDifferent(String(other), String(match.value)) else { return nil }
            wrapper = .fallback
        default: return nil
        }
        return (match.name.replacingOccurrences(of: "``", with: "`"), isText ? .text : .number, wrapper)
    }

    private static func tableNames(in value: PlanJSON) -> [String] {
        switch value {
        case .array(let list): list.flatMap(tableNames)
        case .object(let node):
            node.members.flatMap { member in
                (member.key == "table" ? [member.value.object].compactMap { $0.flatMap { isDerived($0) ? nil : $0["table_name"]?.string } } : [])
                    + tableNames(in: member.value)
            }
        default: []
        }
    }

    /// What the tables in an object are filtered by, without those of subqueries that run for their rows.
    private static func conditions(in value: PlanJSON) -> [String] {
        switch value {
        case .array(let list): list.flatMap(conditions)
        case .object(let node):
            node.members.filter { !$0.key.contains("subqueries") }.flatMap { member in
                member.key.hasSuffix("condition") ? [member.value.string ?? ""] : conditions(in: member.value)
            }
        default: []
        }
    }

    /// The numbers of the `SELECT`s in an object.
    private static func selects(in value: PlanJSON) -> [Int] {
        switch value {
        case .array(let list): list.flatMap(selects)
        case .object(let node): node.members.flatMap { $0.key == "select_id" ? [$0.value.double].compactMap { $0.map { Int($0) } } : selects(in: $0.value) }
        default: []
        }
    }

    /// Of a query, or of reading one table however often.
    private static func cost(of node: PlanJSON.Object) -> Double? {
        guard let info = node["cost_info"]?.object else { return nil }
        if let query = info["query_cost"]?.double { return query }
        guard let read = info["read_cost"]?.double, let evaluate = info["eval_cost"]?.double else { return nil }
        return read + evaluate
    }

    /// Of what a step does itself. The cost of a whole query is not that, and
    /// has no subquery in it, not even one that it reads as a table.
    private static func ownCost(of node: PlanJSON.Object) -> Double? {
        guard let info = node["cost_info"]?.object else { return nil }
        return info["query_cost"] == nil ? info["sort_cost"]?.double ?? prefixCost(of: node) ?? cost(of: node) : nil
    }

    /// Of a table and those joined before it. Its `read_cost` and `eval_cost`
    /// can leave out the rows that its condition turns down.
    private static func prefixCost(of node: PlanJSON.Object) -> Double? { node["cost_info"]?.object?["prefix_cost"]?.double }

    /// Whether a table is one the server makes of a subquery. MySQL names it as the query does.
    private static func isDerived(_ table: PlanJSON.Object) -> Bool {
        table["table_name"]?.string?.hasPrefix("<") == true || table["materialized_from_subquery"] != nil
    }

    private struct Reader {
        let names: MySQLTableNames
        /// Nil where the server did not say.
        let selects: MySQLSelects?

        /// Objects that only hold others: the steps in them take their place.
        private static let holders: Set = ["query_block", "materialized_from_subquery", "query_specifications"]

        /// What is around an object.
        fileprivate struct Around {
            /// How often the query it is in runs, in all: the server gives
            /// the cost and the rows of one run. Nil where that is not known.
            let runs: Double?
            /// How many rows a join has in all before this table.
            var rowsBefore: Double?
            /// The number of the `SELECT` it is in.
            var select: Int?
            /// What any table of its query is filtered by, and of the queries
            /// around that. Each leaves a number of rows that can be a mere guess.
            let conditions: [String]

            init(runs: Double? = 1, conditions: [String] = []) {
                self.runs = runs
                self.conditions = conditions
                rowsBefore = runs
            }

            /// For more than one run.
            var timesRun: Double? { runs.flatMap { $0 > 1 ? $0 : nil } }

            func inAll(_ each: Double?) -> Double? { runs.flatMap { runs in each.map { $0 * runs } } }
        }

        /// What a query reads itself, and its subqueries.
        fileprivate struct Parts {
            var own: [QueryPlan.Step] = []
            var subqueries: [QueryPlan.Step] = []
            var all: [QueryPlan.Step] { own + subqueries }

            init(own: [QueryPlan.Step] = [], subqueries: [QueryPlan.Step] = []) {
                self.own = own
                self.subqueries = subqueries
            }

            init(_ several: [Parts]) {
                self.init(own: several.flatMap(\.own), subqueries: several.flatMap(\.subqueries))
            }
        }

        fileprivate func parts(of key: String, _ value: PlanJSON, _ around: Around) -> Parts {
            if case .array(let list) = value {
                guard key == "nested_loop" else { return Parts(list.map { parts(of: key, $0, around) }) }
                var each = Parts(joined(list.compactMap(\.object), around))
                if each.own.count > 1 { each.own = [.init(.join, name: "nested loop", timesRun: around.timesRun,
                        totalRows: each.own.last { $0.totalRows != nil }?.totalRows, steps: each.own)] }
                return each
            }
            guard let node = value.object else { return Parts() }
            var around = around
            if key == "query_block", let select = node["select_id"]?.double { around.select = Int(select) }
            if key == "table" { return Parts(own: [table(node, around)]) }
            var inner = children(of: node, around, isGrouping: key == "grouping_operation")
            // An order that an index gives costs no step.
            let isHolder =
                Self.holders.contains(key) || key.hasSuffix("_subqueries")
                || (key == "ordering_operation" && node["using_filesort"] == .bool(false))
            if isHolder {
                if inner.all.isEmpty, let message = node["message"]?.string { return Parts(own: [.init(.other, name: message)]) }
                if !inner.own.isEmpty { inner.own[0].details += details(node).filter { $0.label != "select id" } }
                // Only the whole query's cost has the sorting in it.
                if key == "query_block", inner.own.count == 1, let whole = MySQLPlan.cost(of: node) { inner.own[0].cost = whole }
                return inner
            }
            let role: QueryPlan.Step.Role =
                switch key {
                case "ordering_operation": .sort
                case "grouping_operation": .aggregate
                default: .other
                }
            // Each of these gives the rows it takes.
            let passesRows = ["ordering_operation", "windowing", "buffer_result"].contains(key)
            return Parts(own: [
                .init(
                    role, name: key.replacingOccurrences(of: "_", with: " "), cost: MySQLPlan.cost(of: node),
                    timesRun: around.timesRun, ownCost: around.inAll(MySQLPlan.ownCost(of: node)),
                    totalRows: passesRows ? inner.own.last { $0.totalRows != nil }?.totalRows : nil,
                    details: details(node), steps: inner.all)
            ])
        }

        /// The tables of a join, in the order it reads them.
        private func joined(_ tables: [PlanJSON.Object], _ around: Around) -> [Parts] {
            var around = around
            // The cost of a table is given with that of those before it.
            var costBefore: Double? = 0
            return tables.map { joined in
                var parts = children(of: joined, around)
                let table = joined["table"]?.object
                let prefix = table.flatMap(MySQLPlan.prefixCost)
                if let table, parts.own.count == 1 {
                    // After one without a cost, such as a subquery's rows,
                    // what the others cost together is not known.
                    let own = prefix.flatMap { prefix in costBefore.map { max(prefix - $0, 0) } } ?? MySQLPlan.cost(of: table)
                    parts.own[0].ownCost = around.inAll(own)
                }
                costBefore = prefix
                if let rows = parts.own.last?.totalRows { around.rowsBefore = rows }
                return parts
            }
        }

        private func children(of node: PlanJSON.Object, _ around: Around, isGrouping: Bool = false) -> Parts {
            let members = node.members.filter { $0.key != "cost_info" }
            let subqueries = members.filter { $0.key.contains("subqueries") }
            let read = Parts(members.filter { !$0.key.contains("subqueries") }.map { member in
                var inner = around
                if member.key == "materialized_from_subquery", let subquery = member.value.object {
                    // One for `in (select …)` is made once. It says that it depends on the query
                    // around where that query does; one that does itself is not made a table.
                    let isMadeOnce = node["table_name"]?.string == "<materialized_subquery>"
                    inner = Around(runs: isMadeOnce ? 1 : runs(of: subquery, forRows: around.rowsBefore, in: around, isTable: true), conditions: around.conditions)
                }
                return parts(of: member.key, member.value, inner)
            })
            let found = subqueries.flatMap { member in
                let each = if case .array(let list) = member.value { list } else { [member.value] }
                return each.flatMap { value -> [QueryPlan.Step] in
                    guard let subquery = value.object else { return [] }
                    // It runs for each group, and the plan does not say how many there are.
                    // One inside an aggregate runs for each row.
                    let isForGroups = isGrouping && member.key != "group_by_subqueries" && !isAggregated(subquery)
                    let rows = isForGroups ? nil : ofResult(member.key, subquery, around) ?? rows(testedBy: node, read, around)
                    let inner = Around(
                        runs: runs(of: subquery, forRows: rows, in: around, isTable: false),
                        conditions: around.conditions + MySQLPlan.conditions(in: value))
                    var steps = parts(of: member.key, value, inner).all
                    // The plan has no step for the counting: what it reads stands for it.
                    if !steps.isEmpty, let select = subquery["query_block"]?.object?["select_id"]?.double,
                        let test = selects?.countTests[Int(select)], let runs = steps[0].timesRun,
                        isForEveryRow(Int(select), member.key, node, around) {
                        steps[0].testedCount = .init(test, runs: runs)
                    }
                    return steps
                }
            }
            return Parts(own: read.own, subqueries: read.subqueries + found)
        }

        /// Whether a count is made for every row, as its comparison is all of
        /// a condition or of what is given, and nothing else filters the rows
        /// of any table in the query. Otherwise it is made for the rows that
        /// pass, and how many those are is often only a guess.
        private func isForEveryRow(_ select: Int, _ key: String, _ node: PlanJSON.Object, _ around: Around) -> Bool {
            guard key == "attached_subqueries", let text = node["attached_condition"]?.string else {
                return around.conditions.isEmpty && selects?.aloneTests.contains(select) == true
            }
            guard around.conditions.count == 1, let found = text.firstRange(of: "/* select#\(select) */"),
                let opening = text[..<found.lowerBound].firstMatch(of: /\((?:[0-9]+ [<>=]+ )?\($/)
            else { return false }
            return QueryPlan.Step.CountTest.isAlone(from: opening.range.lowerBound, in: text, escapesWithBackslash: true) == true
        }

        /// How many rows a subquery is for that is not in a condition on the
        /// tables: one, where its query aggregates without groups, which the
        /// plan does not say. Nil in what is aggregated, and in any other query,
        /// where it is for each row read.
        private func ofResult(_ key: String, _ subquery: PlanJSON.Object, _ around: Around) -> Double? {
            guard ["select_list_subqueries", "having_subqueries", "order_by_subqueries"].contains(key), let selects, let select = around.select,
                selects.givesOneRow.contains(select), !isAggregated(subquery)
            else { return nil }
            return around.runs
        }

        private func isAggregated(_ subquery: PlanJSON.Object) -> Bool {
            guard let selects else { return false }
            return MySQLPlan.selects(in: .object(subquery)).contains(where: selects.aggregated.contains)
        }

        /// How often a subquery runs in all. One that depends on a row of the
        /// query around it runs for each. So does one whose result is not
        /// kept, as with `rand()`, unless it is made a table. Any other runs
        /// once, however often the query around it does.
        private func runs(of subquery: PlanJSON.Object, forRows rows: Double?, in around: Around, isTable: Bool) -> Double? {
            let isKept = subquery["cacheable"].map { $0 == .bool(true) }
            if subquery["dependent"] == .bool(true) || (!isTable && isKept == false) { return rows.map { max($0, 1) } }
            return isKept == true ? 1 : around.runs
        }

        /// How many rows a subquery of `node` is for: those a table gives
        /// before its condition turns some down, or else those the query reads.
        private func rows(testedBy node: PlanJSON.Object, _ read: Parts, _ around: Around) -> Double? {
            guard let given = node["rows_produced_per_join"]?.double else { return read.own.isEmpty ? around.runs : rows(readBy: read.own) }
            let filtered = node["filtered"]?.double ?? 100
            return around.inAll(filtered > 0 ? given * 100 / filtered : given)
        }

        /// Nil for groups: the plan does not say how many there are.
        private func rows(readBy steps: [QueryPlan.Step]) -> Double? {
            for step in steps.reversed() {
                if step.role == .aggregate { return nil }
                if let rows = step.totalRows ?? rows(readBy: step.steps) { return rows }
            }
            return nil
        }

        private func table(_ node: PlanJSON.Object, _ around: Around) -> QueryPlan.Step {
            let access = node["access_type"]?.string ?? "table"
            let alias = node["table_name"]?.string
            let isDerived = MySQLPlan.isDerived(node)
            let table = isDerived || alias.map(names.isWithQuery) == true ? nil : alias.map(names.table)
            let index = node["key"]?.string
            var details = details(node, without: ["access_type", "key"])
            if table?.name == alias { details.removeAll { $0.label == "table name" } }
            let role: QueryPlan.Step.Role = access == "ALL" || access == "index" ? .scan : index == nil ? .other : .indexLookup
            let examined = node["rows_examined_per_scan"]?.double
            return .init(
                role, name: access, table: table?.name, schema: table?.schema, index: index, cost: MySQLPlan.cost(of: node),
                rowCount: examined.map { $0 * (node["filtered"]?.double ?? 100) / 100 },
                timesRun: around.timesRun, ownCost: around.inAll(MySQLPlan.ownCost(of: node)),
                totalRows: around.inAll(node["rows_produced_per_join"]?.double),
                details: details, conditions: access == "ALL" && table != nil ? [condition(node, examined)].compactMap { $0 } : [],
                steps: children(of: node, around).all)
        }

        /// Only for a table that the statement names itself, as a view's may be
        /// another one of that name, and where no hint limits the indexes. Not
        /// for a table in partitions: it may read only some, and faster than by an index.
        private func condition(_ node: PlanJSON.Object, _ examined: Double?) -> QueryPlan.Step.Condition? {
            guard node["partitions"] == nil, let text = node["attached_condition"]?.string, let examined, let filtered = node["filtered"]?.double,
                let alias = node["table_name"]?.string, names.mayUseNewIndex(alias), case let kept = examined * filtered / 100
            else { return nil }
            if let column = MySQLPlan.column(in: text) { return .init(column: column.name, comparison: column.as, rowsKept: kept, isRange: column.isRange) }
            return MySQLPlan.wrappedColumn(in: text).map { .init(column: $0.name, comparison: $0.as, rowsKept: kept, wrapper: $0.wrapper) }
        }

        /// What it says itself, and not what is said inside it.
        private func details(_ node: PlanJSON.Object, without left: Set<String> = []) -> [QueryPlan.Step.Detail] {
            (node.members.filter { !left.contains($0.key) } + (node["cost_info"]?.object?.members ?? [])).compactMap { member in
                let label = member.key.replacingOccurrences(of: "_", with: " ")
                switch member.value {
                case .string(let text), .number(let text): return .init(label, text)
                case .bool(let isTrue): return isTrue ? .init(label, "yes") : nil
                case .array(let list):
                    let texts = list.compactMap(\.string)
                    return texts.isEmpty ? nil : .init(label, texts.joined(separator: ", "))
                case .object, .null: return nil
                }
            }
        }
    }
}

/// What the plan leaves out of a statement's `SELECT`s, by their numbers. Read
/// from what the server made of it: `/* select#1 */ select count(0) AS `n` from `t`.`c``.
struct MySQLSelects {
    /// Those that aggregate without a `GROUP BY`.
    private(set) var givesOneRow: Set<Int> = []
    /// Those inside what an aggregate is called with, such as `sum((select …))`.
    private(set) var aggregated: Set<Int> = []
    /// Those that count all their rows and are only asked whether there are
    /// any: `((/* select#2 */ select count(0) from …) > 0)`.
    private(set) var countTests: [Int: QueryPlan.Step.CountTest] = [:]
    /// Those of them that are in no other parentheses of their `SELECT`, such as an `if(…)` or an `and`.
    private(set) var aloneTests: Set<Int> = []

    private static let aggregates: Set<Substring> = [
        "count", "sum", "avg", "min", "max", "group_concat", "json_arrayagg", "json_objectagg", "bit_and", "bit_or", "bit_xor", "std", "stddev",
        "stddev_pop", "stddev_samp", "variance", "var_pop", "var_samp", "any_value", "st_collect",
    ]

    /// What a pair of parentheses holds.
    private struct Level {
        /// The `SELECT` in it, and whether it is at what it reads and not yet at what it gives.
        var select: Int?
        var isReading = false
        let isAggregate: Bool
        /// Where its parenthesis is among the tokens.
        var start = 0
        /// Whether it is one `SELECT` that gives the count of all its rows, and always one row.
        var isCount = false
    }

    /// What ends a `SELECT` that gives one row, or makes it one of several.
    private static let changesRows: Set<Substring> = ["group", "having", "limit", "union", "except", "intersect"]

    /// What the parentheses from `start` to `end` are compared for, where that is all that those around them hold.
    private static func countTest(_ tokens: [Substring], from start: Int, to end: Int) -> QueryPlan.Step.CountTest? {
        // Each digit and sign is a token: `>= 1` has three.
        let after = tokens[(end + 1)...].prefix(4).prefix { $0 != ")" }, before = tokens[..<start].suffix(4).reversed().prefix { $0 != "(" }
        guard after.isEmpty != before.isEmpty else { return nil }
        let (first, last) = (start - before.count - 1, end + after.count + 1)
        guard first >= 0, last < tokens.count, tokens[first] == "(", tokens[last] == ")" else { return nil }
        return .init((before.reversed() + after).joined())
    }

    init(_ text: String) {
        var levels = [Level(isAggregate: false)]
        var aggregating: Set<Int> = [], grouped: Set<Int> = []
        /// A word that the next one or a parenthesis makes something of.
        var last: Substring = ""
        let tokens = text.matches(of: /`(?:[^`]|``)*`|'(?:[^'\\]|\\.|'')*'|"(?:[^"\\]|\\.|"")*"|\/\* select#(\d+) \*\/|([A-Za-z_][A-Za-z0-9_]*)|[()]|[^\s]/.dotMatchesNewlines())
        let texts = tokens.map(\.output.0)
        /// Those that are also read for something else.
        var shown: Set<Int> = []
        /// Whether a table may be left at its first match: for a `select distinct`, or for what was an
        /// `exists` or `in`, here or in a view.
        var mayStopAtAMatch = false
        for (place, token) in tokens.enumerated() {
            let word = token.output.2 ?? ""
            defer { last = word }
            if ["semi", "anti"].contains(word) || (word == "distinct" && place > 0 && texts[place - 1] != "(") { mayStopAtAMatch = true }
            if let number = token.output.1.flatMap({ Int($0) }) {
                // Aggregates around it, up to the query it is in.
                for level in levels.reversed().prefix(while: { $0.select == nil }) where level.isAggregate { aggregated.insert(number) }
                let isFirst = levels[levels.count - 1].select == nil && levels.count > 1 && levels[levels.count - 1].start == place - 1
                let given = texts[(place + 1)...].prefix(7)
                // `count(*)` is `count(0)` here. It can have a name, as in `count(0) AS `n``.
                levels[levels.count - 1].isCount = isFirst && given.starts(with: ["select", "count", "("])
                    && given.dropFirst(3).first?.allSatisfy(\.isNumber) == true && given.dropFirst(4).first == ")"
                    && (given.dropFirst(5).first == "from" || (given.dropFirst(5).first == "AS" && place + 8 < texts.count && texts[place + 8] == "from"))
                levels[levels.count - 1].select = number
                levels[levels.count - 1].isReading = false
            } else if token.output.0 == "(" {
                levels.append(Level(isAggregate: Self.aggregates.contains(last), start: place))
            } else if token.output.0 == ")" {
                guard levels.count > 1 else { continue }
                let closed = levels.removeLast()
                if let select = closed.select {
                    let test = closed.isCount ? Self.countTest(texts, from: closed.start, to: place) : nil
                    if let test, countTests[select] ?? test == test { countTests[select] = test } else { shown.insert(select) }
                    if test != nil, levels.dropLast().last?.select != nil { aloneTests.insert(select) }
                }
                let isWindow = place + 1 < tokens.count && tokens[place + 1].output.0.lowercased() == "over"
                // One in a condition on rows is of a query around that one.
                if closed.isAggregate, !isWindow, let owner = levels.last(where: { $0.select != nil && !$0.isReading })?.select { aggregating.insert(owner) }
            } else if levels[levels.count - 1].select != nil {
                if Self.changesRows.contains(word) { levels[levels.count - 1].isCount = false }
                switch word {
                case "from": levels[levels.count - 1].isReading = true
                case "having": levels[levels.count - 1].isReading = false
                case "by" where last == "group": grouped.insert(levels[levels.count - 1].select!)
                case "by" where last == "order": levels[levels.count - 1].isReading = false
                default: break
                }
            }
        }
        givesOneRow = aggregating.subtracting(grouped)
        for select in shown { countTests[select] = nil }
        if mayStopAtAMatch { countTests = [:] }
    }
}

/// The tables a query reads, by the names it gives them: a plan has only those.
struct MySQLTableNames {
    struct Table: Equatable {
        var schema: String?
        var name: String
    }

    /// By name in lower case; nil for one that stands for several.
    private var tables: [String: Table?] = [:]
    /// How often the query gives each name.
    private var counts: [String: Int] = [:]

    /// Names under which a `WITH` query reads itself.
    private var withQueries: Set<String> = []

    func isWithQuery(_ name: String) -> Bool { withQueries.contains(name.lowercased()) }

    /// The table a plan means; the name itself where the query does not say,
    /// as for one that a view reads.
    func table(_ name: String) -> Table { (tables[name.lowercased()] ?? nil) ?? Table(name: name) }

    /// What may end the reading of a table early.
    enum Stop { case never, atALimit, atAMatch }
    private(set) var stop = Stop.never

    /// Names of tables that the query has an index hint for.
    private var hinted: Set<String> = []
    /// Whether a comment holds hints, or SQL that only some versions read.
    private var hasHintComments = false

    /// Whether the query names the table itself, and leaves the choice of index to the server.
    func mayUseNewIndex(_ name: String) -> Bool {
        let name = name.lowercased()
        return (tables[name] ?? nil) != nil && !hinted.contains(name) && !hasHintComments
    }

    /// A view that is merged into the query brings its own names. One that
    /// the plan has more often than the query gives it may be of either.
    mutating func keepOwnNames(in plan: [String]) {
        for (name, places) in Dictionary(grouping: plan, by: { $0.lowercased() }) where places.count > counts[name] ?? 0 {
            tables[name] = nil
        }
    }

    private enum Piece: Equatable {
        case word(String)
        case quoted(String)
        case sign(UInt16)
    }

    /// Where a query is, in one pair of parentheses.
    private enum Place { case beforeTable, afterTable, other }

    private static let endsTables: Set = [
        "where", "group", "having", "order", "limit", "window", "union", "except", "intersect", "select", "for", "into", "set",
    ]
    /// What follows a table and is no name for it.
    private static let followsTable: Set = [
        "from", "on", "using", "use", "force", "ignore", "partition", "join", "inner", "cross", "left", "right", "natural",
        "straight_join", "outer", "tablesample",
    ]

    init(in sql: String, dialect: SQLDialect = .mysql) {
        let pieces = Self.pieces(of: sql, dialect)
        for (place, piece) in pieces.enumerated() {
            guard case .word(let word) = piece else { continue }
            var opensQuery = false
            if place + 2 < pieces.count, pieces[place + 1] == .sign(0x28), case .word(let next) = pieces[place + 2] {
                opensQuery = ["select", "with", "table", "values"].contains(next.lowercased())
            }
            switch word.lowercased() {
            case "exists": stop = .atAMatch
            case "in", "any", "some", "all": if opensQuery { stop = .atAMatch }
            case "limit": if stop == .never { stop = .atALimit }
            default: break
            }
        }
        hasHintComments = sql.contains("/*+") || sql.contains("/*!")
        var places: [Place] = [.other]
        /// The `WITH` query that each pair of parentheses is in.
        var owners: [String?] = [nil]
        let isRecursive = pieces.contains { if case .word(let word) = $0 { word.lowercased() == "recursive" } else { false } }
        var given: [(name: String, owner: String?)] = []
        /// Where each table without a schema is read, which may be a `WITH` query.
        var reads: [String: [String?]] = [:]
        var index = 0
        func name(at index: Int) -> String? {
            switch index < pieces.count ? pieces[index] : .sign(0) {
            case .word(let word) where !Self.endsTables.union(Self.followsTable).contains(word.lowercased()): word
            case .quoted(let name): name
            default: nil
            }
        }
        while index < pieces.count {
            let place = places[places.count - 1]
            switch pieces[index] {
            case .sign(0x28):
                places.append(place == .beforeTable ? .beforeTable : .other)
                owners.append(Self.withQuery(before: index, in: pieces) ?? owners[owners.count - 1])
            case .sign(0x29):
                if places.count > 1 {
                    places.removeLast()
                    owners.removeLast()
                }
                // A subquery in place of a table has a name too, which is no table's.
                if places[places.count - 1] == .beforeTable { places[places.count - 1] = .afterTable }
            case .sign(0x2C) where place == .afterTable: places[places.count - 1] = .beforeTable
            // Right after `select` it is no join.
            case .word(let word) where word.lowercased() == "straight_join" && place != .afterTable: break
            case .word(let word) where ["from", "join", "straight_join"].contains(word.lowercased()):
                places[places.count - 1] = .beforeTable
            case .word(let word) where Self.endsTables.contains(word.lowercased()): places[places.count - 1] = .other
            case .word, .quoted:
                guard place == .beforeTable, var table = name(at: index).map({ Table(name: $0) }) else { break }
                if index + 2 < pieces.count, pieces[index + 1] == .sign(0x2E), let inner = name(at: index + 2) {
                    table = Table(schema: table.name, name: inner)
                    index += 2
                }
                var alias = table.name
                var next = index + 1
                // `parts partition (p0) as p`.
                if next + 1 < pieces.count, case .word(let word) = pieces[next], word.lowercased() == "partition", pieces[next + 1] == .sign(0x28) {
                    next = (pieces[next...].firstIndex(of: .sign(0x29)) ?? next) + 1
                }
                if next < pieces.count, case .word(let word) = pieces[next], word.lowercased() == "as" { next += 1 }
                if let given = name(at: next) {
                    alias = given
                    index = next
                }
                let key = alias.lowercased()
                let after = name(at: next) == nil ? next : next + 1
                if after < pieces.count, case .word(let word) = pieces[after], ["use", "force", "ignore"].contains(word.lowercased()) {
                    hinted.insert(key)
                }
                if table.schema == nil, isRecursive, table.name.lowercased() == owners[owners.count - 1] { withQueries.insert(key) }
                given.append((key, owners[owners.count - 1]))
                if table.schema == nil { reads[table.name.lowercased(), default: []].append(owners[owners.count - 1]) }
                if let known = tables[key], known != table { tables[key] = .some(nil) } else { tables[key] = table }
                places[places.count - 1] = .afterTable
            case .sign: break
            }
            index += 1
        }
        // A `WITH` query can be merged once for each time it is read, and its tables with it.
        var known: [String: Int] = [:]
        func times(_ owner: String?) -> Int {
            guard let owner else { return 1 }
            if let times = known[owner] { return times }
            // One that reads itself counts for nothing there.
            known[owner] = 0
            let sum = (reads[owner] ?? []).reduce(0) { min($0 + times($1), 1000) }
            known[owner] = sum
            return sum
        }
        for (name, owner) in given { counts[name, default: 0] += max(times(owner), 1) }
    }

    /// The name of the `WITH` query whose parentheses open at `index`:
    /// `name as (`, or `name (a, b) as (`.
    private static func withQuery(before index: Int, in pieces: [Piece]) -> String? {
        guard index >= 2, case .word(let word) = pieces[index - 1], word.lowercased() == "as" else { return nil }
        var place = index - 2
        if pieces[place] == .sign(0x29) {
            guard let open = pieces[..<place].lastIndex(of: .sign(0x28)), open > 0 else { return nil }
            place = open - 1
        }
        switch pieces[place] {
        case .word(let name), .quoted(let name): return name.lowercased()
        case .sign: return nil
        }
    }

    /// Names, words and signs, without comments; a string is a sign.
    private static func pieces(of sql: String, _ dialect: SQLDialect) -> [Piece] {
        let units = Array(sql.utf16)
        var skipped: [Int: (end: Int, piece: Piece?)] = [:]
        for token in SQLTokenizer.tokens(in: units, dialect: dialect) {
            let range = token.range.location..<min(NSMaxRange(token.range), units.count)
            switch token.kind {
            case .comment: skipped[range.lowerBound] = (range.upperBound, nil)
            case .string: skipped[range.lowerBound] = (range.upperBound, .sign(0x27))
            case .quotedIdentifier:
                let inside = String(decoding: units[range].dropFirst().dropLast(), as: UTF16.self)
                skipped[range.lowerBound] = (range.upperBound, .quoted(inside.replacingOccurrences(of: "``", with: "`")))
            default: break
            }
        }
        var pieces: [Piece] = []
        var index = 0
        func isPart(_ unit: UInt16) -> Bool {
            (0x30...0x39).contains(unit) || (0x41...0x5A).contains(unit) || (0x61...0x7A).contains(unit)
                || unit == 0x5F || unit == 0x24 || unit > 0x7F
        }
        while index < units.count {
            if let token = skipped[index], token.end > index {
                if let piece = token.piece { pieces.append(piece) }
                index = token.end
            } else if isPart(units[index]) {
                let start = index
                while index < units.count, isPart(units[index]) { index += 1 }
                pieces.append(.word(String(decoding: units[start..<index], as: UTF16.self)))
            } else {
                if units[index] > 0x20 { pieces.append(.sign(units[index])) }
                index += 1
            }
        }
        return pieces
    }
}
