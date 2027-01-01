import DatabaseDriver
import Foundation

/// Statements in batches: what makes a view, a routine or a trigger has to be alone in its own.
struct SQLServerScript {
    private(set) var batches: [String] = []
    /// Whether the last batch takes another statement.
    private var isOpen = false

    var text: String { batches.joined(separator: "GO\n\n") }

    mutating func add(_ statement: String) {
        if isOpen { batches[batches.count - 1] += "\n" + statement + ";\n" } else { batches.append(statement + ";\n") }
        isOpen = true
    }

    /// A module keeps the two settings it was made with, so it is made again with them where they are not the usual ones.
    static func settings(_ module: [String: String]) -> [TableDescription.Trigger.Setting] {
        unusualSettings(module).map { .init(before: "SET \($0) OFF", after: "SET \($0) ON") }
    }

    mutating func add(module definition: String, _ settings: [String: String]) {
        let unusual = Self.settings(settings)
        if !unusual.isEmpty { batches.append(unusual.map { $0.before + ";\n" }.joined()) }
        // Its own last line can be a comment, and the server keeps the line ends it came with.
        batches.append(definition.trimmingCharacters(in: .whitespacesAndNewlines) + "\n")
        if !unusual.isEmpty { batches.append(unusual.map { $0.after + ";\n" }.joined()) }
        isOpen = !unusual.isEmpty
    }

    /// Those of the two that are off for a module.
    static func unusualSettings(_ module: [String: String]) -> [String] {
        [("ANSI_NULLS", "uses_ansi_nulls"), ("QUOTED_IDENTIFIER", "uses_quoted_identifier")].filter { module[$0.1] == "0" }.map(\.0)
    }

    /// Up to three levels, each with its kind and its name.
    mutating func add(comment: String?, on levels: [(kind: String, name: String)]) {
        guard let comment, !comment.isEmpty else { return }
        func text(_ value: String) -> String { SQLServerDriver.quoted(value, prefix: "N") }
        add("EXEC sys.sp_addextendedproperty N'MS_Description', \(text(comment)), " + levels.map { "'\($0.kind)', \(text($0.name))" }.joined(separator: ", "))
    }

    /// Has the next statement start a batch.
    mutating func endBatch() { isOpen = false }

    mutating func add(note: String) {
        let line = "-- " + note + "\n"
        if batches.isEmpty { batches.append(line) } else { batches[batches.count - 1] += "\n" + line }
    }

    /// The server keeps the text a module was made with, also once `sp_rename` or `ALTER SCHEMA` gave it another name. Run as it is, that
    /// would make the old one again. A name without a schema gets it, as it would else go to whatever schema is the user's own.
    /// Nil where the text's own name is not found.
    static func renamed(_ definition: String, to name: (schema: String, name: String), kinds: Set<String>) -> String? {
        guard let found = SQLDialect.sqlServer.nameCreated(by: definition, kinds: kinds) else { return nil }
        guard found.parts != [name.schema, name.name] else { return definition }
        return definition.replacingCharacters(in: found.range, with: SQLServerConnection.qualified(name.schema, name.name))
    }

    /// The same for a trigger, which also names its table.
    static func renamed(trigger definition: String, to name: (schema: String, name: String), on table: String) -> String? {
        guard let definition = renamed(definition, to: name, kinds: ["TRIGGER"]),
            let own = SQLDialect.sqlServer.nameCreated(by: definition, kinds: ["TRIGGER"]),
            let rest = renamed(String(definition[own.range.upperBound...]), to: (name.schema, table), kinds: ["ON"])
        else { return nil }
        return definition[..<own.range.upperBound] + rest
    }

    static func unrenamed(_ name: String) -> String {
        "The definition of \(name.split(whereSeparator: \.isNewline).joined(separator: " ")) is as it was made: if it was renamed since, that can still have the old name."
    }
}

/// Writes a table, or what belongs to a view, from the catalog.
struct SQLServerTableWriter {
    let parts: SQLServerConnection.Parts
    private let name: String

    init(_ parts: SQLServerConnection.Parts) {
        self.parts = parts
        name = SQLServerConnection.qualified(parts.schema, parts.name)
    }

    private typealias Record = SQLServerConnection.Record
    private static func quoted(_ name: String?) -> String { SQLServerConnection.bracketed(name ?? "") }
    private static func isOn(_ record: Record, _ key: String) -> Bool { record[key] == "1" }

    var isInMemory: Bool { Self.isOn(parts.table, "is_memory_optimized") }
    var isExternal: Bool { Self.isOn(parts.table, "is_external") }
    var isEdge: Bool { Self.isOn(parts.table, "is_edge") }

    /// Those that a copy's rows are given values for, as SQL. A set of sparse columns has the values of the others.
    var columnsToCopy: [String] {
        (isEdge ? ["$from_id", "$to_id"] : []) + parts.ownColumns.filter {
            !Self.isOn($0, "is_computed") && $0["type_name"] != "timestamp" && ["0", nil].contains($0["generated_always_type"])
                && !Self.isOn($0, "is_column_set")
        }.map { Self.quoted($0["name"]) }
    }

    /// Those the server computes, and does not tell this login how.
    var columnsOfHiddenExpressions: [String] {
        parts.ownColumns.filter { Self.isOn($0, "is_computed") && $0["computed_definition"] == nil }.compactMap { $0["name"] }
    }

