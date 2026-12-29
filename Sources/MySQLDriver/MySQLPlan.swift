import DatabaseDriver
import Foundation

/// Table sizes and query plans, on a connection held to looking.
extension MySQLConnection {
    func restrict(to limits: ReadLimits) async throws {
        try await onQueue {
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
        try setTimeLimits(limits)
        _ = try runBlocking("SET SESSION TRANSACTION READ ONLY", rowLimit: 0)
        guard !isMariaDB else { return }
        // MySQL gives sizes as they were up to a day ago, and has two ways to
        // write a plan. Versions without these settings have neither.
        for setting in ["information_schema_stats_expiry = 0", "explain_json_format_version = 1"] {
            do { _ = try runBlocking("SET SESSION \(setting)", rowLimit: 0) } catch let error as DatabaseError where error.kind == .query {}
        }
    }

    private func setTimeLimits(_ limits: ReadLimits) throws {
        let time = isMariaDB ? "max_statement_time = \(limits.seconds)" : "max_execution_time = \(limits.seconds * 1000)"
        _ = try runBlocking(
            """
            SET SESSION \(time), SESSION lock_wait_timeout = \(limits.lockSeconds),
                SESSION innodb_lock_wait_timeout = \(limits.lockSeconds)
            """, rowLimit: 0)
    }

    /// Sets the limits anew, as a function that planning ran can have changed
    /// them, and says which of them it was that ended something.
    func withinLimits<T>(_ body: () throws -> T) throws -> T {
        guard let limits else { return try body() }
        func time(_ seconds: Int) -> String { "\(seconds) \(seconds == 1 ? "second" : "seconds")" }
        try setLimits(limits)
        do { return try body() } catch let error as DatabaseError where error.kind == .query {
            switch error.code {
            // MySQL's and MariaDB's.
            case "3024", "1969": throw Self.ownError("It was stopped after \(time(limits.seconds)).", code: error.code)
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
            try prepare("EXPLAIN FORMAT=JSON " + statement.text)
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
        var allowed: Set<MySQLPlan.Access>?
        if isMariaDB {
            // Running the first plan can have changed them too, and this can run a function.
            if let limits { try setTimeLimits(limits) }
            try prepare("EXPLAIN " + statement.text)
            allowed = Set(try records("EXECUTE ttyrant_plan\(using)").flatMap(MySQLPlan.accesses))
        }
        let steps = try MySQLPlan.steps(
            fromJSON: text ?? "", names: MySQLTableNames(in: statement.text, dialect: dialect), allowed: allowed)
        return QueryPlan(steps: steps, dependsOnValues: !values.isEmpty)
    }

    /// Sets the time limits anew after it, as MariaDB can run a function
    /// while it prepares, and that can have changed them.
    private func prepare(_ sql: String) throws {
        _ = try runBlocking("SET @ttyrant_plan = \(Self.literal(sql))", rowLimit: 0)
        _ = try runBlocking("PREPARE ttyrant_plan FROM @ttyrant_plan", rowLimit: 0)
        if let limits { try setTimeLimits(limits) }
    }
}

/// Reads what `EXPLAIN FORMAT=JSON` says, in MySQL's first version of it and
/// in MariaDB's. Both nest objects in ways that differ by query and version,
/// so an object of a kind not known here is a step named after it.
enum MySQLPlan {
    static let changesRefusal =
        "MySQL and MariaDB plan a change only where it could be made. Plan a SELECT with the same tables and conditions instead."

    /// What is wrong with a statement that the server could not prepare. Not
    /// in the server's words: MariaDB can run a function then, as in
    /// `like 'a' escape f()`, and that can quote a row under any code.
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
        // These are run: `/*! ... */`, and MariaDB's `/*M! ... */`.
        let units = Array(sql.utf16)
        for token in SQLTokenizer.tokens(in: units, dialect: dialect) where token.kind == .comment {
            let comment = units[token.range.location..<min(NSMaxRange(token.range), units.count)]
            if comment.starts(with: "/*!".utf16) || comment.starts(with: "/*M!".utf16) {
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

    /// A table as the plan names it, and the index it is read by.
    struct Access: Hashable {
        var table: String?
        var key: String?
    }

    /// What a row of the plan as a table allows. With a filter by a second
    /// index, `key` has that one too, after a bar: `orders_price|orders_day`.
    static func accesses(_ row: [String: String]) -> [Access] {
        let (table, key) = (row["TABLE"], row["KEY"])
        guard let key, row["TYPE"]?.hasSuffix("|filter") == true else { return [.init(table: table, key: key)] }
        return key.indices.filter { key[$0] == "|" }.map { .init(table: table, key: String(key[..<$0])) }
    }

    /// With `allowed`, no other table or index is named. MariaDB does not
    /// mark a double quote in a value, so a value from a row can pass for a
    /// part of the plan. In a plan that is a table of its own it cannot.
    static func steps(fromJSON text: String, names: MySQLTableNames, allowed: Set<Access>? = nil) throws -> [QueryPlan.Step] {
        guard let block = PlanJSON(text)?.object?["query_block"]?.object else {
            throw MySQLConnection.ownError(
                "The server's plan could not be read. Older versions of MariaDB do not mark a double quote inside a value: try values without one.")
        }
        var names = names
        names.keepOwnNames(in: tableNames(in: .object(block)))
        return Reader(names: names, allowed: allowed).steps(of: "query_block", .object(block))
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

    /// MySQL's, of a query or of reading one table however often, or
    /// MariaDB's, which older versions do not give.
    private static func cost(of node: PlanJSON.Object) -> Double? {
        guard let info = node["cost_info"]?.object else { return node["cost"]?.double }
        if let query = info["query_cost"]?.double { return query }
        guard let read = info["read_cost"]?.double, let evaluate = info["eval_cost"]?.double else { return nil }
        return read + evaluate
    }

    /// Whether a table is one the server makes of a subquery. MySQL names it as the query does.
    private static func isDerived(_ table: PlanJSON.Object) -> Bool {
        table["table_name"]?.string?.hasPrefix("<") == true || table["materialized_from_subquery"] != nil
            || table["materialized"] != nil
    }

    /// The indexes that MariaDB merges, as MySQL writes them:
    /// `union(orders_price,orders_day)`; and as the plan as a table does.
    /// Version 10.6 has the parts in an object, all of one name, and later ones in a list.
    private static func mergedIndexes(_ value: PlanJSON) -> (text: String, keys: [String])? {
        guard let node = value.object, let member = node.members.first else { return nil }
        if member.key == "range" { return member.value.object?["key"]?.string.map { ($0, [$0]) } }
        let list: [PlanJSON] =
            switch member.value {
            case .array(let list): list
            case .object(let inner): inner.members.map { .object(.init(members: [$0])) }
            default: []
            }
        let parts = list.compactMap(mergedIndexes)
        guard !parts.isEmpty, parts.count == list.count else { return nil }
        return ("\(member.key)(\(parts.map(\.text).joined(separator: ",")))", parts.flatMap(\.keys))
    }

    private struct Reader {
        let names: MySQLTableNames
        let allowed: Set<Access>?

        /// Objects that only hold others: the steps in them take their place.
        private static let holders: Set = [
            "query_block", "materialized", "materialized_from_subquery", "query_specifications", "subqueries",
        ]

        /// What a query reads itself, and its subqueries.
        private struct Parts {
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

        func steps(of key: String, _ value: PlanJSON) -> [QueryPlan.Step] { parts(of: key, value).all }

        private func parts(of key: String, _ value: PlanJSON) -> Parts {
            if case .array(let list) = value {
                guard key == "nested_loop" else { return Parts(list.map { parts(of: key, $0) }) }
                let each = Parts(list.compactMap(\.object).map(children))
                return Parts(own: joined(each.own), subqueries: each.subqueries)
            }
            guard let node = value.object else { return Parts() }
            if key == "table" { return Parts(own: [table(node)]) }
            var inner = children(of: node)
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
                case "ordering_operation", "filesort": .sort
                case "grouping_operation": .aggregate
                default: .other
                }
            return Parts(own: [
                .init(
                    role, name: key.replacingOccurrences(of: "_", with: " "), cost: MySQLPlan.cost(of: node),
                    details: details(node), steps: inner.all)
            ])
        }

        private func joined(_ steps: [QueryPlan.Step]) -> [QueryPlan.Step] {
            steps.count > 1 ? [.init(.join, name: "nested loop", steps: steps)] : steps
        }

        /// The subqueries after what the query itself reads. Older versions
        /// of MariaDB have the tables of a join side by side, some in an
        /// object of their own, such as `block-nl-join`. What reads no table
        /// is no part of the join: MySQL has a query's windows beside its table.
        private func children(of node: PlanJSON.Object) -> Parts {
            let members = node.members.filter { $0.key != "cost_info" }
            let subqueries = members.filter { $0.key.contains("subqueries") }
            let own = members.filter { !$0.key.contains("subqueries") }
            let isJoin = members.contains { $0.key == "table" }
            let read = Parts(own.filter { !isJoin || holdsTable($0.key, $0.value) }.map { parts(of: $0.key, $0.value) })
            let others = Parts(own.filter { isJoin && !holdsTable($0.key, $0.value) }.map { parts(of: $0.key, $0.value) })
            return Parts(
                own: others.own + (isJoin ? joined(read.own) : read.own),
                subqueries: others.subqueries + read.subqueries + subqueries.flatMap { steps(of: $0.key, $0.value) })
        }

        private func holdsTable(_ key: String, _ value: PlanJSON) -> Bool {
            if case .array(let list) = value { return list.contains { holdsTable(key, $0) } }
            guard let node = value.object else { return false }
            return key == "table" || node.members.contains { holdsTable($0.key, $0.value) }
        }

        private func table(_ node: PlanJSON.Object) -> QueryPlan.Step {
            // MariaDB's word for a query that reads none.
            if let message = node["message"]?.string { return .init(.other, name: message) }
            let access = node["access_type"]?.string ?? "table"
            let alias = node["table_name"]?.string
            let isDerived = MySQLPlan.isDerived(node)
            let merged = node["index_merge"].flatMap(MySQLPlan.mergedIndexes)
            let key = merged?.keys.joined(separator: ",") ?? node["key"]?.string
            let isKnown = allowed?.contains { $0.table == alias } ?? true
            let table = isDerived || !isKnown || alias.map(names.isWithQuery) == true ? nil : alias.map(names.table)
            var index = allowed?.contains(.init(table: alias, key: key)) ?? true ? merged?.text ?? key : nil
            // MariaDB's name for a hash it makes itself, with the index after
            // a colon where it reads by one: `#hash#$hj:orders_id`.
            if let name = index, name.hasPrefix("#hash#") { index = name.split(separator: ":", maxSplits: 1).dropFirst().first.map(String.init) }
            var details = details(node, without: ["access_type", "key"])
            if table?.name == alias { details.removeAll { $0.label == "table name" } }
            let role: QueryPlan.Step.Role = ["ALL", "index", "hash_ALL", "hash_index"].contains(access) ? .scan : index == nil ? .other : .indexLookup
            let examined = (node["rows_examined_per_scan"] ?? node["rows"])?.double
            return .init(
                role, name: access, table: table?.name, schema: table?.schema, index: index, cost: MySQLPlan.cost(of: node),
                rowCount: examined.map { $0 * (node["filtered"]?.double ?? 100) / 100 },
                details: details, steps: children(of: node).all)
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
