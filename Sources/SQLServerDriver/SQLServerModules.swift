import DatabaseDriver
import Foundation

// Views, functions and procedures being made, changed and called. The server keeps the text of each as it was written, and `CREATE OR
// ALTER` keeps its permissions, comments and triggers. It has to be alone in its batch, and is all done or not at all.

extension SQLServerDriver {
    public func template(creating kind: CatalogObject.Kind, named name: String) -> String? {
        switch kind {
        case .table, .foreignTable, .materializedView: nil
        case .view: "CREATE VIEW \(name) AS\nSELECT 1 AS id;\n"
        case .function:
            """
            CREATE FUNCTION \(name) (@value int)
            RETURNS int
            AS
            BEGIN
                RETURN @value;
            END;

            """
        case .procedure:
            """
            CREATE PROCEDURE \(name)
                @value int = NULL
            AS
            BEGIN
                SET NOCOUNT ON;
                -- Your code goes here.
            END;

            """
        }
    }

    /// No transaction around it: it could not be in one batch with what starts that.
    public func script(creatingRoutine definition: String) -> TableScript {
        TableScript(statements: [definition.withoutLastSemicolon], isAtomic: true, start: "")
    }

    /// The statement can be a plain `CREATE`, as whoever made it wrote it.
    public func script(changing routine: CatalogObject, to definition: String) -> TableScript {
        script(creatingRoutine: SQLServerModule.replacing(definition) ?? definition)
    }

    /// The parameters that give something back are variables, which are shown after the call.
    public func call(_ routine: CatalogNode, named name: String) -> String? {
        let parameters = routine.parameters ?? []
        // One without a name is a function's of an assembly.
        func variable(_ parameter: RoutineParameter) -> String { parameter.name ?? "@value" }
        func isTable(_ parameter: RoutineParameter) -> Bool { parameter.type.hasSuffix(" READONLY") }
        func isCursor(_ parameter: RoutineParameter) -> Bool { parameter.type == "cursor" }
        let declared = parameters.filter { $0.mode != nil || isTable($0) }.map { parameter in
            let type = isTable(parameter) ? String(parameter.type.dropLast(" READONLY".count)) : parameter.type
            return "DECLARE \(variable(parameter)) \(type)\(isTable(parameter) || isCursor(parameter) ? "" : " = NULL");\n"
        }.joined()
        guard routine.kind == "procedure" else {
            let arguments = parameters.map { parameter in
                CallArgument(
                    isTable(parameter) ? variable(parameter) : "NULL",
                    note: [parameter.name, parameter.type].compactMap { $0 }.joined(separator: " "))
            }
            return declared + CallArgument.call((routine.detail == "table" ? "SELECT * FROM " : "SELECT ") + name, arguments)
        }
        guard !parameters.isEmpty else { return "EXEC \(name);\n" }
        let lines = parameters.enumerated().map { place, parameter in
            let isLast = place == parameters.count - 1
            let value = parameter.mode != nil ? "\(variable(parameter)) OUTPUT" : isTable(parameter) ? variable(parameter) : "NULL"
            let note = CallArgument("", note: parameter.type).note
            return "    \(variable(parameter)) = \(value)\(isLast ? ";" : ",") -- \(note)\n"
        }
        let shown = parameters.filter { $0.mode != nil && !isCursor($0) }.map(variable)
        let columns = shown.map { "\($0) AS \(dialect.identifier(String($0.dropFirst())))" }.joined(separator: ", ")
        return declared + "EXEC \(name)\n" + lines.joined() + (shown.isEmpty ? "" : "SELECT \(columns);\n")
    }
}

/// Takes apart and changes the text of a module.
enum SQLServerModule {
    /// The text with a space for all of each comment and a mark for all of each string and quoted name, as long as it was.
    private static func bare(_ text: String) -> NSString {
        var units = Array(text.utf16)
        for token in SQLTokenizer.tokens(in: units, dialect: .sqlServer) where [.string, .comment, .quotedIdentifier].contains(token.kind) {
            for index in token.range.location..<min(NSMaxRange(token.range), units.count) { units[index] = token.kind == .comment ? 0x20 : 0x02 }
        }
        return String(decoding: units, as: UTF16.self) as NSString
    }