    /// The same as `columnsToCopy` with their types, for a temporary table: that database has none of a user's types. A value of a user's own
    /// class is its bytes. Sparse ones stay that, with their set, or a row could be too long for the server and the columns too many.
    var columnsOfRows: [String] {
        let taken = Set(columnsToCopy)
        return parts.ownColumns.filter { taken.contains(Self.quoted($0["name"])) || Self.isOn($0, "is_column_set") }.map { column in
            var plain = column
            if column["type_schema"] != nil || column["type_name"] == "sysname" { plain["type_name"] = column["base_name"] }
            (plain["type_schema"], plain["xml_collection"]) = (nil, nil)
            let isOwnClass = column["type_schema"] != nil && column["base_name"] == nil
            let end = Self.isOn(column, "is_column_set") ? " COLUMN_SET FOR ALL_SPARSE_COLUMNS" : Self.isOn(column, "is_sparse") ? " SPARSE NULL" : " NULL"
            return "\(Self.quoted(column["name"])) \(isOwnClass ? "varbinary(max)" : type(plain))" + (column["collation_name"].map { " COLLATE \($0)" } ?? "") + end
        }
    }

    /// Without the parentheses the server puts around every expression: `((0))` is `0`.
    static func bare(_ expression: String) -> String {
        var text = expression[...]
        while text.first == "(", text.last == ")" {
            let inside = text.dropFirst().dropLast()
            // `(a) + (b)` is not one pair.
            var depth = 0, isPair = true
            let units = Array(inside.utf16)
            var quoted = [Int: Bool]()
            for token in SQLTokenizer.tokens(in: String(inside), dialect: .sqlServer) where [.string, .comment, .quotedIdentifier].contains(token.kind) {
                for index in token.range.location..<min(NSMaxRange(token.range), units.count) { quoted[index] = true }
            }
            for (index, unit) in units.enumerated() where quoted[index] == nil {
                if unit == 0x28 { depth += 1 } else if unit == 0x29 { depth -= 1 }
                if depth < 0 { isPair = false; break }
            }
            guard isPair, depth == 0, !inside.isEmpty else { break }
            text = inside
        }
        return String(text)
    }

    // MARK: Columns

    private func type(_ column: Record) -> String {
        if let collection = column["xml_collection"] {
            let content = Self.isOn(column, "is_xml_document") ? "DOCUMENT" : "CONTENT"
            return "xml(\(content) \(SQLServerConnection.qualified(column["xml_schema"], collection)))"
        }
        // Newer than the length alone, which is not enough for one of smaller numbers.
        if column["type_name"] == "vector", let dimensions = column["vector_dimensions"] {
            let base = column["vector_base_type_desc"].map { $0.lowercased() } ?? "float32"
            return "vector(\(dimensions)\(base == "float32" ? "" : ", " + base))"
        }
        return SQLServerType(
            name: column["type_name"] ?? SQLServerType.hidden, schema: column["type_schema"], maxLength: column["max_length"].flatMap(Int.init) ?? 0,
            precision: column["precision"].flatMap(Int.init) ?? 0, scale: column["scale"].flatMap(Int.init) ?? 0
        ).written
    }

    /// Nil for the database's own. A user's type has its own, and takes no other.
    private func collation(_ column: Record) -> String? {
        guard column["type_schema"] == nil, column["computed_definition"] == nil, let collation = column["collation_name"],
            collation != parts.about["collation"]
        else { return nil }
        return collation
    }

    /// `sys.columns.generated_always_type`, but for the ones a ledger table has.
    private func period(_ column: Record) -> String? {
        ["1": "ROW START", "2": "ROW END"][column["generated_always_type"] ?? ""].map {
            "GENERATED ALWAYS AS \($0)" + (Self.isOn(column, "is_hidden") ? " HIDDEN" : "")
        }
    }

    /// What is after the type, but for what a `TableDescription.Column` has a field for.
    private func attributes(_ column: Record) -> [String] {
        [
            Self.isOn(column, "is_sparse") ? "SPARSE" : nil,
            Self.isOn(column, "is_column_set") ? "COLUMN_SET FOR ALL_SPARSE_COLUMNS" : nil,
            column["masking_function"].map { "MASKED WITH (FUNCTION = \(SQLServerDriver.quoted($0)))" },
            column["encryption_key"].map {
                "ENCRYPTED WITH (COLUMN_ENCRYPTION_KEY = \(Self.quoted($0)), ENCRYPTION_TYPE = \(column["encryption_type_desc"] ?? ""), "
                    + "ALGORITHM = '\(column["encryption_algorithm_name"] ?? "")')"
            },
            Self.isOn(column, "is_rowguidcol") ? "ROWGUIDCOL" : nil, period(column),
        ].compactMap { $0 }
    }

