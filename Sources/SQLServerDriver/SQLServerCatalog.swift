import DatabaseDriver
import Foundation

/// What a database holds and what its tables are made of, from the `sys` catalog.
///
/// The catalog shows a login only what it has a right to, and leaves out the rest without an error. A definition it may not see is NULL.
/// The views are read whole and by name where newer servers have columns that older ones lack. The tree is there for any server, the
/// details and the DDL for SQL Server 2016 and newer.
extension SQLServerConnection {
    typealias Record = [String: String]

    // MARK: The tree

    /// Reads what is not committed yet as well: else a change to one table that another session has not committed would
    /// keep the whole database from being read. That works only without the server's functions and without definitions, which wait
    /// for the lock all the same.
    ///
    /// Not the server's own functions and procedures, as there are thousands, nor anything it put beside the user's own, but in its own databases.
    func catalog() async throws -> [CatalogNode] {
        func listed(_ types: String) -> String {
            """
            (o.schema_id in (3, 4) and o.type = 'V' or o.schema_id not in (3, 4) and (o.is_ms_shipped = 0 or @own = 1)) and o.type in (\(types))
            """
        }
        let relations = "'U', 'V'", routines = "'P', 'PC', 'FN', 'FS', 'IF', 'TF', 'FT'"
        let type = "coalesce(t.name, b.name) type_name, t.is_user_defined, t.schema_id type_schema, c.max_length, c.precision, c.scale"
        let types = Self.types
        let results = try await read(
            """
            set transaction isolation level read uncommitted;
            declare @own bit = case when db_name() in ('master', 'model', 'msdb', 'tempdb') then 1 else 0 end;
            select schema_id, name from sys.schemas order by name;
            select o.object_id, o.schema_id, o.name, rtrim(o.type) type from sys.all_objects o
            where \(listed(relations + ", " + routines)) order by o.name;
            select c.object_id, c.name, \(type)
            from sys.all_columns c join sys.all_objects o on o.object_id = c.object_id \(types)
            where \(listed(relations)) order by c.object_id, c.column_id;
            select c.object_id, c.parameter_id, c.name, c.is_output, c.is_readonly, \(type), c.is_cursor_ref
            from sys.all_parameters c join sys.all_objects o on o.object_id = c.object_id \(types)
            where \(listed(routines)) order by c.object_id, c.parameter_id;
            """)
        guard results.count == 4 else { throw Self.unreadable }
        let schemas = results[0].rows
        let schemaNames = Dictionary(schemas.map { ($0[0], $0[1]) }, uniquingKeysWith: { $1 })
        func declared(_ row: ArraySlice<String?>) -> String {
            let row = Array(row)
            return SQLServerType(
                name: row[0] ?? SQLServerType.hidden, schema: row[1] == "1" ? schemaNames[row[2]] ?? nil : nil, maxLength: row[3].flatMap(Int.init) ?? 0,
                precision: row[4].flatMap(Int.init) ?? 0, scale: row[5].flatMap(Int.init) ?? 0
            ).written
        }
        let columns = Dictionary(grouping: results[2].rows) { $0[0] }
        let parameters = Dictionary(grouping: results[3].rows) { $0[0] }
        var nodes: [String?: [CatalogNode]] = [:]
        for row in results[1].rows {
            guard let name = row[2], let kind = Self.kinds[row[3] ?? ""] else { continue }
            let node: CatalogNode
            if kind.isRoutine {
                let all = parameters[row[0]] ?? []
                // A scalar function gives back its parameter 0.
                let returned = all.first { $0[1] == "0" }.map { declared($0[5...]) }
                let taken = all.filter { $0[1] != "0" }.map { row in
                    // A cursor is an int to the catalog.
                    RoutineParameter(
                        name: row[2], type: row[11] == "1" ? "cursor" : declared(row[5...]) + (row[4] == "1" ? " READONLY" : ""), mode: row[3] == "1" ? "OUTPUT" : nil)
                }
                node = CatalogNode(
                    name: name, kind: kind.rawValue, detail: kind == .procedure ? nil : returned ?? "table",
                    signature: taken.map { [$0.name, $0.type, $0.mode].compactMap { $0 }.joined(separator: " ") }.joined(separator: ", "),
                    parameters: taken)
            } else {
                node = CatalogNode(
                    name: name, kind: kind.rawValue,
                    children: (columns[row[0]] ?? []).map { CatalogNode(name: $0[1] ?? "", kind: "column", detail: declared($0[2...])) })
            }
            nodes[row[1], default: []].append(node)
        }
        return schemas.map { CatalogNode(name: $0[1] ?? "", kind: "schema", children: nodes[$0[0]] ?? []) }
    }

