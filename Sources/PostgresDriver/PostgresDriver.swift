import CLibPQ
import DatabaseDriver
import Foundation

/// PostgreSQL, through libpq. This module is the only one that imports it.
///
/// A connection is made the way psql makes one: what the settings leave out
/// comes from the `PG*` environment variables, a service file and
/// `~/.pgpass`, all of which libpq reads by itself.
public struct PostgresDriver: DatabaseDriver {
    public init() {}

    public var id: String { "postgres" }
    public var name: String { "PostgreSQL" }

    public func isSystemSchema(_ name: String) -> Bool {
        name == "information_schema" || name.hasPrefix("pg_")
    }

    public var connectionFields: [ConnectionField] {
        let usesSSL = ConnectionField.Condition("sslmode", in: ["require", "verify-ca", "verify-full"], hides: false)
        return [
            // `connect` also takes a `url` setting, a URL or a `key=value`
            // string, for the query tab's connection line; the form does not show it.
            ConnectionField(id: "host", label: "Host", placeholder: "such as localhost", isRequired: true),
            ConnectionField(id: "port", label: "Port", kind: .number, placeholder: "5432"),
            ConnectionField(id: "dbname", label: "Database", placeholder: "same as the user"),
            ConnectionField(id: "user", label: "User", placeholder: NSUserName()),
            ConnectionField(id: "password", label: "Password", kind: .secret, placeholder: "from ~/.pgpass"),
        ] + ConnectionField.sshTunnel + [
            ConnectionField(
                id: "sslmode", label: "Mode",
                kind: .choice([
                    .init("", "Automatic", note: "Uses SSL if the server offers it and plain text if not, unless your environment says otherwise."),
                    .init("disable", "Disable", note: "Never uses SSL."),
                    .init("require", "Require", note: "Uses SSL or does not connect. Does not check that it is the right server."),
                    .init("verify-ca", "Verify certificate", note: "Uses SSL or does not connect, and checks who signed the server's certificate, but not whose it is."),
                    .init("verify-full", "Verify certificate and host name", note: "Uses SSL or does not connect, and checks that it is the right server."),
                ]), section: .ssl),
            ConnectionField(
                id: "sslrootcert", label: "CA Certificate", kind: .file, placeholder: "~/.postgresql/root.crt",
                section: .ssl, condition: usesSSL),
            ConnectionField(
                id: "sslcert", label: "Client Certificate", kind: .file, placeholder: "~/.postgresql/postgresql.crt",
                section: .ssl, condition: usesSSL),
            ConnectionField(
                id: "sslkey", label: "Client Key", kind: .file, placeholder: "~/.postgresql/postgresql.key",
                section: .ssl, condition: usesSSL),
        ]
    }

    public var dialect: SQLDialect { .postgres }
    public var urlSchemes: [String] { ["postgresql", "postgres"] }
    public var defaultPort: Int? { 5432 }
    public var databaseField: String? { "dbname" }
    public var serverDatabase: String? { "postgres" }

    public var capabilities: DriverCapabilities {
        DriverCapabilities(
            truncateOptions: [.restartIdentity, .cascade], dropOptions: [.cascade],
            refreshOptions: [.concurrently], replaceableKinds: [.view, .materializedView],
            renamableKinds: [.table, .foreignTable, .view, .materializedView, .function, .procedure], hasTransactionalDDL: true,
            canDesignTables: true, identityTypes: ["smallint", "integer", "bigint"],
            collatedTypes: ["text", "character", "bpchar", "name", "citext"],
            columnTypes: [
                "integer", "bigint", "text", "boolean", "timestamp with time zone", "date", "numeric", "uuid", "jsonb",
                "character varying", "smallint", "double precision", "real", "timestamp without time zone",
                "time without time zone", "interval", "bytea", "json", "inet", "text[]",
            ],
            otherColumnTypes: [
                "serial", "bigserial", "smallserial", "character", "bpchar", "time with time zone", "bit", "bit varying", "money",
                "xml", "cidr", "macaddr", "macaddr8", "tsvector", "tsquery", "int4range", "int8range", "numrange", "tsrange",
                "tstzrange", "daterange", "point", "line", "lseg", "box", "path", "polygon", "circle", "jsonpath", "name", "oid",
            ],
            typeAliases: [
                "int2": "smallint", "int": "integer", "int4": "integer", "int8": "bigint", "float4": "real",
                "float": "double precision", "float8": "double precision", "bool": "boolean", "decimal": "numeric",
                "varchar": "character varying", "char": "character", "varbit": "bit varying",
                "timestamptz": "timestamp with time zone", "timestamp": "timestamp without time zone",
                "timetz": "time with time zone", "time": "time without time zone",
            ],
            typesWithLength: [["character", "bpchar"], ["bit"], ["numeric"], ["timestamp", "time", "interval"]],
            typesWithDecimals: ["numeric"],
            foreignKeyActions: ["NO ACTION", "RESTRICT", "CASCADE", "SET NULL", "SET DEFAULT"],
            indexMethods: ["btree", "hash", "gin", "gist", "spgist", "brin"], canDisableTriggers: true,
            hasTriggerComments: true, triggersRunFunctions: true, canEditRoutines: true,
            routineSyntax: Self.routineSyntax, hasOverloads: true, duplicateParts: [.foreignKeys, .triggers, .rowSecurity],
            maintenance: Self.maintenance,
            databaseOptions: [
                .init(id: "owner", label: "Owner"), .init(id: "template", label: "Template"),
                .init(id: "encoding", label: "Encoding"), .init(id: "locale", label: "Locale", isLongList: true),
            ],
            planning: PlanSupport(parameters: .anyValue), hasTableStatistics: true, hasTableList: true)
    }

    /// All with VERBOSE, or the server has nothing to say.
    private static let maintenance: [TableMaintenance] = {
        let full = """
            Nothing can read or write the table until it is done. The table is written anew, which needs room on the \
            server's disk for a second copy.
            """
        return [
            .init("Analyze", statement: "ANALYZE VERBOSE", takesForeignTables: true),
            .init("Vacuum", variant: "Plain", statement: "VACUUM (VERBOSE)"),
            .init("Vacuum", variant: "Full", statement: "VACUUM (FULL, VERBOSE)", warning: full),
            .init("Vacuum", variant: "Freeze", statement: "VACUUM (FREEZE, VERBOSE)"),
            .init("Vacuum", variant: "Plain Analyze", statement: "VACUUM (VERBOSE, ANALYZE)"),
            .init("Vacuum", variant: "Full Analyze", statement: "VACUUM (FULL, VERBOSE, ANALYZE)", warning: full),
            .init("Vacuum", variant: "Freeze Analyze", statement: "VACUUM (FREEZE, VERBOSE, ANALYZE)"),
            .init(
                "Reindex", statement: "REINDEX (VERBOSE) TABLE",
                warning: "Nothing can write to the table until it is done, and most queries that read it have to wait too."),
        ]
    }()