    private func definition(_ column: Record) -> String {
        let name = Self.quoted(column["name"])
        let isNullable = Self.isOn(column, "is_nullable")
        if let expression = column["computed_definition"] {
            return "\(name) AS \(expression)" + (Self.isOn(column, "is_persisted") ? " PERSISTED" + (isNullable ? "" : " NOT NULL") : "")
        }
        var words = [name, type(column)]
        if let collation = collation(column) { words.append("COLLATE \(collation)") }
        words += attributes(column)
        if let seed = column["seed"], let increment = column["increment"] {
            words.append("IDENTITY(\(seed),\(increment))" + (Self.isOn(column, "is_not_for_replication") ? " NOT FOR REPLICATION" : ""))
        }
        // A set of sparse columns is always nullable, and may not say so.
        if !Self.isOn(column, "is_column_set") { words.append(isNullable ? "NULL" : "NOT NULL") }
        if let constraint = column["default_name"], let value = column["default_definition"] {
            words.append("CONSTRAINT \(Self.quoted(constraint)) DEFAULT \(value)")
        }
        return words.joined(separator: " ")
    }

    // MARK: Indexes

    /// A graph table's own columns go by the names a statement has for them: `$from_id` is two of them.
    private func columns(of index: Record) -> [Record] {
        let graph = Dictionary(parts.columns.compactMap { column in column["graph_type"].map { (column["name"] ?? "", $0) } }, uniquingKeysWith: { $1 })
        var found: [Record] = []
        for var column in parts.indexColumns[index["index_id"] ?? ""] ?? [] {
            switch graph[column["name"] ?? ""] {
            case "1", "2": column["pseudo"] = Self.isOn(parts.table, "is_node") ? "$node_id" : "$edge_id"
            case "3", "4", "5": column["pseudo"] = "$from_id"
            case "6", "7", "8": column["pseudo"] = "$to_id"
            default: break
            }
            if let pseudo = column["pseudo"] {
                if found.last?["pseudo"] == pseudo { continue }
                column["name"] = pseudo
            }
            found.append(column)
        }
        return found
    }

    /// Those it is ordered by.
    private func keys(of index: Record) -> [Record] {
        columns(of: index).filter { !Self.isOn($0, "is_included_column") && $0["key_ordinal"] != "0" }
    }

    /// Those only kept in it. A columnstore index says that of all it has.
    private func included(in index: Record) -> [Record] { columns(of: index).filter { Self.isOn($0, "is_included_column") } }

    private func list(_ columns: [Record], hasOrder: Bool = false) -> String {
        "(" + columns.map { ($0["pseudo"] ?? Self.quoted($0["name"])) + (hasOrder && Self.isOn($0, "is_descending_key") ? " DESC" : "") }.joined(separator: ", ") + ")"
    }

    /// The numbers of `sys.indexes.type`.
    private enum Kind: String {
        case heap = "0", clustered = "1", nonclustered = "2", xml = "3", clusteredColumnstore = "5", columnstore = "6", hash = "7"
    }
    private func kind(_ index: Record) -> Kind? { index["type"].flatMap(Kind.init) }

    /// Where it is kept, unless that and the table's own place are the default. Without a word an index goes where the table is, and
    /// that can change while the script runs, when a clustered index is made.
    private func space(_ record: Record) -> String {
        guard !isInMemory, let space = record["space_name"] else { return "" }
        if record["space_type"] == "PS" {
            let columns = columns(of: record).filter { ($0["partition_ordinal"] ?? "0") != "0" }
            return " ON \(Self.quoted(space))" + list(columns)
        }
        let table = parts.indexes.first { ["0", "1"].contains($0["index_id"]) }
        return Self.isOn(record, "space_is_default") && Self.isOn(table ?? record, "space_is_default") ? "" : " ON \(Self.quoted(space))"
    }

    /// Nil where its partitions differ, which is left out, and where it is what it would get anyway.
    private func compression(_ record: Record) -> String? {
        guard let compression = record["compression"], compression == record["most_compression"], !["NONE", "COLUMNSTORE"].contains(compression) else { return nil }
        return "DATA_COMPRESSION = \(compression)"
    }

    private func options(_ index: Record) -> String {
        guard !isInMemory else { return index["bucket_count"].map { " WITH (BUCKET_COUNT = \($0))" } ?? "" }
        var options: [String] = []
        switch kind(index) {
        case .clusteredColumnstore, .columnstore:
            if let delay = index["compression_delay"], delay != "0" { options.append("COMPRESSION_DELAY = \(delay)") }
        default:
            if Self.isOn(index, "is_padded") { options.append("PAD_INDEX = ON") }
            if let factor = index["fill_factor"], factor != "0" { options.append("FILLFACTOR = \(factor)") }
            if Self.isOn(index, "ignore_dup_key") { options.append("IGNORE_DUP_KEY = ON") }
            if Self.isOn(index, "no_recompute") { options.append("STATISTICS_NORECOMPUTE = ON") }
            if index["allow_row_locks"] == "0" { options.append("ALLOW_ROW_LOCKS = OFF") }
            if index["allow_page_locks"] == "0" { options.append("ALLOW_PAGE_LOCKS = OFF") }
            if Self.isOn(index, "optimize_for_sequential_key") { options.append("OPTIMIZE_FOR_SEQUENTIAL_KEY = ON") }
        }
        if let compression = compression(index) { options.append(compression) }
        return options.isEmpty ? "" : " WITH (\(options.joined(separator: ", ")))"
    }