    /// Those of `sys.objects.type` that are listed.
    private static let kinds: [String: CatalogObject.Kind] = [
        "U": .table, "V": .view, "P": .procedure, "PC": .procedure, "FN": .function, "FS": .function, "IF": .function, "TF": .function,
        "FT": .function,
    ]

    func databaseChoices() async throws -> [String: [ColumnChoices.TableOption.Value]] {
        let names = try await read("select name from sys.fn_helpcollations() order by name").first?.rows ?? []
        return ["collation": names.compactMap { $0[0].map { .init($0) } }]
    }

    /// A database with one filegroup leaves nothing to choose.
    func columnChoices() async throws -> ColumnChoices {
        let collations = try await databaseChoices()["collation"] ?? []
        let groups = try await read("select name from sys.filegroups where type = 'FG' order by name").first?.rows.compactMap { $0[0] } ?? []
        return ColumnChoices(
            collations: collations.map { .init(name: $0.name, sql: $0.name) },
            tableOptions: groups.count < 2 ? [] : [.init(id: "filegroup", label: "Filegroup", values: groups.map { .init($0) })])
    }

    // MARK: Asking

    /// The type of a column or a parameter `c`: a user's own type is there only for a login with a right on it. For another, `b` has the
    /// type it is made from, or nothing for a type of an assembly or a table.
    private static let types =
        "left join sys.types t on t.user_type_id = c.user_type_id left join sys.types b on b.user_type_id = c.system_type_id"

    static let unreadable = DatabaseError(kind: .query, message: "The server's catalog could not be read.")

    /// In brackets, whatever the name.
    static func bracketed(_ name: String) -> String { "[" + name.replacingOccurrences(of: "]", with: "]]") + "]" }

    static func qualified(_ schema: String?, _ name: String) -> String { (schema.map { bracketed($0) + "." } ?? "") + bracketed(name) }

    static func missing(_ object: CatalogObject) -> DatabaseError {
        var error = DatabaseError(
            kind: .query, message: "There is no \(object.kind.rawValue) \([object.schema, object.name].compactMap { $0 }.joined(separator: ".")).")
        error.isMessageFreeOfValues = true
        return error
    }

    /// The rows by column name, without the ones that are NULL.
    static func records(_ result: QueryResult) -> [Record] {
        let names = result.columns.map(\.name)
        return result.rows.map { row in
            Dictionary(zip(names, row).compactMap { name, value in value.map { (name, $0) } }, uniquingKeysWith: { first, _ in first })
        }
    }

    /// Sets `@id` to the object's, or to NULL.
    static func finding(_ object: CatalogObject) -> String {
        let types = kinds.filter { $0.value == object.kind }.keys.sorted().map { "'\($0)'" }.joined(separator: ", ")
        let schema = object.schema.map { "schema_id(\(SQLServerDriver.quoted($0, prefix: "N")))" } ?? "schema_id()"
        return """
            declare @id int = (select object_id from sys.all_objects
              where name = \(SQLServerDriver.quoted(object.name, prefix: "N")) and schema_id = \(schema) and type in (\(types.isEmpty ? "''" : types)));

            """
    }

    /// What is said of a thing, for a `select`. Class 1 is an object, a column or a constraint, 2 a parameter and 7 an index.
    static func comment(_ kind: Int, _ major: String, _ minor: String = "0") -> String {
        """
        (select convert(nvarchar(max), value) from sys.extended_properties
         where class = \(kind) and major_id = \(major) and minor_id = \(minor) and name = N'MS_Description') comment
        """
    }

    // MARK: Reading a table