    public func template(creating kind: CatalogObject.Kind, named name: String) -> String? {
        switch kind {
        case .table, .foreignTable: nil
        case .view: "CREATE VIEW \(name) AS\nSELECT 1 AS id;\n"
        case .materializedView: "CREATE MATERIALIZED VIEW \(name) AS\nSELECT 1 AS id;\n"
        case .function:
            """
            CREATE FUNCTION \(name)()
            RETURNS integer
            LANGUAGE plpgsql
            AS $$
            \(startingBody(for: RoutineHeader(kind: kind, name: "", returns: "integer", language: "plpgsql")))
            $$;

            """
        case .procedure:
            """
            CREATE PROCEDURE \(name)()
            LANGUAGE plpgsql
            AS $$
            \(startingBody(for: RoutineHeader(kind: kind, name: "", language: "plpgsql")))
            $$;

            """
        }
    }

    /// What gives back no value of its own may not return one.
    public func startingBody(for header: RoutineHeader) -> String {
        let returns = header.returns.lowercased()
        let isPlain = header.kind == .function && !["", "void"].contains(returns) && !returns.hasPrefix("table")
            && !header.arguments.contains { ["OUT", "INOUT"].contains($0.mode) }
        switch header.language.lowercased() {
        case "plpgsql":
            return "BEGIN\n    \(isPlain && !header.returnsSet ? "RETURN NULL;" : "-- Your code goes here.")\nEND;"
        case "sql": return isPlain ? "SELECT NULL::\(header.returns);" : "-- Your code goes here."
        default: return ""
        }
    }

    private static let routineSyntax = RoutineSyntax(
        functionModes: ["IN", "OUT", "INOUT", "VARIADIC"], procedureModes: ["IN", "OUT", "INOUT", "VARIADIC"],
        argumentNamesAreOptional: true, hasDefaults: true, returnsSets: true, languages: ["plpgsql", "sql"],
        returnTypes: ["void", "trigger", "record"], usualType: "integer",
        options: [
            .init("Result", isForFunctionsOnly: true, [
                .init("Can change at any time", "VOLATILE"), .init("Same within a query", "STABLE"),
                .init("Always the same", "IMMUTABLE"),
            ]),
            .init("With a NULL argument", isForFunctionsOnly: true, [
                .init("Runs", "CALLED ON NULL INPUT"), .init("Returns NULL", "STRICT", "RETURNS NULL ON NULL INPUT"),
            ]),
            .init("Runs as", [
                .init("The user who calls it", "SECURITY INVOKER", "EXTERNAL SECURITY INVOKER"),
                .init("Its owner", "SECURITY DEFINER", "EXTERNAL SECURITY DEFINER"),
            ]),
        ],
        clauseStarts: [
            "LANGUAGE", "TRANSFORM", "WINDOW", "IMMUTABLE", "STABLE", "VOLATILE", "NOT", "LEAKPROOF", "CALLED", "RETURNS",
            "STRICT", "EXTERNAL", "SECURITY", "PARALLEL", "COST", "ROWS", "SUPPORT", "SET", "AS",
        ],
        bodyStarts: ["BEGIN", "RETURN"], declaresInSections: true)

    /// Each value has its type with it: without one the server could not tell
    /// which of several functions of a name is meant, and a default need not
    /// be of its argument's own type.
    public func call(_ routine: CatalogNode, named name: String) -> String? {
        // Only a trigger can run one of these.
        if ["trigger", "event_trigger"].contains(routine.detail) { return nil }
        let arguments = (routine.parameters ?? []).map { parameter in
            // Such as `anyelement`, which stands for a type and is none.
            let isPseudo = parameter.type.hasPrefix("any") || parameter.type == "\"any\"" || parameter.type == "record"
            var value = parameter.defaultValue ?? "NULL"
            // The server gives a default of several terms in parentheses.
            if !isPseudo { value += "::\(parameter.type)" }
            let note = [parameter.name, isPseudo ? parameter.type : nil, parameter.mode, parameter.isOptional ? "(optional)" : nil]
            return CallArgument(
                parameter.isVariadic ? "VARIADIC \(value)" : value,
                note: note.compactMap { $0 }.joined(separator: " "))
        }
        return CallArgument.call((routine.kind == "procedure" ? "CALL " : "SELECT ") + name, arguments)
    }

    public func insertSession(copyingTable: Bool) -> InsertSession {
        // Dates and intervals the server reads whatever its own style is, and every digit of a float.
        InsertSession(reading: ["set datestyle = 'ISO'", "set intervalstyle = 'postgres'", "set extra_float_digits = 3"])
    }

    public func literal(_ value: String?, type: String) -> String {
        guard let value else { return "NULL" }
        let numbers: Set = ["smallint", "integer", "bigint", "numeric", "real", "double precision"]
        if numbers.contains(type), isPlainNumber(value) { return value }
        if type == "boolean" { return value == "t" ? "true" : "false" }
        return PostgresConnection.commentLiteral(value)
    }

    public func savable(_ settings: ConnectionSettings) -> ConnectionSettings {
        var kept = withoutSecrets(settings)
        if let url = settings.values["url"] { kept.values["url"] = Self.withoutPassword(url) }
        return kept
    }

    /// A URL or a `key=value` connection string with its password taken out.
    static func withoutPassword(_ connection: String) -> String {
        let trimmed = connection.trimmingCharacters(in: .whitespaces)
        if let scheme = ["postgresql://", "postgres://"].first(where: { trimmed.lowercased().hasPrefix($0) }) {
            return urlWithoutPassword(trimmed, schemeLength: scheme.count)
        }
        return keywordsWithoutPassword(connection)
    }

    /// `postgresql://user:secret@host/db?password=secret` loses both.
    private static func urlWithoutPassword(_ url: String, schemeLength: Int) -> String {
        let scheme = url.prefix(schemeLength)
        var rest = url.dropFirst(schemeLength)
        var query = ""
        if let mark = rest.firstIndex(of: "?") {
            query = String(rest[rest.index(after: mark)...])
            rest = rest[..<mark]
        }
        let authorityEnd = rest.firstIndex(of: "/") ?? rest.endIndex
        var authority = String(rest[..<authorityEnd])
        let path = rest[authorityEnd...]
        if let at = authority.lastIndex(of: "@") {
            let user = authority[..<at]
            let kept = user.firstIndex(of: ":").map { user[..<$0] } ?? user
            authority = String(kept + authority[at...])
        }
        let parameters = query.split(separator: "&", omittingEmptySubsequences: true)
            .filter { !$0.lowercased().hasPrefix("password=") && $0.lowercased() != "password" }
        return scheme + authority + path + (parameters.isEmpty ? "" : "?" + parameters.joined(separator: "&"))
    }