    /// What a key says after its name.
    private func key(_ index: Record) -> String {
        let how = kind(index) == .hash ? "NONCLUSTERED HASH" : kind(index) == .clustered ? "CLUSTERED" : "NONCLUSTERED"
        return "\(Self.isOn(index, "is_primary_key") ? "PRIMARY KEY" : "UNIQUE") \(how) \(list(keys(of: index), hasOrder: true))"
    }

    /// The columns a columnstore index is ordered by, which SQL Server 2022 brought.
    private func columnstoreKeys(_ index: Record) -> [Record] {
        columns(of: index).filter { ($0["column_store_order_ordinal"] ?? "0") != "0" }
            .sorted { Int($0["column_store_order_ordinal"] ?? "") ?? 0 < Int($1["column_store_order_ordinal"] ?? "") ?? 0 }
    }

    private func columnstoreOrder(_ index: Record) -> String {
        let ordered = columnstoreKeys(index)
        return ordered.isEmpty ? "" : " ORDER " + list(ordered)
    }

    /// The statement that makes an index; nil for one of a kind that is not written.
    private func statement(_ index: Record) -> String? {
        let (own, filter) = (Self.quoted(index["name"]), index["filter_definition"].map { " WHERE \($0)" } ?? "")
        let end = options(index) + space(index)
        switch kind(index) {
        case .clustered, .nonclustered:
            let included = included(in: index)
            return "CREATE \(Self.isOn(index, "is_unique") ? "UNIQUE " : "")\(kind(index) == .clustered ? "CLUSTERED" : "NONCLUSTERED") INDEX \(own) ON \(name) "
                + list(keys(of: index), hasOrder: true) + (included.isEmpty ? "" : " INCLUDE \(list(included))") + filter + end
        case .clusteredColumnstore: return "CREATE CLUSTERED COLUMNSTORE INDEX \(own) ON \(name)" + columnstoreOrder(index) + end
        case .columnstore:
            return "CREATE NONCLUSTERED COLUMNSTORE INDEX \(own) ON \(name) \(list(included(in: index)))" + columnstoreOrder(index) + filter + end
        case .xml:
            // 2 and 3 are selective ones, of paths that are not read.
            guard ["0", "1"].contains(index["xml_index_type"]) else { return nil }
            guard let primary = index["primary_xml_index"], let use = index["secondary_type_desc"] else {
                return "CREATE PRIMARY XML INDEX \(own) ON \(name) \(list(columns(of: index)))\(options(index))"
            }
            return "CREATE XML INDEX \(own) ON \(name) \(list(columns(of: index))) USING XML INDEX \(Self.quoted(primary)) FOR \(use)\(options(index))"
        case .heap, .hash, nil: return nil
        }
    }

    /// An index of a table in memory, which is made with the table.
    private func inline(_ index: Record) -> String? {
        let start = "INDEX \(Self.quoted(index["name"])) \(Self.isOn(index, "is_unique") ? "UNIQUE " : "")"
        switch kind(index) {
        case .nonclustered: return start + "NONCLUSTERED \(list(keys(of: index), hasOrder: true))"
        case .hash: return start + "NONCLUSTERED HASH \(list(keys(of: index)))\(options(index))"
        case .clusteredColumnstore: return start + "CLUSTERED COLUMNSTORE"
        default: return nil
        }
    }

    /// Not a heap, nor the one the server makes for a graph table.
    private var ownIndexes: [Record] {
        let isGraph = Self.isOn(parts.table, "is_node") || Self.isOn(parts.table, "is_edge")
        return parts.indexes.filter { kind($0) != .heap && !(isGraph && $0["name"]?.hasPrefix("GRAPH_UNIQUE_INDEX_") == true) }
    }
    private func isWritten(_ index: Record) -> Bool { index["constraint_name"] != nil || (isInMemory ? inline(index) : statement(index)) != nil }
    private var constraintIndexes: [Record] { parts.indexes.filter { $0["constraint_name"] != nil } }
    /// Those that stand by themselves, the clustered one first, as the others are built again when it is made.
    private var plainIndexes: [Record] {
        let plain = ownIndexes.filter { $0["constraint_name"] == nil }
        func isClustered(_ index: Record) -> Bool { [.clustered, .clusteredColumnstore].contains(kind(index)) }
        return plain.filter(isClustered) + plain.filter { !isClustered($0) }
    }

    // MARK: Constraints

    private func check(_ check: Record) -> String {
        "CHECK \(Self.isOn(check, "is_not_for_replication") ? "NOT FOR REPLICATION " : "")\(check["definition"] ?? "")"
    }

    /// Nil for one whose other table the login may not see.
    private func reference(_ key: Record) -> String? {
        guard let table = key["table_name"], let schema = key["schema_name"] else { return nil }
        let columns = parts.foreignKeyColumns[key["object_id"] ?? ""] ?? []
        guard !columns.contains(where: { $0["referenced"] == nil }) else { return nil }
        func action(_ event: String, _ action: String?) -> String {
            guard let action, action != "NO_ACTION" else { return "" }
            return " ON \(event) \(action.replacingOccurrences(of: "_", with: " "))"
        }
        return "FOREIGN KEY \(list(columns)) REFERENCES \(SQLServerConnection.qualified(schema, table)) "
            + "(\(columns.map { Self.quoted($0["referenced"]) }.joined(separator: ", ")))" + action("DELETE", key["on_delete"]) + action("UPDATE", key["on_update"])
            + (Self.isOn(key, "is_not_for_replication") ? " NOT FOR REPLICATION" : "")
    }