    /// A table or a view as the catalog has it.
    struct Parts {
        /// Its name, what the login may see, and what the database gives by default.
        var about: Record
        /// Its row in `sys.tables`; empty for a view.
        var table: Record
        var columns: [Record]
        /// By name, as their numbers are not the same in a copy, but the ones that others are made on first. Its row 0 stands for a table
        /// without a clustered index.
        var indexes: [Record]
        var indexColumns: [String: [Record]]
        var checks: [Record]
        var foreignKeys: [Record]
        var foreignKeyColumns: [String: [Record]]
        var triggers: [Record]
        /// Extended properties other than comments, of all that belongs to the table. Those of a default have its comment too.
        var properties: [Record]
        /// On its columns.
        var permissions: [Record]
        /// Those a user made, with a row for each of their columns.
        var statistics: [Record]

        var schema: String { about["schema_name"] ?? "" }
        var name: String { about["name"] ?? "" }
        var isView: Bool { about["type"] == "V" }
        /// Not those a graph or a ledger table has for the server. `generated_always_type` is 1 and 2 for a period, and more for a ledger.
        var ownColumns: [Record] { columns.filter { $0["graph_type"] == nil && ["0", "1", "2", nil].contains($0["generated_always_type"]) } }
    }

    func parts(of object: CatalogObject) async throws -> Parts {
        guard !isBefore2016 else {
            throw DatabaseError(kind: .query, message: "The details of a table or a view can be read from SQL Server 2016 and newer only.")
        }
        let results = try await read(
            Self.finding(object) + """
                select o.name, rtrim(o.type) type, s.name schema_name, convert(nvarchar(128), databasepropertyex(db_name(), 'Collation')) collation,
                       has_perms_by_name(quotename(s.name) + N'.' + quotename(o.name), 'OBJECT', 'VIEW DEFINITION') sees_all,
                       (select count(*) from sys.fulltext_indexes where object_id = @id) fulltext_indexes,
                       (select count(*) from sys.objects where parent_object_id = @id and type = 'EC') edge_constraints,
                       (select count(*) from sys.stats where object_id = @id and user_created = 1)
                       + (select count(*) from sys.extended_properties where class = 7 and major_id = @id and name <> N'MS_Description') index_extras, \(Self.comment(1, "@id"))
                from sys.all_objects o join sys.schemas s on s.schema_id = o.schema_id where o.object_id = @id;

                select t.*, h.name history_name, hs.name history_schema, l.name lob_space, l.is_default lob_is_default, l.type lob_space_type,
                       (select c.name from sys.columns c join sys.periods p on p.object_id = c.object_id and p.start_column_id = c.column_id
                        where p.object_id = t.object_id) period_start,
                       (select c.name from sys.columns c join sys.periods p on p.object_id = c.object_id and p.end_column_id = c.column_id
                        where p.object_id = t.object_id) period_end
                from sys.tables t left join sys.tables h on h.object_id = t.history_table_id left join sys.schemas hs on hs.schema_id = h.schema_id
                left join sys.data_spaces l on l.data_space_id = t.lob_data_space_id
                where t.object_id = @id;

                select c.*, coalesce(t.name, b.name) type_name, b.name base_name, case when t.is_user_defined = 1 then ts.name end type_schema,
                       case when t.user_type_id is null then 1 else 0 end type_is_hidden,
                       case when c.default_object_id <> isnull(t.default_object_id, 0) then bd.name end bound_default, bds.name bound_default_schema,
                       case when c.rule_object_id <> isnull(t.rule_object_id, 0) then br.name end bound_rule, brs.name bound_rule_schema, dc.name default_name,
                       dc.definition default_definition, cc.definition computed_definition, cc.is_persisted,
                       convert(nvarchar(40), ic.seed_value) seed, convert(nvarchar(40), ic.increment_value) increment, ic.is_not_for_replication,
                       mc.masking_function, ek.name encryption_key, xs.name xml_schema, xc.name xml_collection, \(Self.comment(1, "@id", "c.column_id"))
                from sys.all_columns c \(Self.types) left join sys.schemas ts on ts.schema_id = t.schema_id
                left join sys.objects bd on bd.object_id = c.default_object_id and bd.parent_object_id = 0
                left join sys.schemas bds on bds.schema_id = bd.schema_id
                left join sys.objects br on br.object_id = c.rule_object_id left join sys.schemas brs on brs.schema_id = br.schema_id
                left join sys.default_constraints dc on dc.parent_object_id = c.object_id and dc.parent_column_id = c.column_id
                left join sys.computed_columns cc on cc.object_id = c.object_id and cc.column_id = c.column_id
                left join sys.identity_columns ic on ic.object_id = c.object_id and ic.column_id = c.column_id
                left join sys.masked_columns mc on mc.object_id = c.object_id and mc.column_id = c.column_id and mc.is_masked = 1
                left join sys.column_encryption_keys ek on ek.column_encryption_key_id = c.column_encryption_key_id
                left join sys.xml_schema_collections xc on xc.xml_collection_id = c.xml_collection_id and c.xml_collection_id > 0
                left join sys.schemas xs on xs.schema_id = xc.schema_id
                where c.object_id = @id order by c.column_id;

                select i.*, k.name constraint_name, d.name space_name, d.type space_type, d.is_default space_is_default,
                       p.least compression, p.most most_compression, st.no_recompute, convert(varchar(20), h.bucket_count) bucket_count,
                       x.secondary_type_desc, x.xml_index_type, px.name primary_xml_index,
                       coalesce((select convert(nvarchar(max), value) from sys.extended_properties where class = 1 and major_id = k.object_id
                                 and minor_id = 0 and name = N'MS_Description'), '') constraint_comment, \(Self.comment(7, "@id", "i.index_id"))
                from sys.indexes i
                left join sys.key_constraints k on k.parent_object_id = i.object_id and k.unique_index_id = i.index_id
                left join sys.data_spaces d on d.data_space_id = i.data_space_id
                left join sys.stats st on st.object_id = i.object_id and st.stats_id = i.index_id
                left join sys.hash_indexes h on h.object_id = i.object_id and h.index_id = i.index_id
                left join sys.xml_indexes x on x.object_id = i.object_id and x.index_id = i.index_id
                left join sys.xml_indexes px on px.object_id = i.object_id and px.index_id = x.using_xml_index_id
                outer apply (select min(data_compression_desc) least, max(data_compression_desc) most from sys.partitions
                             where object_id = i.object_id and index_id = i.index_id) p
                where i.object_id = @id and i.is_hypothetical = 0
                order by case when i.index_id < 2 then 0 when x.using_xml_index_id is null then 1 else 2 end, i.name;

                select ic.*, c.name from sys.index_columns ic join sys.columns c on c.object_id = ic.object_id and c.column_id = ic.column_id
                where ic.object_id = @id order by ic.index_id, ic.key_ordinal, ic.index_column_id;

                select c.name, c.definition, c.is_disabled, c.is_not_trusted, c.is_not_for_replication, \(Self.comment(1, "c.object_id"))
                from sys.check_constraints c where c.parent_object_id = @id order by c.name;

                select f.object_id, f.name, f.key_index_id, s.name schema_name, t.name table_name, f.is_disabled, f.is_not_trusted, f.is_not_for_replication,
                       x.name key_index, x.is_disabled key_index_is_disabled, f.delete_referential_action_desc on_delete, f.update_referential_action_desc on_update, \(Self.comment(1, "f.object_id"))
                from sys.foreign_keys f left join sys.tables t on t.object_id = f.referenced_object_id left join sys.schemas s on s.schema_id = t.schema_id
                left join sys.indexes x on x.object_id = f.referenced_object_id and x.index_id = f.key_index_id
                where f.parent_object_id = @id order by f.name;

                select k.constraint_object_id, c.name, r.name referenced
                from sys.foreign_key_columns k join sys.columns c on c.object_id = k.parent_object_id and c.column_id = k.parent_column_id
                left join sys.columns r on r.object_id = k.referenced_object_id and r.column_id = k.referenced_column_id
                where k.parent_object_id = @id order by k.constraint_object_id, k.constraint_column_id;

                select t.name, t.is_disabled, m.definition, m.uses_ansi_nulls, m.uses_quoted_identifier,
                       objectproperty(t.object_id, 'IsEncrypted') is_encrypted, \(Self.comment(1, "t.object_id"))
                from sys.triggers t left join sys.sql_modules m on m.object_id = t.object_id
                where t.parent_class = 1 and t.parent_id = @id order by t.name;

                select e.level, e.part, e.name, e.type, case when e.type in ('binary', 'varbinary') then convert(nvarchar(max), convert(varbinary(8000), e.value), 1)
                         when e.type like '%date%' or e.type = 'time' then convert(nvarchar(max), e.value, 126) else convert(nvarchar(max), e.value) end value,
                       e.precision, e.scale
                from (select case when p.class = 7 then 'INDEX' when p.minor_id > 0 then 'COLUMN' when o.type = 'TR' then 'TRIGGER' else 'CONSTRAINT' end level,
                             coalesce(i.name, c.name, o.name) part, p.name, p.value, convert(nvarchar(128), sql_variant_property(p.value, 'BaseType')) type,
                             convert(int, sql_variant_property(p.value, 'Precision')) precision, convert(int, sql_variant_property(p.value, 'Scale')) scale
                      from sys.extended_properties p left join sys.objects o on p.class = 1 and p.minor_id = 0 and o.object_id = p.major_id
                      left join sys.columns c on p.class = 1 and p.minor_id > 0 and c.object_id = p.major_id and c.column_id = p.minor_id
                      left join sys.indexes i on p.class = 7 and i.object_id = p.major_id and i.index_id = p.minor_id
                      where (p.name <> N'MS_Description' or o.type = 'D')
                        and (o.parent_object_id = @id or (p.major_id = @id and (p.class = 7 or (p.class = 1 and p.minor_id > 0))))) e
                order by e.level, e.part, e.name;

                select c.name, p.state_desc, p.permission_name, u.name grantee, g.name grantor
                from sys.database_permissions p join sys.columns c on c.object_id = p.major_id and c.column_id = p.minor_id
                join sys.database_principals u on u.principal_id = p.grantee_principal_id
                join sys.database_principals g on g.principal_id = p.grantor_principal_id
                where p.class = 1 and p.major_id = @id and p.minor_id > 0 order by c.name, u.name, g.name, p.permission_name;

                select s.name, s.no_recompute, s.is_incremental, s.filter_definition, c.name column_name
                from sys.stats s join sys.stats_columns k on k.object_id = s.object_id and k.stats_id = s.stats_id
                join sys.columns c on c.object_id = k.object_id and c.column_id = k.column_id
                where s.object_id = @id and s.user_created = 1 order by s.name, k.stats_column_id;
                """
        ).map(Self.records)
        guard results.count == 12 else { throw Self.unreadable }
        guard let about = results[0].first else { throw Self.missing(object) }
        return Parts(
            about: about, table: results[1].first ?? [:], columns: results[2], indexes: results[3],
            indexColumns: Dictionary(grouping: results[4]) { $0["index_id"] ?? "" }, checks: results[5], foreignKeys: results[6],
            foreignKeyColumns: Dictionary(grouping: results[7]) { $0["constraint_object_id"] ?? "" }, triggers: results[8], properties: results[9], permissions: results[10],
            statistics: results[11])
    }