    /// `host=db password='it\'s' user=me` keeps `host=db user=me`. Values
    /// may be quoted, with backslash escapes, as libpq reads them.
    private static func keywordsWithoutPassword(_ string: String) -> String {
        let characters = Array(string)
        var kept: [String] = []
        var index = 0
        func skipSpaces() { while index < characters.count, characters[index].isWhitespace { index += 1 } }
        while true {
            skipSpaces()
            guard index < characters.count else { break }
            let start = index
            while index < characters.count, characters[index] != "=", !characters[index].isWhitespace { index += 1 }
            let key = String(characters[start..<index])
            skipSpaces()
            if index < characters.count, characters[index] == "=" { index += 1 }
            skipSpaces()
            if index < characters.count, characters[index] == "'" {
                index += 1
                while index < characters.count, characters[index] != "'" {
                    index += characters[index] == "\\" ? 2 : 1
                }
                index = min(index + 1, characters.count)
            } else {
                while index < characters.count, !characters[index].isWhitespace { index += 1 }
            }
            if key.lowercased() != "password" { kept.append(String(characters[start..<index])) }
        }
        return kept.joined(separator: " ")
    }

    public func connect(_ settings: ConnectionSettings) async throws -> any DatabaseConnection {
        try await withCheckedThrowingContinuation { continuation in
            // Connecting blocks, on the network and on name lookup.
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try PostgresConnection(settings) as any DatabaseConnection })
            }
        }
    }
}

final class PostgresConnection: DatabaseConnection, @unchecked Sendable {
    /// Everything that touches `connection` runs here, one thing at a time:
    /// libpq allows one thread in a connection.
    private let queue = DispatchQueue(label: "ttyrant.postgres.connection", qos: .userInitiated)
    private var connection: OpaquePointer?
    private let tunnel: SSHTunnelLease?
    private var typeNames = PostgresConnection.commonTypeNames
    /// The search paths `setSchema` made, each with the one it put the schema
    /// in front of. All of them: a rollback can bring back an earlier one.
    private var schemaPaths: [String: String] = [:]
    /// What `restrict` was given; nil on a connection that may do anything.
    /// Read and set on `queue`.
    var limits: ReadLimits?
    /// The schemas `setSchema` or `setSchemas` chose on a connection held to
    /// looking, which sets nothing for the session.
    private(set) var lookingSchemas: [String] = []
    /// Of what `reading` runs now. Set and read on `queue`.
    var stopRequest: StopRequest?

    /// Guards what `cancel` shares with a running query.
    private let lock = NSLock()
    /// libpq's handle for stopping the query that is running, nil when idle.
    private var canceler: OpaquePointer?
    private var cancelWasSent = false
    private var userCanceled = false
    /// A script is running, its next statement not yet sent included.
    private var isInScript = false

    let summary: String
    let place: ServerPlace?
    let database: String?
    /// As libpq numbers it: 180004 for 18.4.
    let serverVersion: Int32

    private static let sqlStateCanceled = "57014"
    private static let sqlStateDenied = "42501"
    /// Rows fetched at a time, so a result past its limit is noticed early.
    private static let chunk: Int32 = 500

    init(_ settings: ConnectionSettings) throws {
        try settings.requireTunnelIfOn()
        tunnel = settings.tunnel
        // Later entries win, so: our defaults, then the URL, then the fields.
        var pairs = [("connect_timeout", "10"), ("fallback_application_name", "TTYrant")]
        if let url = settings["url"] { pairs.append(("dbname", url)) }
        for key in ["host", "port", "dbname", "user", "password"] {
            if let value = settings[key] { pairs.append((key, value)) }
        }
        if let tunnel = settings.tunnel {
            // Where to connect. The host stays what the certificate and
            // `~/.pgpass` are checked against.
            if settings["host"] == nil { pairs.append(("host", "localhost")) }
            pairs += [("hostaddr", "127.0.0.1"), ("port", String(tunnel.port))]
        }
        // With no mode chosen, or SSL off, the certificates do not count.
        if let mode = settings["sslmode"] {
            pairs.append(("sslmode", mode))
            for key in ["sslrootcert", "sslcert", "sslkey"] where mode != "disable" {
                if let path = settings.path(key) { pairs.append((key, path)) }
            }
        }
        // Values come back as text in this encoding whatever the database's own.
        pairs.append(("client_encoding", "UTF8"))

        var keywords: [UnsafePointer<CChar>?] = pairs.map { UnsafePointer(strdup($0.0)) } + [nil]
        var values: [UnsafePointer<CChar>?] = pairs.map { UnsafePointer(strdup($0.1)) } + [nil]
        defer { (keywords + values).forEach { free(UnsafeMutablePointer(mutating: $0)) } }
        // The 1 lets the first `dbname` be a whole URL or connection string.
        let opened = PQconnectdbParams(&keywords, &values, 1)
        guard let opened, PQstatus(opened) == CONNECTION_OK else {
            let message = opened.map { Self.text(PQerrorMessage($0)) } ?? "out of memory"
            let name = opened.map { Self.text(PQdb($0)) } ?? ""
            PQfinish(opened)
            var error = DatabaseError(kind: .connection, message: message.isEmpty ? "could not connect" : message)
            // libpq has no SQLSTATE for a failed connection, so this goes by
            // the text. A server that speaks another language is not
            // understood: its error is taken for one of the others.
            error.refusesOnlyDatabase = !name.isEmpty && message.contains("database \"\(name)\"")
            throw error
        }
        connection = opened
        let server = Self.text(PQparameterStatus(opened, "server_version"))
        let host = Self.text(PQhost(opened))
        let port = settings.tunnel == nil ? Self.text(PQport(opened)) : settings["port"] ?? "5432"
        database = Self.text(PQdb(opened))
        serverVersion = PQserverVersion(opened)
        let login = "\(Self.text(PQuser(opened)))@\(host.hasPrefix("/") ? "local" : host):\(port)"
        // Without what a packager adds: `18.1 (Debian 18.1-1.pgdg13+2)`.
        place = ServerPlace(login: login, product: "PostgreSQL \(server.prefix { $0 != " " })")
        summary = "\(login)/\(Self.text(PQdb(opened))), PostgreSQL \(server)"
    }

    deinit {
        // Nothing else can be using it now.
        PQfinish(connection)
    }

    func run(_ sql: String, rowLimit: Int) async throws -> [QueryResult] {
        try await withTaskCancellationHandler {
            try await onQueue {
                try self.checkMayRun()
                return try self.runScript(sql, rowLimit: rowLimit)
            }
        } onCancel: {
            self.cancel()
        }
    }