    /// Whether it is to another table's key or unique index that is off: the server keeps such a foreign key, but makes none.
    private func refersToDisabled(_ key: Record) -> Bool {
        Self.isOn(key, "key_index_is_disabled") && !(key["schema_name"] == parts.schema && key["table_name"] == parts.name)
    }
    private func writtenReference(_ key: Record) -> String? { refersToDisabled(key) ? nil : reference(key) }

    /// Adds a check to a table with rows. The server looks at a row only when it is written, so it trusts a check on the time, or by a function,
    /// that an old row no longer fits. Whether all do is known only when this runs.
    private func addAfterRows(check: Record, to script: inout SQLServerScript) {
        let own = Self.quoted(check["name"])
        script.add("ALTER TABLE \(name) WITH NOCHECK ADD CONSTRAINT \(own) \(self.check(check))")
        let message = SQLServerDriver.quoted("Rows do not fit the check \(check["name"] ?? ""). It is on for new ones, but not trusted.", prefix: "N")
        script.add(
            "IF EXISTS (SELECT 1 FROM \(name) WHERE NOT (\(check["definition"] ?? ""))) PRINT \(message)\nELSE ALTER TABLE \(name) WITH CHECK CHECK CONSTRAINT \(own)")
    }

    /// Adds a check or a foreign key as it is now: rows from before it may never have been checked, and it can be switched off.
    private func add(_ constraint: Record, _ definition: String, to script: inout SQLServerScript) {
        let own = Self.quoted(constraint["name"])
        script.add("ALTER TABLE \(name) WITH \(Self.isOn(constraint, "is_not_trusted") ? "NOCHECK" : "CHECK") ADD CONSTRAINT \(own) \(definition)")
        if Self.isOn(constraint, "is_disabled") { script.add("ALTER TABLE \(name) NOCHECK CONSTRAINT \(own)") }
    }

    // MARK: The table

    private var tableStatement: String {
        var lines = parts.ownColumns.map(definition)
        if let start = parts.table["period_start"], let end = parts.table["period_end"] {
            lines.append("PERIOD FOR SYSTEM_TIME (\(Self.quoted(start)), \(Self.quoted(end)))")
        }
        for index in constraintIndexes { lines.append("CONSTRAINT \(Self.quoted(index["constraint_name"])) \(key(index))\(options(index))\(space(index))") }
        if isInMemory { lines += plainIndexes.compactMap(inline) }

        var options: [String] = []
        if isInMemory { options += ["MEMORY_OPTIMIZED = ON", "DURABILITY = \(parts.table["durability_desc"] ?? "SCHEMA_AND_DATA")"] }
        let heap = parts.indexes.first { kind($0) == .heap }
        if let heap, let compression = compression(heap) { options.append(compression) }
        if parts.table["temporal_type"] == "2", parts.table["period_start"] != nil, let history = parts.table["history_name"] {
            var versioning = "HISTORY_TABLE = \(SQLServerConnection.qualified(parts.table["history_schema"], history))"
            if let period = parts.table["history_retention_period"], period != "-1", let unit = parts.table["history_retention_period_unit_desc"] {
                versioning += ", HISTORY_RETENTION_PERIOD = \(period) \(unit)"
            }
            options.append("SYSTEM_VERSIONING = ON (\(versioning))")
        }
        let graph = Self.isOn(parts.table, "is_node") ? " AS NODE" : Self.isOn(parts.table, "is_edge") ? " AS EDGE" : ""
        var statement = "CREATE TABLE \(name)" + (lines.isEmpty ? "" : " (\n    \(lines.joined(separator: ",\n    "))\n)") + graph
        // A clustered index says for itself where the table is. One of a graph's edges can have no columns to say where.
        if let heap { statement += space(heap) }
        if let lob = parts.table["lob_space"], !Self.isOn(parts.table, "lob_is_default"), parts.table["lob_space_type"] == "FG", parts.table["is_filetable"] != "1" { statement += " TEXTIMAGE_ON \(Self.quoted(lob))" }
        return statement + (options.isEmpty ? "" : "\nWITH (\(options.joined(separator: ", ")))")
    }

    /// What the table has that is not written, for the reader of its DDL to know.
    var leftOut: [String] { leftOut(withCompression: true) }