    func describe(_ table: CatalogObject) async throws -> TableDescription { SQLServerTableWriter(try await parts(of: table)).description }

    // MARK: Definitions

    /// A view, a function or a procedure as the catalog has it, and its parameters. Throws for one without a definition to show, but
    /// with `takesHidden` only where the login may not see it, and not where there is none to see.
    func module(_ object: CatalogObject, takesHidden: Bool = false) async throws -> (module: Record, parameters: [Record]) {
        guard Self.kinds.values.contains(object.kind) else { throw DatabaseError(kind: .query, message: "SQL Server has no \(object.kind.rawValue)s.") }
        let results = try await read(
            Self.finding(object) + """
                select o.name, s.name schema_name, m.definition, m.uses_ansi_nulls, m.uses_quoted_identifier,
                       objectproperty(@id, 'IsEncrypted') is_encrypted, (select count(*) from sys.crypt_properties where class = 1 and major_id = @id) signatures, case when o.type in ('PC', 'FS', 'FT') then 1 else 0 end is_assembly, \(Self.comment(1, "@id"))
                from sys.all_objects o join sys.schemas s on s.schema_id = o.schema_id left join sys.all_sql_modules m on m.object_id = o.object_id
                where o.object_id = @id;
                select p.name, \(Self.comment(2, "@id", "p.parameter_id")) from sys.all_parameters p where p.object_id = @id and p.parameter_id > 0 order by p.parameter_id;
                """
        ).map(Self.records)
        guard results.count == 2 else { throw Self.unreadable }
        guard let module = results[0].first else { throw Self.missing(object) }
        let isHidden = module["is_assembly"] == "1" || module["is_encrypted"] == "1"
        guard module["definition"] != nil || (takesHidden && isHidden) else {
            let reason =
                module["is_assembly"] == "1"
                ? "is code of an assembly, and has no SQL to show" : module["is_encrypted"] == "1" ? "is encrypted: the server does not give its definition"
                : "has a definition this login may not see"
            throw DatabaseError(kind: .query, message: "\(module["name"] ?? object.name) \(reason).")
        }
        return (module, results[1])
    }