    func runAgain(_ sql: String, rowLimit: Int) async throws -> [QueryResult] {
        try await withTaskCancellationHandler {
            try await onQueue {
                try self.checkMayRun()
                guard self.transactionStatus == PQTRANS_INTRANS else { return try self.runScript(sql, rowLimit: rowLimit) }
                func command(_ sql: String) throws { _ = try self.runBlocking(sql, rowLimit: 0, isCancelable: false) }
                try command("savepoint ttyrant_again")
                do {
                    let results = try self.runScript(sql, rowLimit: rowLimit)
                    try command("release savepoint ttyrant_again")
                    return results
                } catch {
                    try? command("rollback to savepoint ttyrant_again; release savepoint ttyrant_again")
                    throw error
                }
            }
        } onCancel: {
            self.cancel()
        }
    }

    func maintain(_ sql: String, onMessage: @escaping @Sendable (ServerMessage) -> Void) async throws {
        try await withTaskCancellationHandler {
            try await onQueue {
                try self.checkMayRun()
                try self.receivingNotices(onMessage) { _ = try self.runBlocking(sql, rowLimit: 1) }
            }
        } onCancel: {
            self.cancel()
        }
    }

    func cancel() {
        sendCancel(byUser: true)
    }

    func close() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            queue.async {
                PQfinish(self.connection)
                self.connection = nil
                done.resume()
            }
        }
    }

    func catalog() async throws -> [CatalogNode] {
        let sql = """
            select n.nspname, c.relname, c.relkind::text, a.attname, format_type(a.atttypid, a.atttypmod)
            from pg_catalog.pg_namespace n
            left join pg_catalog.pg_class c
              on c.relnamespace = n.oid and c.relkind in ('r', 'p', 'v', 'm', 'f')
            left join pg_catalog.pg_attribute a on a.attrelid = c.oid and a.attnum > 0 and not a.attisdropped
            order by n.nspname, c.relname, a.attnum
            """
        let (rows, routines) = try await onQueue {
            let status = self.transactionStatus
            // Never again in a transaction the error ended: every statement is refused there.
            return try Self.readingAgain(if: { self.transactionStatus == status }) {
                (try self.runBlocking(sql, rowLimit: .max).first?.rows ?? [], try self.routines())
            }
        }
        let kinds = ["r": "table", "p": "table", "v": "view", "m": "materialized view", "f": "foreign table"]
        var schemas: [CatalogNode] = []
        for row in rows {
            guard let schema = row[0] else { continue }
            // A schema with nothing in it still shows.
            if schemas.last?.name != schema { schemas.append(CatalogNode(name: schema, kind: "schema")) }
            guard let relation = row[1] else { continue }
            let last = schemas.count - 1
            if schemas[last].children.last?.name != relation {
                schemas[last].children.append(CatalogNode(name: relation, kind: kinds[row[2] ?? ""] ?? "table"))
            }
            if let column = row[3] {
                let relations = schemas[last].children.count - 1
                schemas[last].children[relations].children.append(
                    CatalogNode(name: column, kind: "column", detail: row[4]))
            }
        }
        for index in schemas.indices { schemas[index].children += routines[schemas[index].name] ?? [] }
        return schemas
    }

    func reasonToStayOpen() async -> String? {
        await withCheckedContinuation { done in
            queue.async { done.resume(returning: self.reasonToStayOpenBlocking()) }
        }
    }

    func isInTransaction() async -> Bool {
        await withCheckedContinuation { done in
            queue.async { done.resume(returning: self.isInTransactionBlocking()) }
        }
    }

    private func isInTransactionBlocking() -> Bool {
        guard let connection else { return false }
        return [PQTRANS_INTRANS, PQTRANS_INERROR, PQTRANS_ACTIVE].contains(PQtransactionStatus(connection))
    }

    /// A transaction, or what the session was told or given: `SET` values
    /// (not the ones the connection itself set, which are `client`) and
    /// temporary tables. A new connection would have none of them.
    private func reasonToStayOpenBlocking() -> String? {
        guard connection != nil else { return nil }
        if isInTransactionBlocking() { return "in a transaction" }
        // The path `setSchema` made is set again on the next connection.
        let made = schemaPaths.keys.map(Self.literal).joined(separator: ", ")
        let ours = made.isEmpty ? "" : " and not (name = 'search_path' and setting in (\(made)))"
        let sql = """
            select exists (select 1 from pg_catalog.pg_settings where source = 'session'\(ours)),
                   exists (select 1 from pg_catalog.pg_class where relnamespace = pg_catalog.pg_my_temp_schema())
            """
        guard let row = (try? runBlocking(sql, rowLimit: 1))?.first?.rows.first, row.count == 2 else { return nil }
        if row[1] == "t" { return "holds temporary tables" }
        if row[0] == "t" { return "has settings made with SET" }
        return nil
    }

    /// The first schema on the search path that exists. Not asked in a
    /// failed transaction, where every statement is refused.
    func currentSchema() async -> String? {
        await withCheckedContinuation { done in
            queue.async {
                guard let connection = self.connection, PQtransactionStatus(connection) == PQTRANS_IDLE
                    || PQtransactionStatus(connection) == PQTRANS_INTRANS
                else { return done.resume(returning: nil) }
                let row = (try? self.runBlocking("select pg_catalog.current_schema()", rowLimit: 1))?.first?.rows.first
                done.resume(returning: row?.first ?? nil)
            }
        }
    }

    func schemas() async throws -> [String] {
        let sql = """
            select nspname from pg_catalog.pg_namespace
            where nspname !~ '^pg_(toast|temp_|toast_temp_)' and pg_catalog.has_schema_privilege(oid, 'USAGE')
            order by nspname
            """
        return try await onQueue { try self.runBlocking(sql, rowLimit: .max).first?.rows.compactMap { $0[0] } ?? [] }
    }

    func setSchema(_ name: String) async throws {
        try await onQueue { try self.setSchemaBlocking(name) }
    }

    /// Puts it in front of the search path the server, the role or the user
    /// set, in place of the one put there before.
    private func setSchemaBlocking(_ name: String) throws {
        func value(_ sql: String) throws -> String? {
            try runBlocking(sql, rowLimit: 1).first?.rows.first?.first ?? nil
        }
        let quoted = Self.literal(name)
        try checkSchemaBlocking(name)
        guard limits == nil else {
            lookingSchemas = [name]
            return
        }
        let path = try value("select pg_catalog.current_setting('search_path')") ?? ""
        let rest = schemaPaths[path] ?? path
        let tail = rest.isEmpty ? "" : ", " + rest
        let whole = try value(
            "select pg_catalog.set_config('search_path', pg_catalog.quote_ident(\(quoted)) || \(Self.literal(tail)), false)")
        if let whole { schemaPaths[whole] = rest }
    }

    private func mayUseSchemaBlocking(_ name: String) throws -> Bool {
        let sql = "select pg_catalog.has_schema_privilege(oid, 'USAGE') from pg_catalog.pg_namespace where nspname = \(Self.literal(name))"
        return try runBlocking(sql, rowLimit: 1).first?.rows.first?.first == "t"
    }

    private func checkSchemaBlocking(_ name: String) throws {
        guard try mayUseSchemaBlocking(name) else {
            throw DatabaseError(kind: .query, message: "There is no schema “\(name)” here that you may use.")
        }
    }

    /// Those of the search path that are there. Without the server's own that
    /// it does not name, and without that of the session's temporary tables:
    /// no other session can read those.
    func schemaPath() async -> [String]? {
        await withCheckedContinuation { done in
            queue.async {
                guard let connection = self.connection, PQtransactionStatus(connection) == PQTRANS_IDLE
                    || PQtransactionStatus(connection) == PQTRANS_INTRANS
                else { return done.resume(returning: nil) }
                let rows = (try? self.runBlocking("select pg_catalog.unnest(pg_catalog.current_schemas(false))", rowLimit: .max))?
                    .first?.rows
                done.resume(returning: rows.map { $0.compactMap { $0.first ?? nil }.filter { !$0.hasPrefix("pg_temp_") } })
            }
        }
    }

    /// All of them on a connection held to looking, which sets its path
    /// anew for each reading; the first only on any other. A later one that
    /// only the other session can see or use is left out, as the statement
    /// may not need it.
    func setSchemas(_ names: [String]) async throws {
        try await onQueue {
            guard self.limits != nil else {
                if let first = names.first { try self.setSchemaBlocking(first) }
                return
            }
            guard let first = names.first else { return self.lookingSchemas = [] }
            try self.checkSchemaBlocking(first)
            self.lookingSchemas = try [first] + names.dropFirst().filter { try self.mayUseSchemaBlocking($0) }
        }
    }

    func databases() async throws -> [String] {
        let sql = "select datname from pg_catalog.pg_database where datallowconn and not datistemplate order by datname"
        return try await onQueue { try self.runBlocking(sql, rowLimit: .max).first?.rows.compactMap { $0[0] } ?? [] }
    }

    /// Through a cursor in a read-only transaction: the query runs once,
    /// on one snapshot, and the server keeps its rows until they are asked for.
    func fetch(
        _ sql: String, batchSize: Int, limit: Int?,
        handle: @escaping @Sendable (_ columns: [QueryResult.Column], _ rows: [[String?]]) async throws -> Bool
    ) async throws {
        try await withTaskCancellationHandler {
            _ = try await onQueue {
                try self.checkMayRun()
                return try self.runBlocking("begin read only", rowLimit: 0)
            }
            do {
                _ = try await onQueue {
                    try self.runBlocking("declare ttyrant_export no scroll cursor for \n\(sql)\n", rowLimit: 0)
                }
                var handed = 0
                while true {
                    try Task.checkCancellation()
                    let count = min(batchSize, (limit ?? .max) - handed)
                    guard count > 0 else { break }
                    let page = try await onQueue {
                        try self.runBlocking("fetch forward \(count) from ttyrant_export", rowLimit: .max).first
                    }
                    guard let page else { break }
                    handed += page.rows.count
                    guard try await handle(page.columns, page.rows), page.rows.count == count else { break }
                }
            } catch {
                _ = try? await onQueue { try self.runBlocking("rollback", rowLimit: 0) }
                throw error
            }
            _ = try await onQueue { try self.runBlocking("rollback", rowLimit: 0) }
        } onCancel: {
            self.cancel()
        }
    }

    // MARK: On the queue

    func onQueue<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try body() }) }
        }
    }

    private final class NoticeHandler {
        let handle: (ServerMessage) -> Void
        init(_ handle: @escaping (ServerMessage) -> Void) { self.handle = handle }
    }

    /// Hands over the server's notices while `body` runs; at other times
    /// libpq deals with them. libpq calls back on the thread that reads the
    /// connection, which is this one.
    private func receivingNotices(_ handle: @escaping (ServerMessage) -> Void, _ body: () throws -> Void) rethrows {
        let handler = NoticeHandler(handle)
        let before = PQsetNoticeReceiver(
            connection,
            { context, notice in
                guard let context, let notice else { return }
                Unmanaged<NoticeHandler>.fromOpaque(context).takeUnretainedValue()
                    .handle(PostgresConnection.message(from: notice))
            }, Unmanaged.passUnretained(handler).toOpaque())
        defer { withExtendedLifetime(handler) { _ = PQsetNoticeReceiver(connection, before, nil) } }
        try body()
    }

    /// The server's own functions that skip a table the user may not vacuum or
    /// analyze: of 17 and later, and of 12 to 16. Nothing else tells such a
    /// warning apart: its SQLSTATE is that of any warning, and its text is in
    /// the server's language. From an older server it is a plain warning.
    private static let permissionChecks: Set = ["vacuum_is_permitted_for_relation", "vacuum_is_relation_owner"]

    private static func message(from notice: OpaquePointer) -> ServerMessage {
        func field(_ code: Character) -> String? {
            let text = text(PQresultErrorField(notice, Int32(code.asciiValue ?? 0)))
            return text.isEmpty ? nil : text
        }
        // S is the severity in the server's language, V always in English.
        let severity = field("S") ?? "INFO"
        let first = "\(severity): \(field("M") ?? text(PQresultErrorMessage(notice)))"
        let isWarning = (field("V") ?? severity) == "WARNING"
        return ServerMessage(
            level: !isWarning ? .info : field("R").map(permissionChecks.contains) == true ? .denied : .warning,
            text: [first, field("D"), field("H")].compactMap { $0 }.joined(separator: "\n"))
    }

    var transactionStatus: PGTransactionStatusType { PQtransactionStatus(connection) }

    /// How the session reads strings now.
    var sessionDialect: SQLDialect {
        var dialect = SQLDialect.postgres
        if Self.text(PQparameterStatus(connection, "standard_conforming_strings")) == "off" {
            dialect.stringsUseBackslashEscapes = true
        }
        return dialect
    }

    /// Runs several statements as one thing to stop: a stop that comes
    /// between two of them is seen by `checkCanceled`.
    func inOneRun<T>(_ body: () throws -> T) rethrows -> T {
        lock.withLock {
            isInScript = true
            userCanceled = false
        }
        defer { lock.withLock { isInScript = false } }
        return try body()
    }

    func checkCanceled() throws {
        try stopRequest?.check()
        if lock.withLock({ userCanceled }) { throw DatabaseError(kind: .canceled, message: "The query was stopped.") }
    }

    /// Runs what was typed so that a query past the row limit takes nothing
    /// else with it. To the server the stop is an error, which undoes the
    /// transaction it is in, so in one a query gets a savepoint to go back to.
    ///
    /// Several statements sent as one are one transaction to the server, with
    /// no way to put a savepoint in. They are sent one at a time, in a
    /// transaction of ours that keeps them all or nothing.
    private func runScript(_ sql: String, rowLimit: Int) throws -> [QueryResult] {
        let dialect = sessionDialect
        let statements = SQLScript.statements(in: sql, dialect: dialect)
        guard statements.count > 1 || transactionStatus == PQTRANS_INTRANS else {
            return try runBlocking(sql, rowLimit: rowLimit, readsToEnd: statements.first.map(Self.writesRows) ?? false)
        }
        lock.withLock {
            isInScript = true
            userCanceled = false
        }
        defer { lock.withLock { isInScript = false } }

        var results: [QueryResult] = []
        /// Whether the open transaction is ours to end, and how many results came before it.
        var isOurs = false
        var resultsBeforeOurs = 0
        func command(_ sql: String) throws { _ = try runBlocking(sql, rowLimit: 0, isCancelable: false) }
        do {
            for statement in statements {
                try checkCanceled()
                let startsTransaction = ["begin", "start"].contains(statement.words.first)
                if statements.count > 1, !startsTransaction, transactionStatus == PQTRANS_IDLE {
                    try command("begin")
                    isOurs = true
                    resultsBeforeOurs = results.count
                }
                let hasSavepoint = transactionStatus == PQTRANS_INTRANS && Self.canBeStopped(statement)
                if hasSavepoint { try command("savepoint ttyrant_row_limit") }
                do {
                    results += try runBlocking(statement.text, rowLimit: rowLimit, readsToEnd: !hasSavepoint)
                } catch var error as DatabaseError {
                    error.position = error.position.map { $0 + statement.offset }
                    results += error.resultsBefore
                    throw error
                }
                if hasSavepoint {
                    if transactionStatus == PQTRANS_INERROR { try command("rollback to savepoint ttyrant_row_limit") }
                    try command("release savepoint ttyrant_row_limit")
                }
                // The script's own `begin` makes the transaction the user's to
                // end, and its own `commit` or `rollback` has ended ours.
                if startsTransaction || transactionStatus == PQTRANS_IDLE { isOurs = false }
            }
            if isOurs {
                try checkCanceled()
                try command("commit")
            }
        } catch var error as DatabaseError {
            error.resultsBefore = results
            if isOurs {
                error.rolledBackBefore = results.count > resultsBeforeOurs
                if transactionStatus != PQTRANS_IDLE, PQstatus(connection) == CONNECTION_OK { try? command("rollback") }
            }
            throw error
        }
        return results
    }

    /// Whether a statement writes and may give rows of what it wrote. Stopping
    /// it would undo that. A prepared statement may be one: it does not say.
    private static func writesRows(_ statement: SQLScript.Statement) -> Bool {
        let words = statement.words
        switch words.first {
        case "insert", "update", "delete", "merge", "execute", "call": return true
        case "with", "explain":
            return zip(words, words.dropFirst()).contains { ["insert into", "delete from", "merge into"].contains("\($0) \($1)") }
                || (words.contains("update") && words.contains("set"))
        default: return false
        }
    }

    /// Whether going back to before a statement loses nothing but its rows. What
    /// is not known to be so is read to its end instead. What a function
    /// that a query calls has written cannot be seen here, and is undone.
    private static func canBeStopped(_ statement: SQLScript.Statement) -> Bool {
        let words = statement.words
        guard ["select", "with", "table", "values", "fetch"].contains(words.first), !writesRows(statement) else { return false }
        // Going back would let go of the rows it locked.
        let locks = zip(words, words.dropFirst()).contains { $0 == "for" && ["update", "share", "no", "key"].contains($1) }
        // The server exports no snapshot from inside a savepoint.
        return !locks && !words.contains("pg_export_snapshot")
    }

    /// With `readsToEnd`, a result past the limit is read and thrown away, and not stopped.
    /// With `parsesOnly`, `sql` is not run: the server only parses it, and
    /// refuses more than one statement.
    func runBlocking(
        _ sql: String, rowLimit: Int, isCancelable: Bool = true, readsToEnd: Bool = false, parsesOnly: Bool = false
    ) throws -> [QueryResult] {
        guard let connection else {
            throw DatabaseError(kind: .connection, message: "The connection is closed.")
        }
        lock.withLock {
            canceler = isCancelable ? PQcancelCreate(connection) : nil
            cancelWasSent = false
            if !isInScript { userCanceled = false }
        }
        defer {
            // `cancel` holds the lock while it uses the handle, so it is not freed under it.
            lock.withLock {
                PQcancelFinish(canceler)
                canceler = nil
            }
        }
        // From here on a stop reaches the statement itself.
        if isCancelable { try stopRequest?.check() }
        let isSent = parsesOnly ? PQsendPrepare(connection, "", sql, 0, nil) : PQsendQuery(connection, sql)
        guard isSent == 1 else { throw lost(connection) }
        PQsetChunkedRowsMode(connection, Self.chunk)

        var results: [QueryResult] = []
        var types: [[Oid]] = []
        /// The statement whose rows are arriving.
        var open: (result: QueryResult, types: [Oid])?
        var stoppedAtLimit = false
        var failure: DatabaseError?

        while let result = PQgetResult(connection) {
            defer { PQclear(result) }
            let status = PQresultStatus(result)
            switch status {
            case PGRES_TUPLES_CHUNK, PGRES_TUPLES_OK:
                var current = open ?? columns(of: result, sql)
                let rows = Int(PQntuples(result))
                let room = max(0, rowLimit - current.result.rows.count)
                for row in 0..<min(rows, room) { current.result.rows.append(values(of: result, row: Int32(row))) }
                if rows > room {
                    current.result.isCutShort = true
                    if !stoppedAtLimit, !readsToEnd {
                        // Stop the server sending what will not be shown.
                        stoppedAtLimit = true
                        sendCancel(byUser: false)
                    }
                }
                // In chunks, the statement's status comes with its last
                // rows, and the result that ends it has none to give.
                finish(&current.result, from: result)
                if status == PGRES_TUPLES_OK {
                    results.append(current.result)
                    types.append(current.types)
                    open = nil
                } else {
                    open = current
                }
            case PGRES_COMMAND_OK:
                var done = QueryResult()
                finish(&done, from: result)
                results.append(done)
                types.append([])
            case PGRES_FATAL_ERROR:
                var error = error(from: result)
                let wasCanceled = error.code == Self.sqlStateCanceled
                if wasCanceled, stoppedAtLimit, !lock.withLock({ userCanceled }), let cut = open {
                    // Our own stop at the row limit: a result, not a failure.
                    results.append(cut.result)
                    types.append(cut.types)
                    open = nil
                } else if failure == nil {
                    if let limits, !lock.withLock({ userCanceled }) {
                        Self.explain(limits, in: &error)
                    } else if wasCanceled {
                        error.kind = .canceled
                    }
                    failure = error
                }
            case PGRES_COPY_OUT:
                // COPY ... TO STDOUT: there is nowhere to put it. Read it away.
                var buffer: UnsafeMutablePointer<CChar>?
                while PQgetCopyData(connection, &buffer, 0) > 0 { PQfreemem(buffer) }
                failure = failure ?? DatabaseError(kind: .query, message: "COPY to STDOUT is not supported here.")
            case PGRES_COPY_IN, PGRES_COPY_BOTH:
                PQputCopyEnd(connection, "COPY from STDIN is not supported here.")
            default:
                break
            }
        }
        if PQstatus(connection) == CONNECTION_BAD { throw lost(connection) }

        nameTypes(in: &results, types: types, connection)
        if var failure {
            failure.resultsBefore = results
            throw failure
        }
        return results
    }

    /// How many parameters the statement has that was parsed just before.
    func parameterCountOfParsed() throws -> Int {
        guard let connection else { throw DatabaseError(kind: .connection, message: "The connection is closed.") }
        let result = PQdescribePrepared(connection, "")
        defer { PQclear(result) }
        guard let result, PQstatus(connection) != CONNECTION_BAD else { throw lost(connection) }
        guard PQresultStatus(result) == PGRES_COMMAND_OK else { throw error(from: result) }
        return Int(PQnparams(result))
    }

    /// The settings that say where a string in a statement ends, as the
    /// server last told them.
    var howTextIsRead: [String] {
        [PQparameterStatus(connection, "standard_conforming_strings"), PQparameterStatus(connection, "client_encoding")].map(Self.text)
    }

    /// Those settings, and the ones that say what a date or a time is.
    var howValuesAreRead: [String] {
        howTextIsRead + ["DateStyle", "IntervalStyle", "TimeZone"].map { (name: String) in Self.text(PQparameterStatus(connection, name)) }
    }

    private func sendCancel(byUser: Bool) {
        lock.withLock {
            if byUser, canceler != nil || isInScript { userCanceled = true }
            guard let canceler else { return }
            // A handle sends once; make it fit to send again.
            if cancelWasSent { PQcancelReset(canceler) }
            cancelWasSent = true
            _ = PQcancelBlocking(canceler)
        }
    }

    private func columns(of result: OpaquePointer, _ sql: String) -> (result: QueryResult, types: [Oid]) {
        let count = PQnfields(result)
        let columns = (0..<count).map { QueryResult.Column(name: Self.text(PQfname(result, $0)), typeName: "") }
        var made = QueryResult(columns: columns)
        // By number: the server gives no names, and `editability` asks for them.
        made.source = .init(
            sql: sql,
            columns: (0..<count).map { column in
                let table = PQftable(result, column)
                return table == 0 ? nil : .init(table: String(table), name: String(PQftablecol(result, column)))
            })
        made.source?.session = howValuesAreRead
        return (made, (0..<count).map { PQftype(result, $0) })
    }

    private func values(of result: OpaquePointer, row: Int32) -> [String?] {
        (0..<PQnfields(result)).map { column in
            PQgetisnull(result, row, column) == 1 ? nil : Self.text(PQgetvalue(result, row, column))
        }
    }

    private func finish(_ done: inout QueryResult, from result: OpaquePointer) {
        let status = Self.text(PQcmdStatus(result))
        guard !status.isEmpty else { return }
        done.status = status
        done.rowsAffected = Int(Self.text(PQcmdTuples(result)))
    }

    private func error(from result: OpaquePointer) -> DatabaseError {
        func field(_ code: Character) -> String? {
            let text = Self.text(PQresultErrorField(result, Int32(code.asciiValue ?? 0)))
            return text.isEmpty ? nil : text
        }
        var error = DatabaseError(
            kind: .query,
            // The fields as libpq names them: M, D, H, P and C.
            message: field("M") ?? Self.text(PQresultErrorMessage(result)),
            detail: field("D"), hint: field("H"), position: field("P").flatMap(Int.init), code: field("C"))
        // "Permission denied for table x". A function can raise any code with
        // any text; its errors come with a context, field W.
        error.isMessageFreeOfValues = error.code == Self.sqlStateDenied && field("W") == nil
        return error
    }

    private func lost(_ connection: OpaquePointer) -> DatabaseError {
        let message = Self.text(PQerrorMessage(connection)).trimmingCharacters(in: .whitespacesAndNewlines)
        return DatabaseError(kind: .connection, message: message.isEmpty ? "The connection was lost." : message)
    }

    /// Fills in the columns' type names, asking the server for the ones not
    /// yet known. Where it cannot answer (a failed transaction), a type
    /// stays a number.
    private func nameTypes(in results: inout [QueryResult], types: [[Oid]], _ connection: OpaquePointer) {
        let unknown = Set(types.joined()).subtracting(typeNames.keys)
        if !unknown.isEmpty {
            let list = unknown.map(String.init).joined(separator: ",")
            let answer = PQexec(
                connection, "select oid, pg_catalog.format_type(oid, null) from pg_catalog.pg_type where oid in (\(list))")
            if PQresultStatus(answer) == PGRES_TUPLES_OK {
                for row in 0..<PQntuples(answer) {
                    guard let oid = Oid(Self.text(PQgetvalue(answer, row, 0))) else { continue }
                    typeNames[oid] = Self.text(PQgetvalue(answer, row, 1))
                }
            }
            PQclear(answer)
        }
        for (index, oids) in types.enumerated() {
            for (column, oid) in oids.enumerated() {
                results[index].columns[column].typeName = typeNames[oid] ?? "type \(oid)"
            }
        }
    }

    private static func text(_ pointer: UnsafePointer<CChar>?) -> String {
        pointer.map { String(cString: $0) } ?? ""
    }

    /// The types nearly every result has, so most need no question asked.
    private static let commonTypeNames: [Oid: String] = [
        16: "boolean", 17: "bytea", 18: "\"char\"", 19: "name", 20: "bigint", 21: "smallint", 23: "integer",
        25: "text", 26: "oid", 114: "json", 700: "real", 701: "double precision", 1042: "character",
        1043: "character varying", 1082: "date", 1083: "time without time zone",
        1114: "timestamp without time zone", 1184: "timestamp with time zone", 1186: "interval",
        1700: "numeric", 2950: "uuid", 3802: "jsonb",
    ]
}