    func leftOut(withCompression: Bool) -> [String] {
        var notes: [String] = []
        if parts.about["sees_all"] == "0" { notes.append("This login may not see all of this definition. Parts of it can be missing.") }
        for column in parts.ownColumns where Self.isOn(column, "type_is_hidden") {
            notes.append("The column \(column["name"] ?? "") has a type this login may not see. What is written is the type it is made from, if any.")
        }
        for name in columnsOfHiddenExpressions {
            notes.append("Not written: that the column \(name) is computed, with an expression this login may not see.")
        }
        // A name the login may not see is NULL.
        for column in parts.ownColumns where column["encryption_type"] != nil && column["encryption_key"] == nil {
            notes.append("Not written: that the column \(column["name"] ?? "") is encrypted, with a key this login may not see.")
        }
        for column in parts.ownColumns where !["0", nil].contains(column["xml_collection_id"]) && column["xml_collection"] == nil {
            notes.append("Not written: the schema collection of the column \(column["name"] ?? ""), which this login may not see.")
        }
        if parts.table["temporal_type"] == "2", parts.table["history_name"] == nil {
            notes.append("Not written: that it is versioned, with a history table this login may not see.")
        }
        for index in plainIndexes where !isWritten(index) {
            notes.append("Not written: the \((index["type_desc"] ?? "").lowercased()) index \(index["name"] ?? "").")
        }
        for index in parts.indexes where withCompression && index["compression"] != index["most_compression"] {
            notes.append("Not written: the compression of \(index["name"].map { "the index \($0)" } ?? "the table"), which differs between its partitions.")
        }
        for key in parts.foreignKeys where reference(key) == nil {
            notes.append("Not written: the foreign key \(key["name"] ?? ""), to a table this login may not see.")
        }
        for key in parts.foreignKeys where reference(key) != nil && refersToDisabled(key) {
            notes.append("Not written: the foreign key \(key["name"] ?? ""), as the index \(key["key_index"] ?? "") of \(key["table_name"] ?? "") that it needs is disabled.")
        }
        for trigger in parts.triggers where trigger["definition"] != nil && named(trigger: trigger).isRenamed == false {
            notes.append(SQLServerScript.unrenamed(trigger["name"] ?? ""))
        }
        for trigger in parts.triggers where trigger["definition"] == nil {
            let reason = trigger["is_encrypted"] == "1" ? "which is encrypted" : "whose text the server does not give"
            notes.append("Not written: the trigger \(trigger["name"] ?? ""), \(reason).")
        }
        if parts.about["fulltext_indexes"] != "0" { notes.append("Not written: its full-text index.") }
        if parts.about["edge_constraints"] != "0" { notes.append("Not written: its edge constraints.") }
        if let ledger = parts.table["ledger_type"], ledger != "0" { notes.append("Not written: that it is a ledger table.") }
        if parts.columns.contains(where: { Self.isOn($0, "is_filestream") }) { notes.append("Not written: that it keeps values in FILESTREAM.") }
        // A comment ends with its line.
        return notes.map { $0.split(whereSeparator: \.isNewline).joined(separator: " ") }
    }

    /// What makes the indexes of a view again, each statement a batch: changing the view drops them. Throws where one could not be written.
    func viewIndexes() throws -> [String] {
        let name = parts.name
        guard plainIndexes.allSatisfy({ isWritten($0) && $0["compression"] == $0["most_compression"] }), parts.about["fulltext_indexes"] == "0" else {
            throw DatabaseError(
                kind: .query, message: "\(name) has an index that cannot be made again here, and changing the view would drop it.")
        }
        guard plainIndexes.isEmpty || parts.about["index_extras"] == "0" else {
            throw DatabaseError(
                kind: .query, message: "\(name) has statistics of its own, or extended properties on its indexes. Changing the view would drop "
                    + "them, and they cannot be made again here.")
        }
        var script = SQLServerScript()
        plainIndexes.compactMap(statement).forEach { script.add($0) }
        // Only now: none can be made once the clustered one is disabled.
        for index in plainIndexes {
            if Self.isOn(index, "is_disabled") { script.add("ALTER INDEX \(Self.quoted(index["name"])) ON \(self.name) DISABLE") }
            script.add(comment: index["comment"], on: [("SCHEMA", parts.schema), ("VIEW", name), ("INDEX", index["name"] ?? "")])
        }
        return script.batches
    }

    var script: String {
        var script = SQLServerScript()
        addTable(to: &script)
        addRest(to: &script)
        return script.text
    }

    /// The table with its columns and keys. `guards` has nothing after it run where it could not be made: `sqlcmd` goes on, and the rows would
    /// go to one that was there.
    func addTable(to script: inout SQLServerScript, guards: Bool = false) {
        script.add(tableStatement)
        if guards {
            script.endBatch()
            script.add("IF @@ERROR <> 0 SET NOEXEC ON")
            script.endBatch()
        }
        if let escalation = parts.table["lock_escalation_desc"], escalation != "TABLE" { script.add("ALTER TABLE \(name) SET (LOCK_ESCALATION = \(escalation))") }
    }

    /// One that is off, and so the table can have rows that it would refuse: repeated values, or ones too long for it.
    private func isOffForRows(_ index: Record) -> Bool { Self.isOn(index, "is_disabled") && kind(index) == .nonclustered }
    private var indexesBeforeRows: [Record] {
        isInMemory ? [] : plainIndexes.filter { [.clustered, .clusteredColumnstore].contains(kind($0)) || isOffForRows($0) }
    }

    /// Those to one of the table's own that is off. They are made while it is on, and are switched off with it.
    private var keysBeforeRows: [Record] {
        let off = Set((isInMemory ? [] : ownIndexes.filter(isOffForRows)).compactMap { $0["index_id"] })
        return parts.foreignKeys.filter { $0["schema_name"] == parts.schema && $0["table_name"] == parts.name && off.contains($0["key_index_id"] ?? "") }
    }