    /// The words a `CREATE` statement has for a kind.
    static func words(for kind: CatalogObject.Kind) -> Set<String> { kind == .procedure ? ["PROC", "PROCEDURE"] : [kind.rawValue.uppercased()] }

    /// What makes an object again. A table comes with its keys, checks, indexes, triggers and comments. What a table refers to, such as
    /// other tables, types and filegroups, must be there. Not written: owners, permissions, extended properties other than comments,
    /// statistics, change tracking and the order of its triggers; and, with a comment that says so, what `SQLServerTableWriter.leftOut` has.
    func ddl(for object: CatalogObject) async throws -> String {
        if object.kind == .table {
            let parts = try await parts(of: object)
            guard parts.table["is_external"] != "1" else {
                throw DatabaseError(kind: .query, message: "\(parts.name) is an external table. Its DDL cannot be written.")
            }
            return SQLServerTableWriter(parts).script
        }
        let (module, parameters) = try await self.module(object)
        let (schema, name, definition) = (module["schema_name"] ?? "", module["name"] ?? "", module["definition"] ?? "")
        var script = SQLServerScript()
        let word = object.kind.rawValue.uppercased()
        let renamed = SQLServerScript.renamed(definition, to: (schema, name), kinds: Self.words(for: object.kind))
        if renamed == nil { script.add(note: SQLServerScript.unrenamed(name)) }
        script.add(module: renamed ?? definition, module)
        script.add(comment: module["comment"], on: [("SCHEMA", schema), (word, name)])
        for parameter in parameters { script.add(comment: parameter["comment"], on: [("SCHEMA", schema), (word, name), ("PARAMETER", parameter["name"] ?? "")]) }
        if object.kind == .view {
            let writer = SQLServerTableWriter(try await parts(of: object))
            writer.addRest(to: &script)
        }
        return script.text
    }
}

/// A type as a column is declared with it.
struct SQLServerType {
    /// Stands for a type the login may not see.
    static let hidden = "(hidden type)"

    var name: String
    /// The schema of one that a user made.
    var schema: String?
    /// In bytes; -1 is `max`.
    var maxLength: Int
    var precision: Int
    var scale: Int

    var written: String {
        if let schema { return SQLServerConnection.qualified(schema, name) }
        let length = maxLength == -1 ? "max" : String(maxLength)
        switch name {
        case "char", "varchar", "binary", "varbinary": return "\(name)(\(length))"
        case "nchar", "nvarchar": return "\(name)(\(maxLength == -1 ? "max" : String(maxLength / 2)))"
        case "decimal", "numeric": return "\(name)(\(precision),\(scale))"
        case "time", "datetime2", "datetimeoffset": return "\(name)(\(scale))"
        // As the results of a query have it.
        case "timestamp": return "rowversion"
        // 8 bytes, and 4 for each number.
        case "vector": return "\(name)(\((maxLength - 8) / 4))"
        default: return name
        }
    }
}