    private static func range(of pattern: String, in bare: NSString, from start: Int = 0) -> NSRange? {
        let found = bare.range(of: pattern, options: [.regularExpression, .caseInsensitive], range: NSRange(location: start, length: bare.length - start))
        return found.location == NSNotFound ? nil : found
    }

    /// `CREATE` as `CREATE OR ALTER`; nil for a text that does not start with it. The server keeps the text with spaces in the place of the two words, so those go.
    static func replacing(_ definition: String) -> String? {
        let bare = bare(definition)
        guard let create = range(of: #"\bcreate\b"#, in: bare),
            bare.substring(to: create.location).allSatisfy(\.isWhitespace)
        else { return nil }
        if let or = range(of: #"\bor\b"#, in: bare, from: NSMaxRange(create)),
            bare.substring(with: NSRange(location: NSMaxRange(create), length: or.location - NSMaxRange(create))).allSatisfy(\.isWhitespace) { return definition }
        let text = definition as NSString
        var end = NSMaxRange(create)
        while end < text.length, text.character(at: end) == 0x20 { end += 1 }
        let word = text.substring(with: create)
        let hasSpace = end > NSMaxRange(create)
        let words = word + (word == word.lowercased() ? " or alter" : " OR ALTER") + (hasSpace ? " " : "")
        return text.replacingCharacters(in: NSRange(location: create.location, length: end - create.location), with: words)
    }

    /// A view's text in its parts; nil when it is not one's.
    static func view(_ definition: String) -> ViewDefinition? {
        guard let name = SQLDialect.sqlServer.nameCreated(by: definition, kinds: ["VIEW"])?.range else { return nil }
        let (text, bare) = (definition as NSString, bare(definition))
        // The columns and the attributes before it have no such word but in quotes.
        guard let start = range(of: #"\bas\b"#, in: bare, from: NSMaxRange(NSRange(name, in: definition))) else { return nil }
        let bodyStart = NSMaxRange(start)
        // The semicolons at its end would end the query, and those behind them are comments, which stay. `WITH CHECK OPTION` is the
        // query's, for the user to see it and take it out.
        let query = NSMutableString(string: text.substring(from: bodyStart))
        var place = text.length - 1
        while place >= bodyStart, bare.character(at: place) == 0x3B || isSpace(bare.character(at: place)) {
            if bare.character(at: place) == 0x3B { query.deleteCharacters(in: NSRange(location: place - bodyStart, length: 1)) }
            place -= 1
        }
        return ViewDefinition(
            head: text.substring(to: bodyStart), query: (query as String).trimmingCharacters(in: .whitespacesAndNewlines), isAsWritten: true)
    }

    private static func isSpace(_ unit: UInt16) -> Bool { UnicodeScalar(unit)?.properties.isWhitespace ?? false }
}

extension SQLServerConnection {
    /// The text of a module, to be saved in its own place, under its name of now.
    private func replacement(_ object: CatalogObject) async throws -> (text: String, module: Record) {
        guard !isBefore2016 else { throw DatabaseError(kind: .query, message: "A \(object.kind.rawValue) can be edited on SQL Server 2016 and newer only.") }
        let module = try await module(object).module
        guard let text = Self.replacement(module, object.kind, named: module["name"] ?? "") else {
            throw DatabaseError(
                kind: .query, message: "The name of \(module["name"] ?? "") was not found in its definition, so it cannot be edited here.")
        }
        return (text, module)
    }

    private static func replacement(_ module: Record, _ kind: CatalogObject.Kind, named name: String) -> String? {
        SQLServerScript.renamed(module["definition"] ?? "", to: (module["schema_name"] ?? "", name), kinds: words(for: kind))
            .flatMap(SQLServerModule.replacing)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The name in the text of a module is changed too: it is saved again under the new one, in one transaction with the renaming. An
    /// encrypted one and one of an assembly have no text to correct.
    func script(renaming object: CatalogObject, to name: String) async throws -> String? {
        guard object.kind == .view || object.kind.isRoutine else { return nil }
        func refusal(_ message: String) -> DatabaseError { DatabaseError(kind: .query, message: message) }
        // Before anything else is read, so that a later change is seen.
        let before = isBefore2016 ? nil : try await state(of: object)
        let module = try await module(object, takesHidden: true).module
        guard try await !callsItself(object) else {
            throw refusal("It calls itself, and would go on calling \(object.name), which would be gone.")
        }
        guard module["definition"] != nil else { return nil }
        guard let before else { throw refusal("A \(object.kind.rawValue) can be renamed on SQL Server 2016 and newer only.") }
        guard (module["signatures"] ?? "0") == "0" else {
            throw refusal("It is signed, and renaming it would lose the signature, with the permissions that gives it.")
        }
        guard let text = Self.replacement(module, object.kind, named: name) else {
            throw refusal("Its name was not found in its definition, which would keep the old one.")
        }
        // The script would be split there, and the rest would run by itself.
        guard !SQLScript.hasSeparator(text, dialect: .sqlServer) else {
            throw refusal("Its definition has a line that is only GO, which would end it there.")
        }
        var indexes: [String] = []
        if object.kind == .view {
            var parts = try await parts(of: object)
            // Throws under the name it has now.
            _ = try SQLServerTableWriter(parts).viewIndexes()
            parts.about["name"] = name
            indexes = try SQLServerTableWriter(parts).viewIndexes()
        }
        let settings = SQLServerScript.unusualSettings(module).map { "SET \($0) OFF;\n" }.joined()
        func check(_ found: String, is expected: String, _ message: String) -> String {
            "IF \(found) <> '\(expected)' THROW 50000, \(SQLServerDriver.quoted(message, prefix: "N")), 1;\n"
        }
        let batches = [
            settings + "BEGIN TRANSACTION;\n",
            // The renaming locks it, so nothing changes it after the check.
            try SQLServerDriver().statement(renaming: object, to: name) + ";\n"
                + check(Self.contents(of: before.id), is: before.contents, "It was changed while it was being renamed. Try again."),
            text + "\n",
            // So is the user that `EXECUTE AS SELF` means, which would be whoever renames it.
            check(
                Self.user(of: before.id), is: before.user,
                "It runs as the user who made it, by EXECUTE AS SELF, and would run as you. Put that user's name there first.")
            // A `SELECT *` is worked out again, and what was granted would cover a new column.
            + check(
                Self.columns(of: before.id), is: before.columns,
                "Its columns would change, as what it reads from has changed since it was made. Refresh it first, with sp_refreshsqlmodule."),
        ]
        return (batches + indexes + ["COMMIT;\n"]).joined(separator: "GO\n")
    }

    private static func hash(_ values: String) -> String { "convert(varchar(64), hashbytes('SHA2_256', concat(convert(nvarchar(max), N''), \(values))), 2)" }

    /// A hash of a module's text and settings, its signatures and its indexes.
    private static func contents(of id: String) -> String {
        hash(
            """
            (select definition, uses_ansi_nulls, uses_quoted_identifier from sys.sql_modules where object_id = \(id) for json path), \
            (select count(*) from sys.crypt_properties where class = 1 and major_id = \(id)), \
            (select index_id, name, type, is_disabled from sys.indexes where object_id = \(id) order by index_id for json path), \
            (select index_id, column_id, key_ordinal, is_descending_key, is_included_column from sys.index_columns where object_id = \(id) \
            order by index_id, index_column_id for json path)
            """)
    }

    /// A hash of the columns a view or a function gives.
    private static func columns(of id: String) -> String {
        hash(
            """
            (select column_id, name, user_type_id, max_length, precision, scale, collation_name, is_nullable from sys.columns \
            where object_id = \(id) order by column_id for json path), ''
            """)
    }

    /// The user a module runs as; empty for its caller.
    private static func user(of id: String) -> String {
        "isnull((select convert(varchar(20), execute_as_principal_id) from sys.sql_modules where object_id = \(id)), '')"
    }

    private func state(of object: CatalogObject) async throws -> (id: String, contents: String, columns: String, user: String) {
        let found = try await read(
            Self.finding(object) + "select @id id, \(Self.contents(of: "@id")) contents, \(Self.columns(of: "@id")) columns, \(Self.user(of: "@id")) runs_as where @id is not null;")
        guard let record = found.first.map(Self.records)?.first else { throw Self.missing(object) }
        guard let id = record["id"], let contents = record["contents"], let columns = record["columns"] else { throw Self.unreadable }
        return (id, contents, columns, record["runs_as"] ?? "")
    }

    /// Whether its code names it, as the server has it: not what is in a string. A name without a schema is looked for in its own
    /// first. `sys.sql_expression_dependencies` has the same, but only for `db_owner`.
    private func callsItself(_ object: CatalogObject) async throws -> Bool {
        let sql = Self.finding(object) + """
            select d.referenced_entity_name from sys.all_objects o
              cross apply sys.dm_sql_referenced_entities(quotename(schema_name(o.schema_id)) + N'.' + quotename(o.name), N'OBJECT') d
            where o.object_id = @id and d.referenced_class = 1 and d.referenced_minor_id = 0
              and (d.referenced_id = @id or (d.referenced_id is null and d.referenced_server_name is null
                and isnull(nullif(d.referenced_database_name, N''), db_name()) = db_name()
                and isnull(nullif(d.referenced_schema_name, N''), schema_name(o.schema_id)) = schema_name(o.schema_id)
                and d.referenced_entity_name = o.name));
            """
        do {
            return try await read(sql).contains { !$0.rows.isEmpty }
        } catch let error as DatabaseError where error.code == Self.columnsNotFound {
            return error.resultsBefore.contains { !$0.rows.isEmpty }
        }
    }

    /// The code uses something that is not there, so its columns are not listed. What it names is, before this is said.
    private static let columnsNotFound = "2020"

    func routine(_ object: CatalogObject) async throws -> RoutineDefinition {
        let (text, module) = try await replacement(object)
        let isSigned = (module["signatures"] ?? "0") != "0"
        return RoutineDefinition(
            sql: text + "\n", settings: SQLServerScript.unusualSettings(module).map { "SET \($0) OFF" },
            warnings: isSigned ? ["Its signature is lost: the \(object.kind.rawValue) has to be signed again."] : [])
    }

    func prepare(changing routine: CatalogObject, from original: RoutineDefinition, to definition: String) async throws {
        let made = SQLDialect.sqlServer.routineCreated(by: definition)
        // Without a schema it goes to the login's own, whatever the tab is on.
        if let schema = routine.schema, made?.schema == nil {
            throw DatabaseError(
                kind: .query, message: "Write the schema before the name, as in \(Self.qualified(schema, routine.name)).")
        }
        // The database's collation says whether another case is another name.
        if let made, made.name != routine.name || made.schema != routine.schema {
            func id(_ object: CatalogObject) -> String { "object_id(\(SQLServerDriver.quoted(Self.qualified(object.schema, object.name), prefix: "N")))" }
            guard try await read("select case when \(id(made)) = \(id(routine)) then 1 else 0 end").first?.rows.first?.first == "1" else {
                throw DatabaseError(kind: .query, message: "This makes another \(routine.kind.rawValue) than \(Self.qualified(routine.schema, routine.name)).")
            }
        }
        for setting in original.settings { _ = try await run(setting, rowLimit: 1) }
    }

    /// Its indexes go when it is changed, so they are made again, in one transaction with the change.
    func viewDefinition(of view: CatalogObject) async throws -> ViewDefinition {
        guard view.kind == .view else { throw DatabaseError(kind: .query, message: "A \(view.kind.rawValue) cannot be edited as a view.") }
        let (text, module) = try await replacement(view)
        guard var definition = SQLServerModule.view(text) else {
            throw DatabaseError(kind: .query, message: "The definition of \(view.name) could not be read.")
        }
        let indexes = try SQLServerTableWriter(try await parts(of: view)).viewIndexes()
        let opening = SQLServerScript.unusualSettings(module).map { "SET \($0) OFF;\n" } + (indexes.isEmpty ? [] : ["BEGIN TRANSACTION;\n"])
        if !opening.isEmpty { definition.opening = opening.joined() + "GO\n" }
        if !indexes.isEmpty { definition.closing = (indexes + ["COMMIT;\n"]).map { "GO\n" + $0 }.joined() }
        return definition
    }
}