    /// Those that are off are made and switched off while there are no rows for them to refuse. The clustered one is before them, as
    /// making it builds the others again.
    func addIndexesBeforeRows(to script: inout SQLServerScript) {
        indexesBeforeRows.compactMap(statement).forEach { script.add($0) }
        guard !isInMemory else { return }
        for key in keysBeforeRows { if let reference = writtenReference(key) { add(key, reference, to: &script) } }
        for index in ownIndexes where isOffForRows(index) { script.add("ALTER INDEX \(Self.quoted(index["name"])) ON \(name) DISABLE") }
    }

    /// The indexes, the constraints that are added later, the comments and the triggers: for a view as well, which has some of them.
    /// `isAfterRows` leaves out what `addIndexesBeforeRows` made.
    func addRest(to script: inout SQLServerScript, isAfterRows: Bool = false) {
        let made = isAfterRows ? Set(indexesBeforeRows.compactMap { $0["index_id"] }) : []
        if !isInMemory { plainIndexes.filter { !made.contains($0["index_id"] ?? "") }.compactMap(statement).forEach { script.add($0) } }
        for check in parts.checks where check["definition"] != nil {
            if isAfterRows && !Self.isOn(check, "is_not_trusted") { addAfterRows(check: check, to: &script) } else { add(check, self.check(check), to: &script) }
        }
        let there = isAfterRows ? Set(keysBeforeRows.compactMap { $0["object_id"] }) : []
        for key in parts.foreignKeys where !there.contains(key["object_id"] ?? "") { if let reference = writtenReference(key) { add(key, reference, to: &script) } }
        let written = ownIndexes.filter(isWritten)
        for column in parts.ownColumns {
            // The older way to have a default or a check, made once and bound to many columns.
            for (what, procedure) in [("bound_default", "sp_bindefault"), ("bound_rule", "sp_bindrule")] {
                guard let bound = column[what], let schema = column[what + "_schema"] else { continue }
                func text(_ value: String) -> String { SQLServerDriver.quoted(value, prefix: "N") }
                script.add("EXEC sys.\(procedure) \(text(SQLServerConnection.qualified(schema, bound))), \(text(name + "." + Self.quoted(column["name"])))")
            }
        }
        for index in written where Self.isOn(index, "is_disabled") && !(isAfterRows && isOffForRows(index)) { script.add("ALTER INDEX \(Self.quoted(index["name"])) ON \(name) DISABLE") }

        let place = [("SCHEMA", parts.schema), (parts.isView ? "VIEW" : "TABLE", parts.name)]
        // A view's own is with its definition.
        if !parts.isView { script.add(comment: parts.about["comment"], on: place) }
        for column in parts.ownColumns { script.add(comment: column["comment"], on: place + [("COLUMN", column["name"] ?? "")]) }
        for index in written {
            script.add(comment: index["constraint_comment"], on: place + [("CONSTRAINT", index["constraint_name"] ?? "")])
            script.add(comment: index["comment"], on: place + [("INDEX", index["name"] ?? "")])
        }
        for constraint in parts.checks + parts.foreignKeys.filter({ writtenReference($0) != nil }) {
            script.add(comment: constraint["comment"], on: place + [("CONSTRAINT", constraint["name"] ?? "")])
        }
        for note in leftOut { script.add(note: note) }

        for trigger in parts.triggers {
            guard let own = trigger["name"], let definition = named(trigger: trigger).text else { continue }
            script.add(module: definition, trigger)
            if Self.isOn(trigger, "is_disabled") { script.add("DISABLE TRIGGER \(SQLServerConnection.qualified(parts.schema, own)) ON \(name)") }
            script.add(comment: trigger["comment"], on: place + [("TRIGGER", own)])
        }
    }

    /// With the names of now, unless they could not be put in it.
    private func named(trigger: Record) -> (text: String?, isRenamed: Bool) {
        guard let made = trigger["definition"] else { return (nil, false) }
        let renamed = SQLServerScript.renamed(trigger: made, to: (parts.schema, trigger["name"] ?? ""), on: parts.name)
        return ((renamed ?? made).trimmingCharacters(in: .whitespacesAndNewlines), renamed != nil)
    }

    // MARK: Describing