extension SQLDialect {
    /// PostgreSQL's reserved words, and the unreserved ones that read as
    /// keywords where they are used.
    public static let postgres = SQLDialect(
        keywords: Set(
            """
            all alter analyze and any array as asc begin between by case cast check collate column commit
            conflict constraint create cross current_date current_time current_timestamp current_user
            database default deferrable delete desc distinct do drop else end except exists explain false
            fetch filter for foreign from full function grant group having if ilike in index inner insert
            intersect into is isnull join key language lateral left like limit materialized natural not
            notnull null nulls offset on only or order outer over partition primary procedure references
            returning revoke right rollback row rows schema select sequence set similar some table then
            to transaction trigger true truncate union unique update using vacuum values view when where
            window with
            """.split(whereSeparator: \.isWhitespace).map(String.init)),
        // Not those often used as column names (`type`, `data`, `level`, `name`).
        unreservedKeywords: Set(
            """
            abort always call cascade cascaded checkpoint close cluster concurrently copy cursor deallocate declare
            definer deferred discard domain enum exclude excluding execute extension following generated
            identity immutable include including inherits inout instead invoker isolation leakproof listen
            local lock locked mode notify nowait out owned parallel policy preceding prepare procedural
            recursive refresh reindex release rename replace restrict return returns rule savepoint security
            setof share skip stable start stored strict temp temporary ties trusted unbounded unlisten
            unlogged variadic volatile
            """.split(whereSeparator: \.isWhitespace).map(String.init)),
        // All that `pg_get_keywords()` of PostgreSQL 18 calls reserved, those
        // that can be the name of a function or type included.
        reservedWords: Set(
            """
            all analyse analyze and any array as asc asymmetric authorization binary both case cast check
            collate collation column concurrently constraint create cross current_catalog current_date
            current_role current_schema current_time current_timestamp current_user default deferrable desc
            distinct do else end except false fetch for foreign freeze from full grant group having ilike in
            initially inner intersect into is isnull join lateral leading left like limit localtime
            localtimestamp natural not notnull null offset on only or order outer overlaps placing primary
            references returning right select session_user similar some symmetric system_user table
            tablesample then to trailing true union unique user using variadic verbose when where window with
            """.split(whereSeparator: \.isWhitespace).map(String.init)),
        typeNames: Set(
            """
            anyarray anyelement bigint bigserial bit bool boolean box bpchar bytea char character cidr circle
            citext cstring date daterange decimal double float float4 float8 hstore inet int int2 int4
            int4range int8 int8range integer interval json jsonb jsonpath line lseg macaddr macaddr8 money
            name numeric numrange oid path pg_lsn point polygon precision real record regclass regproc
            regtype serial serial2 serial4 serial8 smallint smallserial text time timestamp timestamptz timetz
            tsquery tsrange tstzrange tsvector uuid varbit varchar varying void xml zone
            """.split(whereSeparator: \.isWhitespace).map(String.init)),
        // Some of these are syntax and not in `pg_proc`, such as `coalesce`.
        functions: Set(
            """
            array_agg avg bit_and bit_or bool_and bool_or count every grouping json_agg json_object_agg
            jsonb_agg jsonb_object_agg max min mode percentile_cont percentile_disc regr_slope stddev stddev_pop
            stddev_samp string_agg sum var_pop var_samp variance corr first_value lag last_value lead nth_value
            ntile ascii btrim char_length chr concat concat_ws convert_from convert_to decode encode format
            initcap length lower lpad ltrim md5 octet_length overlay position quote_ident quote_literal
            quote_nullable regexp_count regexp_match regexp_matches regexp_replace regexp_split_to_array
            regexp_split_to_table regexp_substr repeat replace reverse right rpad rtrim split_part starts_with
            string_to_array string_to_table strpos substring to_hex translate trim unistr upper left sha256 age
            date_bin date_part date_trunc extract isfinite justify_days justify_hours justify_interval make_date
            make_interval make_time make_timestamp make_timestamptz to_char to_date to_number to_timestamp abs
            cbrt ceil ceiling degrees div exp floor gcd lcm ln log mod power radians round sign sqrt trunc
            width_bucket cos sin tan json_array_elements json_build_array json_build_object
            json_extract_path_text jsonb_array_elements jsonb_array_elements_text jsonb_array_length
            jsonb_build_array jsonb_build_object jsonb_each jsonb_each_text jsonb_extract_path
            jsonb_extract_path_text jsonb_insert jsonb_object_keys jsonb_path_exists jsonb_path_query
            jsonb_path_query_array jsonb_path_query_first jsonb_populate_record jsonb_pretty jsonb_set
            jsonb_strip_nulls jsonb_to_record jsonb_to_recordset jsonb_typeof row_to_json to_json to_jsonb
            array_append array_cat array_length array_position array_prepend array_remove array_replace
            array_to_string cardinality unnest cast coalesce greatest least nullif generate_series
            generate_subscripts currval nextval setval pg_typeof pg_get_viewdef pg_get_functiondef
            pg_relation_size pg_size_pretty pg_table_size pg_total_relation_size pg_database_size
            pg_cancel_backend pg_terminate_backend pg_sleep current_setting set_config to_tsquery to_tsvector
            plainto_tsquery websearch_to_tsquery ts_rank ts_headline
            """.split(whereSeparator: \.isWhitespace).map(String.init)),
        functionsWithoutArguments: Set(
            """
            row_number rank dense_rank percent_rank cume_dist now clock_timestamp statement_timestamp
            transaction_timestamp random pi gen_random_uuid version current_database current_schema
            pg_backend_pid lastval
            """.split(whereSeparator: \.isWhitespace).map(String.init)),
        tableFunctions: Set(
            """
            generate_series generate_subscripts json_array_elements json_array_elements_text json_each
            json_each_text json_object_keys json_populate_recordset json_to_record json_to_recordset
            jsonb_array_elements jsonb_array_elements_text jsonb_each jsonb_each_text jsonb_object_keys
            jsonb_path_query jsonb_populate_recordset jsonb_to_record jsonb_to_recordset regexp_matches
            regexp_split_to_table string_to_table unnest
            """.split(whereSeparator: \.isWhitespace).map(String.init)),
        escapeStringPrefixes: ["e", "E"],
        hasDollarQuotedStrings: true,
        bodyLanguages: [
            // Not those often used as column names (`query`, `message`, `detail`).
            BodyLanguage(
                "plpgsql",
                keywords: Set(
                    """
                    assert constant continue diagnostics elseif elsif exception exit foreach loop notice open
                    perform raise reverse rowtype slice stacked warning while
                    """.split(whereSeparator: \.isWhitespace).map(String.init))),
            BodyLanguage("sql"),
        ],
        blockCommentsNest: true, foldsBareNames: true)
}