    var description: TableDescription {
        var description = TableDescription(columns: parts.ownColumns.map(column))
        for index in constraintIndexes {
            let key = TableDescription.Key(
                name: index["constraint_name"] ?? "", columns: keys(of: index).compactMap { $0["name"] }, definition: key(index) + options(index),
                comment: index["constraint_comment"].flatMap { $0.isEmpty ? nil : $0 })
            if Self.isOn(index, "is_primary_key") { description.primaryKey = key } else { description.uniqueConstraints.append(key) }
        }
        description.checks = parts.checks.map {
            .init(
                name: $0["name"] ?? "", expression: Self.bare($0["definition"] ?? ""), isEnforced: !Self.isOn($0, "is_disabled"), definition: check($0),
                comment: $0["comment"])
        }
        description.foreignKeys = parts.foreignKeys.compactMap { key in
            guard let definition = reference(key) else { return nil }
            let columns = parts.foreignKeyColumns[key["object_id"] ?? ""] ?? []
            func action(_ name: String) -> String { (key[name] ?? "NO_ACTION").replacingOccurrences(of: "_", with: " ") }
            return .init(
                name: key["name"] ?? "", columns: columns.compactMap { $0["name"] }, referencedSchema: key["schema_name"],
                referencedTable: key["table_name"] ?? "", referencedColumns: columns.compactMap { $0["referenced"] }, onDelete: action("on_delete"),
                onUpdate: action("on_update"), isEnforced: !Self.isOn(key, "is_disabled"), definition: definition, comment: key["comment"])
        }
        description.indexes = ownIndexes.map { index in
            let isColumnstore = kind(index) == .columnstore
            // One of the whole table has only the columns it is ordered by, so that it does not go along with any other.
            let isWhole = kind(index) == .clusteredColumnstore
            let ordered = isColumnstore ? [] : isWhole ? columnstoreKeys(index) : keys(of: index)
            func isPseudo(_ name: String) -> Bool { SQLServerDriver.graphColumns.contains(name) && !parts.ownColumns.contains { $0["name"] == name } }
            let end = (options(index) + space(index)).trimmingCharacters(in: .whitespaces)
            return .init(
                name: index["name"] ?? "",
                parts: (ordered.isEmpty && !isWhole ? columns(of: index).filter { !Self.isOn($0, "is_included_column") || isColumnstore } : ordered).map {
                    let name = $0["name"] ?? ""
                    return .init(isPseudo(name) ? .expression(name) : .column(name), isDescending: Self.isOn($0, "is_descending_key"))
                },
                includedColumns: isColumnstore || isWhole ? [] : included(in: index).compactMap { $0["name"] }, isUnique: Self.isOn(index, "is_unique"),
                method: (index["type_desc"] ?? "").lowercased(), predicate: index["filter_definition"].map(Self.bare),
                constraint: index["constraint_name"], comment: index["comment"], definition: isInMemory ? inline(index) : statement(index),
                attributes: end.isEmpty ? nil : end,
                isInUse: !Self.isOn(index, "is_disabled"))
        }
        description.triggers = parts.triggers.map {
            .init(name: $0["name"] ?? "", definition: named(trigger: $0).text ?? "", isEnabled: !Self.isOn($0, "is_disabled"),
                settings: SQLServerScript.settings($0), comment: $0["comment"])
        }
        description.comment = parts.about["comment"]
        if let first = parts.indexes.first(where: { ["0", "1"].contains($0["index_id"]) }), let space = first["space_name"] {
            description.options = [.init(id: "filegroup", label: first["space_type"] == "PS" ? "Partition Scheme" : "Filegroup", value: space)]
        }
        description.details = details
        if isInMemory { description.fixedReason = "A memory-optimized table cannot be changed here: SQL Server does not change one in a transaction." }
        return description
    }

    /// What the server takes away along with a part that is made again.
    private var details: [TableDescription.Detail] {
        typealias Detail = TableDescription.Detail
        var details: [Detail] = []
        if parts.about["sees_all"] == "0" { details.append(Detail(kind: SQLServerDriver.Details.hidden, part: parts.name)) }
        if let collation = parts.about["collation"] { details.append(Detail(kind: SQLServerDriver.Details.collation, part: collation)) }
        for constraint in parts.checks + parts.foreignKeys where Self.isOn(constraint, "is_not_trusted") {
            details.append(Detail(kind: SQLServerDriver.Details.untrusted, part: constraint["name"] ?? ""))
        }
        for index in ownIndexes where index["compression"] != index["most_compression"] {
            details.append(Detail(kind: SQLServerDriver.Details.compression, part: index["name"] ?? ""))
        }
        for column in parts.ownColumns {
            for what in ["default", "rule"] {
                guard let bound = column["bound_" + what], let schema = column["bound_\(what)_schema"] else { continue }
                details.append(
                    Detail(kind: SQLServerDriver.Details.bound, part: column["name"] ?? "", values: [
                        "what": what, "name": SQLServerConnection.qualified(schema, bound),
                    ]))
            }
        }
        details += parts.permissions.map { Detail(kind: SQLServerDriver.Details.permission, part: $0["name"] ?? "", values: $0) }
        details += parts.properties.map { Detail(kind: SQLServerDriver.Details.property, part: $0["part"] ?? "", values: $0) }
        for row in parts.statistics {
            let (name, column) = (row["name"] ?? "", row["column_name"] ?? "")
            if let last = details.last, last.kind == SQLServerDriver.Details.statistics, last.part == name {
                details[details.count - 1].columns.append(column)
            } else {
                details.append(Detail(
                    kind: SQLServerDriver.Details.statistics, part: name, columns: [column],
                    values: row.filter { ["no_recompute", "is_incremental", "filter_definition"].contains($0.key) }))
            }
        }
        return details
    }

    private func column(_ column: Record) -> TableDescription.Column {
        let attributes = attributes(column).joined(separator: " ")
        // Not `always`: SQL Server does refuse a value for one, but takes it with `IDENTITY_INSERT` on and not by a word in the INSERT.
        let generation: TableDescription.Column.Generation? =
            column["computed_definition"].map { .expression(Self.bare($0), isStored: Self.isOn(column, "is_persisted")) }
            ?? (column["seed"] == nil ? nil : .identity(always: false))
        return .init(
            name: column["name"] ?? "", type: type(column), isNullable: Self.isOn(column, "is_nullable"),
            defaultValue: column["default_definition"].map(Self.bare), generation: generation, collation: collation(column), comment: column["comment"],
            attributes: attributes.isEmpty ? nil : attributes, defaultName: column["default_name"])
    }
}
