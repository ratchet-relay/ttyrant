import CMariaDB
import DatabaseDriver
import Foundation

/// MySQL, and MariaDB, through MariaDB Connector/C. This module is the only
/// one that imports it, and it uses only the `mysql_*` calls Oracle's own
/// client library has too, so either library could stand behind it.
///
/// A connection is made the way the mysql command makes one: what the
/// settings leave out comes from the `[client]` group of `~/.my.cnf` and the
/// other option files, which the library reads by itself, and no host means
/// the local server's socket.
public struct MySQLDriver: DatabaseDriver {
    public init() {}

    public var id: String { "mysql" }
    public var name: String { "MySQL" }

    public var connectionFields: [ConnectionField] {
        let usesSSL = ConnectionField.Condition("ssl-mode", in: ["required", "verify_identity"], hides: false)
        return [
            // `connect` also takes a `url` setting, `mysql://user@host:port/database`,
            // for the query tab's connection line; the form does not show it.
            ConnectionField(id: "host", label: "Host", placeholder: "such as localhost", isRequired: true),
            ConnectionField(id: "port", label: "Port", kind: .number, placeholder: "3306"),
            ConnectionField(id: "database", label: "Database", placeholder: "none"),
            ConnectionField(id: "user", label: "User", placeholder: NSUserName()),
            ConnectionField(id: "password", label: "Password", kind: .secret, placeholder: "from ~/.my.cnf"),
        ] + ConnectionField.sshTunnel + [
            // The library checks a certificate and its host name together, so
            // there is no choice of the certificate alone.
            ConnectionField(
                id: "ssl-mode", label: "Mode",
                kind: .choice([
                    .init("", "Automatic", note: "Uses SSL if the server offers it and plain text if not."),
                    .init("disabled", "Disable", note: "Never uses SSL."),
                    .init("required", "Require", note: "Uses SSL or does not connect. Does not check that it is the right server."),
                    .init("verify_identity", "Verify certificate and host name", note: "Uses SSL or does not connect, and checks that it is the right server."),
                ]), section: .ssl),
            ConnectionField(
                id: "ssl-ca", label: "CA Certificate", kind: .file, placeholder: "the driver's default", section: .ssl,
                condition: usesSSL),
            ConnectionField(
                id: "ssl-cert", label: "Client Certificate", kind: .file, placeholder: "none", section: .ssl,
                condition: usesSSL),
            ConnectionField(
                id: "ssl-key", label: "Client Key", kind: .file, placeholder: "none", section: .ssl, condition: usesSSL),
            ConnectionField(
                id: "ssl-cipher", label: "Cipher", placeholder: "any (for TLS 1.2 and older)", section: .ssl,
                condition: usesSSL),
        ]
    }

    public var dialect: SQLDialect { .mysql }
    public var urlSchemes: [String] { ["mysql", "mariadb"] }
    public var defaultPort: Int? { 3306 }
    public var databaseField: String? { "database" }
    public var hasSchemas: Bool { false }

    /// In any case: a server may list `INFORMATION_SCHEMA`.
    public func isSystemDatabase(_ name: String) -> Bool {
        ["mysql", "sys", "information_schema", "performance_schema"].contains(name.lowercased())
    }

    /// `ALTER TABLE` takes no view. Nothing renames a function or a procedure: it would have to be dropped.
    public func statement(renaming object: CatalogObject, to name: String) throws -> String {
        guard object.kind == .view else { return dialect.statement(renaming: object, to: name) }
        func qualified(_ name: String) -> String { [object.schema, name].compactMap { $0 }.map(dialect.identifier).joined(separator: ".") }
        return "RENAME TABLE \(qualified(object.name)) TO \(qualified(name))"
    }

    /// `DROP TABLE ... CASCADE` parses and does nothing, and a truncated
    /// table always counts from 1 again, so neither is offered.
    public var capabilities: DriverCapabilities {
        // A trigger here cannot be switched off, has no comment, and holds its own body.
        DriverCapabilities(
            replaceableKinds: [.view], renamableKinds: [.table, .view], canDesignTables: true,
            autoIncrementTypes: ["tinyint", "smallint", "mediumint", "int", "bigint"],
            onUpdateTypes: ["timestamp", "datetime"],
            collatedTypes: ["char", "varchar", "tinytext", "text", "mediumtext", "longtext", "enum", "set"],
            columnTypes: [
                "int", "bigint", "varchar(255)", "text", "tinyint(1)", "datetime", "timestamp", "date", "decimal", "json",
                "int unsigned", "bigint unsigned", "smallint", "double", "float", "char(36)", "time", "mediumtext", "longtext",
                "blob", "varbinary(255)", "enum('a','b')",
            ],
            otherColumnTypes: [
                "mediumint", "year", "binary", "bit", "tinytext", "tinyblob", "mediumblob", "longblob",
                "smallint unsigned", "mediumint unsigned", "tinyint unsigned", "decimal unsigned", "geometry", "point",
                "linestring", "polygon", "set('a','b')",
            ],
            neededLengths: ["varchar": 255, "varbinary": 255], typesNeedingLength: ["decimal", "varchar", "varbinary"],
            typeAliases: ["integer": "int", "numeric": "decimal", "dec": "decimal"],
            typesWithLength: [
                ["char", "varchar"], ["binary", "varbinary"], ["bit"], ["decimal"], ["float", "double"],
                ["datetime", "timestamp", "time"], ["tinyint"],
            ],
            typesWithDecimals: ["decimal", "float", "double"],
            // InnoDB refuses SET DEFAULT.
            foreignKeyActions: ["NO ACTION", "RESTRICT", "CASCADE", "SET NULL"],
            // InnoDB makes a hash index a btree one, and says nothing.
            indexMethods: ["btree", "fulltext", "spatial"], uniqueIndexesAreConstraints: true,
            canEditRoutines: true, routineSyntax: Self.routineSyntax, duplicateParts: [.foreignKeys, .triggers],
            maintenance: [
                .init("Analyze", statement: "ANALYZE TABLE"),
                .init(
                    "Optimize", statement: "OPTIMIZE TABLE",
                    warning: """
                        Depending on its storage engine, the table may be locked until it is done. It may be built again, \
                        which needs room on the server's disk for a second copy.
                        """),
                .init("Check", statement: "CHECK TABLE"),
            ],
            databaseOptions: [
                .init(id: "charset", label: "Character Set"), .init(id: "collation", label: "Collation", isLongList: true),
            ],
            planning: PlanSupport(parameters: .sampleValues, changesRefusal: MySQLPlan.changesRefusal),
            hasTableStatistics: true, hasTableList: true, editabilityClearsWarnings: true)
    }

    public func statement(creatingDatabase name: String, options: [String: String]) throws -> String {
        var words = ["CREATE DATABASE \(dialect.identifier(name))"]
        if let charset = options["charset"] { words.append("CHARACTER SET \(dialect.identifier(charset))") }
        if let collation = options["collation"] { words.append("COLLATE \(dialect.identifier(collation))") }
        return words.joined(separator: " ")
    }

    public func template(creating kind: CatalogObject.Kind, named name: String) -> String? {
        switch kind {
        case .table, .foreignTable, .materializedView: nil
        case .view: "CREATE VIEW \(name) AS\nSELECT 1 AS id;\n"
        case .function:
            """
            CREATE FUNCTION \(name)()
            RETURNS INT
            DETERMINISTIC
            \(startingBody(for: RoutineHeader(kind: kind, name: "", returns: "INT")));

            """
        case .procedure:
            """
            CREATE PROCEDURE \(name)()
            \(startingBody(for: RoutineHeader(kind: kind, name: "")));

            """
        }
    }

    public func startingBody(for header: RoutineHeader) -> String {
        "BEGIN\n    \(header.kind == .function ? "RETURN NULL;" : "-- Your code goes here.")\nEND"
    }

    private static let routineSyntax = RoutineSyntax(
        functionModes: [], procedureModes: ["IN", "OUT", "INOUT"], argumentNamesAreOptional: false, hasDefaults: false,
        returnsSets: false, languages: [], returnTypes: [], usualType: "INT",
        options: [
            .init("Result for the same arguments", [
                .init("Can differ", "NOT DETERMINISTIC"), .init("Always the same", "DETERMINISTIC"),
            ]),
            .init("Data", [
                .init("Not said", "CONTAINS SQL"), .init("Uses none", "NO SQL"), .init("Reads it", "READS SQL DATA"),
                .init("Changes it", "MODIFIES SQL DATA"),
            ]),
            .init("Runs as", [
                .init("Its definer", "SQL SECURITY DEFINER"), .init("The user who calls it", "SQL SECURITY INVOKER"),
            ]),
        ],
        clauseStarts: ["COMMENT", "LANGUAGE", "NOT", "DETERMINISTIC", "CONTAINS", "NO", "READS", "MODIFIES", "SQL"],
        bodyStarts: [
            "BEGIN", "RETURN", "SELECT", "INSERT", "UPDATE", "DELETE", "REPLACE", "SET", "CALL", "IF", "CASE", "LOOP", "REPEAT",
            "WHILE", "WITH", "TRUNCATE", "CREATE", "ALTER", "DROP", "SIGNAL", "PREPARE", "EXECUTE", "START", "COMMIT", "ROLLBACK",
            "DO", "LOAD", "LOCK", "ANALYZE", "OPTIMIZE", "SHOW", "TABLE", "VALUES",
        ], declaresInSections: false)

    /// MySQL can only drop a routine and make it again. `prepare` has seen by
    /// then that the server takes the new one.
    public func script(changing routine: CatalogObject, to definition: String) -> TableScript {
        let name = MySQLConnection.qualified(routine.schema, routine.name)
        return TableScript(
            statements: ["DROP \(routine.kind.rawValue.uppercased()) IF EXISTS \(name)", definition.withoutLastSemicolon],
            isAtomic: false)
    }

    /// What a procedure gives back goes in variables, which are shown after it.
    public func call(_ routine: CatalogNode, named name: String) -> String? {
        let parameters = routine.parameters ?? []
        func variable(_ parameter: RoutineParameter) -> String { "@" + dialect.identifier(parameter.name ?? "value") }
        let arguments = parameters.map { parameter in
            CallArgument(
                parameter.mode == nil ? "NULL" : variable(parameter),
                note: [parameter.mode, parameter.name, parameter.type].compactMap { $0 }.joined(separator: " "))
        }
        guard routine.kind == "procedure" else { return CallArgument.call("SELECT \(name)", arguments) }
        let given = parameters.filter { $0.mode == "INOUT" }.map { "SET \(variable($0)) = NULL;\n" }.joined()
        let back = parameters.filter { $0.mode != nil }.map(variable)
        return given + CallArgument.call("CALL \(name)", arguments)
            + (back.isEmpty ? "" : "SELECT \(back.joined(separator: ", "));\n")
    }

    /// As mysqldump does: times in UTC, a zero in an `AUTO_INCREMENT` column
    /// kept, dates of zeros let in, and backslashes in strings meaning what
    /// they do here. The session is put back as it was.
    public func insertSession(copyingTable: Bool) -> InsertSession {
        let mode = "SET sql_mode = 'NO_AUTO_VALUE_ON_ZERO'"
        let zone = "SET time_zone = '+00:00'"
        var opening = ["SET @ttyrant_sql_mode = @@sql_mode, @ttyrant_time_zone = @@time_zone", mode, zone]
        var closing = ["SET sql_mode = @ttyrant_sql_mode, time_zone = @ttyrant_time_zone"]
        if copyingTable {
            opening += ["SET @ttyrant_foreign_keys = @@foreign_key_checks", "SET foreign_key_checks = 0"]
            closing.append("SET foreign_key_checks = @ttyrant_foreign_keys")
        }
        func script(_ statements: [String]) -> String { statements.map { $0 + ";\n" }.joined() }
        return InsertSession(reading: [mode, zone], opening: script(opening), closing: script(closing))
    }

    public func literal(_ value: String?, type: String) -> String {
        guard let value else { return "NULL" }
        let word = type.prefix { $0.isLetter }
        switch word {
        case "tinyint", "smallint", "mediumint", "int", "bigint", "decimal", "float", "double", "year":
            if isPlainNumber(value) { return value }
        case "binary", "varbinary", "blob", "bit", "geometry", "vector":
            // As the connection gives bytes. With no digits it would be a name.
            if value == "0x" { return "''" }
            if value.hasPrefix("0x") { return value }
        default: break
        }
        return MySQLConnection.string(value)
    }

    /// A float is printed with six digits, and as a double with all it has.
    public func wholeValue(of column: String, type: String) -> String {
        type.lowercased().hasPrefix("float") ? "\(column) + 0e0" : column
    }

    public func savable(_ settings: ConnectionSettings) -> ConnectionSettings {
        var kept = withoutSecrets(settings)
        if let url = settings.values["url"] { kept.values["url"] = Self.withoutPassword(url) }
        return kept
    }

    /// `mysql://user:secret@host/db?password=secret` loses both.
    static func withoutPassword(_ url: String) -> String {
        guard var parts = URLComponents(string: url.trimmingCharacters(in: .whitespaces)),
            ["mysql", "mariadb"].contains(parts.scheme?.lowercased())
        else { return url }
        parts.password = nil
        parts.queryItems = parts.queryItems?.filter { $0.name.lowercased() != "password" }
        if parts.queryItems?.isEmpty == true { parts.queryItems = nil }
        return parts.string ?? url
    }

    public func connect(_ settings: ConnectionSettings) async throws -> any DatabaseConnection {
        let endpoint = try Endpoint(settings)
        return try await withCheckedThrowingContinuation { continuation in
            // Connecting blocks, on the network and on name lookup.
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try MySQLConnection(endpoint) as any DatabaseConnection })
            }
        }
    }
}

/// Where and how to connect, from the settings: a URL first, then the
/// fields, which win.
struct Endpoint: Sendable {
    /// How hard to insist on TLS, as the mysql command's `--ssl-mode` says it.
    enum TLS: String, Sendable {
        /// Plain text.
        case disabled
        /// TLS when the server offers it, its certificate not checked: what
        /// psql does by default. The default here too.
        case preferred
        /// TLS or no connection, its certificate not checked.
        case required
        /// TLS with a certificate a trusted authority signed, for the host
        /// named. The library checks both together, so the two modes are one.
        case verifyCA = "verify_ca"
        case verifyIdentity = "verify_identity"
    }

    var host: String?
    var port: UInt32 = 0
    var socket: String?
    var user: String?
    var password: String?
    var database: String?
    var tls: TLS = .preferred
    /// A file of authorities to trust, for the verifying modes.
    var certificateAuthority: String?
    /// The files of the certificate that says who we are, and of its key.
    var clientCertificate: String?
    var clientKey: String?
    /// The ciphers allowed, as OpenSSL lists them. TLS 1.3 has its own and
    /// does not heed this.
    var cipher: String?
    /// The way there when it is through SSH.
    var tunnel: SSHTunnelLease?

    init(_ settings: ConnectionSettings) throws {
        try settings.requireTunnelIfOn()
        tunnel = settings.tunnel
        var values: [String: String] = [:]
        if let url = settings["url"] { values = try Self.values(fromURL: url) }
        for key in ["host", "port", "database", "user", "password"] {
            if let value = settings[key] { values[key] = value }
        }
        // With no mode chosen the other fields do not count.
        if let mode = settings["ssl-mode"] {
            values["ssl-mode"] = mode
            for key in ["ssl-ca", "ssl-cert", "ssl-key"] {
                if let path = settings.path(key) { values[key] = path }
            }
            if let cipher = settings["ssl-cipher"] { values["ssl-cipher"] = cipher }
        }
        if let host = values["host"] {
            // A path is a socket, as libpq takes one.
            if host.hasPrefix("/") { socket = host } else { self.host = host }
        }
        if let port = values["port"] {
            guard let number = UInt32(port), number > 0, number < 65536 else {
                throw DatabaseError(kind: .connection, message: "The port \(port) is not a port number.")
            }
            self.port = number
        }
        user = values["user"]
        password = values["password"]
        database = values["database"]
        if let mode = values["ssl-mode"] {
            guard let tls = TLS(rawValue: mode.lowercased()) else {
                throw DatabaseError(
                    kind: .connection,
                    message: "ssl-mode \(mode) is not one of DISABLED, PREFERRED, REQUIRED, VERIFY_CA, VERIFY_IDENTITY.")
            }
            self.tls = tls
        }
        certificateAuthority = values["ssl-ca"]
        clientCertificate = values["ssl-cert"]
        clientKey = values["ssl-key"]
        cipher = values["ssl-cipher"]
    }

    /// `mysql://user:password@host:port/database?ssl-mode=required&ssl-ca=/path`.
    private static func values(fromURL url: String) throws -> [String: String] {
        guard let parts = URLComponents(string: url.trimmingCharacters(in: .whitespaces)),
            ["mysql", "mariadb"].contains(parts.scheme?.lowercased())
        else {
            throw DatabaseError(
                kind: .connection, message: "Not a MySQL URL. Write it as mysql://user@host:port/database.")
        }
        var values: [String: String] = [:]
        values["host"] = parts.host.flatMap { $0.isEmpty ? nil : $0 }
        values["port"] = parts.port.map(String.init)
        values["user"] = parts.user
        values["password"] = parts.password
        let path = parts.path.drop { $0 == "/" }
        values["database"] = path.isEmpty ? nil : String(path)
        for item in parts.queryItems ?? [] {
            guard let value = item.value, !value.isEmpty else { continue }
            switch item.name.lowercased().replacingOccurrences(of: "_", with: "-") {
            case "ssl-mode": values["ssl-mode"] = value
            case "ssl-ca": values["ssl-ca"] = value
            case "password": values["password"] = value
            case "socket": values["host"] = value
            default: break
            }
        }
        return values
    }

    /// Whether it reaches the local server through its socket: no host, or
    /// `localhost`, and no port; or a socket's path for a host.
    var usesSocket: Bool { tunnel == nil && (socket != nil || (!usesTCPToLocalhost && (host == nil || host == "localhost"))) }

    /// A port with no host, or `localhost`: TCP to this machine.
    var usesTCPToLocalhost: Bool { socket == nil && port != 0 && (host == nil || host == "localhost") }

    /// Opens a connection as these settings say, or throws what the server
    /// or the library said.
    func open() throws -> UnsafeMutablePointer<MYSQL> {
        MySQLConnection.libraryReady
        guard let mysql = mysql_init(nil) else {
            throw DatabaseError(kind: .connection, message: "out of memory")
        }
        var timeout: UInt32 = 10
        mysql_options(mysql, MYSQL_OPT_CONNECT_TIMEOUT, &timeout)
        mysql_options(mysql, MYSQL_SET_CHARSET_NAME, "utf8mb4")
        // What the settings leave out, as the mysql command reads it.
        mysql_options(mysql, MYSQL_READ_DEFAULT_GROUP, "client")
        // Every plugin it needs is built in; none is loaded from anywhere,
        // whatever MARIADB_PLUGIN_DIR says.
        mysql_options(mysql, MYSQL_PLUGIN_DIR, "/nonexistent/ttyrant/mariadb/plugin")
        mysql_options4(mysql, MYSQL_OPT_CONNECT_ATTR_ADD, "program_name", "TTYrant")
        var no: CChar = 0
        var yes: CChar = 1
        switch tls {
        case .disabled:
            // With no check asked for and none insisted on, TLS is not used.
            mysql_options(mysql, MYSQL_OPT_SSL_VERIFY_SERVER_CERT, &no)
        case .preferred, .required:
            // Despite its name it lets a server without TLS through when no
            // check is asked for; CLIENT_SSL below is what refuses one.
            mysql_options(mysql, MYSQL_OPT_SSL_VERIFY_SERVER_CERT, &no)
            mysql_options(mysql, MYSQL_OPT_SSL_ENFORCE, &yes)
        case .verifyCA, .verifyIdentity:
            mysql_options(mysql, MYSQL_OPT_SSL_VERIFY_SERVER_CERT, &yes)
        }
        // Any of these has the library use TLS, so none is given when it is off.
        if tls != .disabled {
            if let certificateAuthority { mysql_options(mysql, MYSQL_OPT_SSL_CA, certificateAuthority) }
            if let clientCertificate { mysql_options(mysql, MYSQL_OPT_SSL_CERT, clientCertificate) }
            if let clientKey { mysql_options(mysql, MYSQL_OPT_SSL_KEY, clientKey) }
            if let cipher { mysql_options(mysql, MYSQL_OPT_SSL_CIPHER, cipher) }
        }
        // The library takes no host, or `localhost`, to mean the socket and
        // then ignores the port. A port given means TCP.
        var host = host
        var port = port
        if let tunnel {
            // The library checks a certificate against the host it connects
            // to, and not at all for 127.0.0.1. So it is told the database's
            // own name, which it then checks whenever a check is asked for,
            // here or in `~/.my.cnf`. The option is the one call Oracle's
            // library does not have: see the patch in Vendor/mariadb.
            mysql_options(mysql, MARIADB_OPT_TLS_PEER_NAME, host ?? "localhost")
            host = "127.0.0.1"
            port = UInt32(tunnel.port)
        } else if usesTCPToLocalhost {
            var tcp = MYSQL_PROTOCOL_TCP.rawValue
            mysql_options(mysql, MYSQL_OPT_PROTOCOL, &tcp)
            host = "localhost"
        }

        // Several statements in one run, each with its own result.
        var flags = UInt(1 << 16) /* CLIENT_MULTI_STATEMENTS */ | UInt(1 << 17) /* CLIENT_MULTI_RESULTS */
        // Refuses a server without TLS before signing in: see the patch in Vendor/mariadb.
        if tls == .required { flags |= UInt(1 << 11) /* CLIENT_SSL */ }
        guard mysql_real_connect(mysql, host, user, password, database, port, socket, flags) != nil else {
            var error = MySQLConnection.error(mysql, kind: .connection)
            // Unknown database. Not 1044, access denied: the list leaves that
            // one out too, and it would be taken for one that is gone.
            error.refusesOnlyDatabase = error.code == "1049"
            mysql_close(mysql)
            throw error
        }
        if tls == .required, mysql_get_ssl_cipher(mysql) == nil {
            mysql_close(mysql)
            throw DatabaseError(kind: .connection, message: "ssl-mode is REQUIRED, but the server does not offer TLS.")
        }
        return mysql
    }
}

final class MySQLConnection: DatabaseConnection, @unchecked Sendable {
    /// Everything that touches `mysql` runs here, one thing at a time: a
    /// connection allows one thread in it.
    private let queue = DispatchQueue(label: "ttyrant.mysql.connection", qos: .userInitiated)
    private var mysql: UnsafeMutablePointer<MYSQL>?
    /// The server's number for this connection, which `KILL QUERY` names.
    private let threadID: UInt
    private let endpoint: Endpoint
    /// Why a new connection would not serve as well, once something the
    /// server tracks for the session has changed; it does not change back.
    private var sessionChange: String?
    /// Goes up when a statement sets something in the session.
    private(set) var settingsVersion = 0
    /// The database the session is on, which `USE` changes.
    private var sessionDatabase: String?
    /// Whether a statement has failed since the server was last asked if a transaction is open:
    /// it can have ended it, and the error does not say.
    private var hasFailed = false
    /// The result an export is reading, between `startFetch` and `endFetch`.
    private var fetching: UnsafeMutablePointer<MYSQL_RES>?
    private var fetchingBinary: [Bool] = []
    /// What `restrict` was given; nil on a connection that may do anything.
    /// Read and set on `queue`.
    var limits: ReadLimits?

    /// Guards what `cancel` shares with a running query.
    private let lock = NSLock()
    private var isRunning = false
    private var userCanceled = false
    /// Of what `reading` runs now. Set and read on `queue`.
    var stopRequest: StopRequest?

    let summary: String
    let place: ServerPlace?
    let database: String?
    /// Set only as it opens, but by the tests, which have no MariaDB.
    var isMariaDB: Bool

    /// The library sets up its own state once, before the first connection.
    static let libraryReady: Void = { _ = mysql_server_init(0, nil, nil) }()

    private static let queryInterrupted: UInt32 = 1317
    private static let binaryCharset: UInt32 = 63

    init(_ endpoint: Endpoint) throws {
        self.endpoint = endpoint
        let mysql = try endpoint.open()
        self.mysql = mysql
        threadID = mysql_thread_id(mysql)
        database = endpoint.database
        sessionDatabase = endpoint.database
        // Have the server say when a statement leaves something in the
        // session (a variable, a temporary table), for reasonToStayOpen.
        if mysql_query(mysql, "SET SESSION session_track_state_change = ON") == 0 {
            mysql_free_result(mysql_store_result(mysql))
        }
        let server = Self.text(mysql_get_server_info(mysql))
        isMariaDB = server.localizedCaseInsensitiveContains("mariadb")
        let product = isMariaDB ? "MariaDB" : "MySQL"
        let version = server.split(separator: "-").first.map(String.init) ?? server
        let isTunneled = endpoint.tunnel != nil
        let port = endpoint.port != 0 ? endpoint.port : isTunneled ? 3306 : mysql.pointee.port
        let host = isTunneled ? endpoint.host ?? "localhost" : Self.text(mysql.pointee.host)
        let address = endpoint.usesSocket ? "local" : "\(host):\(port)"
        let place = ServerPlace(login: "\(Self.text(mysql.pointee.user))@\(address)", product: "\(product) \(version)")
        self.place = place
        summary = "\(place.login)/\(endpoint.database ?? ""), \(place.product)"
    }

    deinit {
        // Nothing else can be using it now.
        mysql_close(mysql)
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

    /// The server answers in rows: the table, what was done, the kind of
    /// message and its text. A table it could not work on is a row as well.
    /// An engine that cannot do it gets a note and no status: a warning here,
    /// as nothing was done.
    func maintain(_ sql: String, onMessage: @escaping @Sendable (ServerMessage) -> Void) async throws {
        let rows = try await run(sql, rowLimit: .max).flatMap(\.rows).filter { $0.count >= 4 }
        let hasStatus = rows.contains { $0[2]?.lowercased() == "status" }
        for row in rows {
            let kind = row[2] ?? ""
            let level: ServerMessage.Level =
                switch kind.lowercased() {
                case "error": .error
                case "warning": .warning
                case "note" where !hasStatus: .warning
                default: .info
                }
            onMessage(ServerMessage(level: level, text: "\(kind): \(row[3] ?? "")"))
        }
    }

    func cancel() {
        kill(byUser: true)
    }

    func close() async {
        await onQueue {
            mysql_close(self.mysql)
            self.mysql = nil
        }
    }

    func databases() async throws -> [String] {
        try await onQueue { try self.runBlocking("SHOW DATABASES", rowLimit: .max).first?.rows.compactMap { $0[0] } ?? [] }
    }

    /// The tables and views of the database it is on, each with its
    /// columns, then its functions and procedures. MySQL has no schemas inside a database, so they are the top
    /// of the tree.
    func catalog() async throws -> [CatalogNode] {
        let sql = """
            SELECT t.TABLE_NAME, t.TABLE_TYPE, c.COLUMN_NAME, c.COLUMN_TYPE
            FROM information_schema.TABLES t
            LEFT JOIN information_schema.COLUMNS c
              ON c.TABLE_SCHEMA = t.TABLE_SCHEMA AND c.TABLE_NAME = t.TABLE_NAME
            WHERE t.TABLE_SCHEMA = DATABASE()
            ORDER BY t.TABLE_NAME, c.ORDINAL_POSITION
            """
        let (rows, routines) = try await onQueue {
            (try self.runBlocking(sql, rowLimit: .max).first?.rows ?? [], try self.routines())
        }
        var tables: [CatalogNode] = []
        for row in rows {
            guard let table = row[0] else { continue }
            if tables.last?.name != table {
                tables.append(CatalogNode(name: table, kind: (row[1] ?? "").hasSuffix("VIEW") ? "view" : "table"))
            }
            if let column = row[2] {
                tables[tables.count - 1].children.append(CatalogNode(name: column, kind: "column", detail: row[3]))
            }
        }
        return tables + routines
    }

    /// As the server reported it with the last `USE`. Asking would clear the
    /// warnings and row counts the user's next statement may be about.
    func currentDatabase() async -> String? {
        await withCheckedContinuation { done in
            queue.async { done.resume(returning: self.sessionDatabase) }
        }
    }

    func reasonToStayOpen() async -> String? {
        await withCheckedContinuation { done in
            queue.async {
                guard self.mysql != nil else { return done.resume(returning: nil) }
                done.resume(returning: self.isInTransactionBlocking() ? "in a transaction" : self.sessionChange)
            }
        }
    }

    func isInTransaction() async -> Bool {
        await withCheckedContinuation { done in
            queue.async { done.resume(returning: self.isInTransactionBlocking()) }
        }
    }

    private func isInTransactionBlocking() -> Bool {
        guard let mysql else { return false }
        if hasFailed, fetching == nil {
            // Any answer says it. This one leaves the warnings the user may ask for.
            try? execute("SHOW WARNINGS LIMIT 0", mysql)
            hasFailed = false
        }
        return mysql.pointee.server_status & UInt32(SERVER_STATUS_IN_TRANS) != 0
    }

    /// In a read-only transaction, one statement only, its rows streamed
    /// from the server as they are asked for.
    func fetch(
        _ sql: String, batchSize: Int, limit: Int?,
        handle: @escaping @Sendable (_ columns: [QueryResult.Column], _ rows: [[String?]]) async throws -> Bool
    ) async throws {
        try await withTaskCancellationHandler {
            let columns = try await onQueue { try self.startFetch(sql) }
            do {
                var handed = 0
                while true {
                    try Task.checkCancellation()
                    let count = min(batchSize, (limit ?? .max) - handed)
                    guard count > 0 else { break }
                    let rows = try await onQueue { try self.fetchRows(count) }
                    handed += rows.count
                    guard try await handle(columns, rows), rows.count == count else { break }
                }
            } catch {
                await onQueue { self.endFetch() }
                throw error
            }
            await onQueue { self.endFetch() }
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

    private func onQueue(_ body: @escaping @Sendable () -> Void) async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            queue.async {
                body()
                done.resume()
            }
        }
    }

    func open() throws -> UnsafeMutablePointer<MYSQL> {
        guard let mysql else { throw DatabaseError(kind: .connection, message: "The connection is closed.") }
        return mysql
    }

    private func startRunning() {
        lock.withLock {
            isRunning = true
            userCanceled = false
        }
    }

    /// How the session reads strings now.
    static func dialect(of mysql: UnsafeMutablePointer<MYSQL>) -> SQLDialect {
        var dialect = SQLDialect.mysql
        if mysql.pointee.server_status & UInt32(SERVER_STATUS_NO_BACKSLASH_ESCAPES) != 0 {
            dialect.stringsUseBackslashEscapes = false
        }
        return dialect
    }

    /// Runs what was typed, a statement at a time: stopping one at the row
    /// limit stops all that was sent with it. What ran before stands, in an
    /// open transaction too.
    private func runScript(_ sql: String, rowLimit: Int) throws -> [QueryResult] {
        let mysql = try open()
        let dialect = Self.dialect(of: mysql)
        let pieces = SQLScript.pieces(in: sql, dialect: dialect)
        let statements = pieces?.flatMap { $0.statements(dialect: dialect) } ?? SQLScript.statements(in: sql, dialect: dialect)
        // With `DELIMITER` lines, which the server does not know, never the text as it is.
        guard statements.count > 1 || pieces != nil else {
            var results = try runBlocking(sql, rowLimit: rowLimit)
            if let statement = statements.first { Self.markSkipped(&results, statement) }
            return results
        }
        startRunning()
        defer { lock.withLock { isRunning = false } }
        var results: [QueryResult] = []
        for statement in statements {
            if lock.withLock({ userCanceled }) {
                throw DatabaseError(kind: .canceled, message: "The query was stopped.", resultsBefore: results)
            }
            do {
                results += try send(statement.text, mysql, rowLimit: rowLimit)
            } catch var error as DatabaseError {
                error.position = error.position.map { $0 + statement.offset }
                error.resultsBefore = results + error.resultsBefore
                throw error
            }
            Self.markSkipped(&results, statement)
        }
        return results
    }

    /// For statements that run as one, those of a called procedure too: the
    /// stop at the limit ends them all.
    private static func markSkipped(_ results: inout [QueryResult], _ statement: SQLScript.Statement) {
        guard statement.isRest || statement.words.first == "call", let last = results.indices.last, results[last].isCutShort else { return }
        results[last].skippedRest = true
    }

    /// With `isCleanup`, it runs after a stop as well.
    func runBlocking(_ sql: String, rowLimit: Int, isCleanup: Bool = false) throws -> [QueryResult] {
        let mysql = try open()
        startRunning()
        defer { lock.withLock { isRunning = false } }
        // From here on a stop reaches the statement itself.
        if !isCleanup { try stopRequest?.check() }
        return try send(sql, mysql, rowLimit: rowLimit)
    }

    func send(_ sql: String, _ mysql: UnsafeMutablePointer<MYSQL>, rowLimit: Int) throws -> [QueryResult] {
        var results: [QueryResult] = []
        let bytes = Array(sql.utf8)
        guard mysql_real_query(mysql, bytes, UInt(bytes.count)) == 0 else { throw failure(mysql, sql, results) }
        while true {
            if let result = mysql_use_result(mysql) {
                var read = read(result, rowLimit: rowLimit)
                read.result.source = .init(sql: sql, columns: Self.sources(of: result))
                read.result.source?.session = [String(settingsVersion)]
                if read.isCutShort {
                    // Stop the server sending what will not be shown. Any
                    // statements sent along with it do not run.
                    kill(byUser: false)
                    mysql_free_result(result)
                    results.append(read.result)
                    drainResults(mysql)
                    return results
                }
                mysql_free_result(result)
                if mysql_errno(mysql) != 0 { throw failure(mysql, sql, results) }
                results.append(read.result)
            } else if mysql_field_count(mysql) == 0 {
                results.append(done(mysql))
                // Only here: after an answer with rows, the library still has
                // what it was told before, as by a statement of our own.
                countSettings(mysql)
                noteSessionChange(mysql)
            } else {
                throw failure(mysql, sql, results)
            }
            let next = mysql_next_result(mysql)
            if next > 0 { throw failure(mysql, sql, results) }
            if next < 0 {
                // A stopped SLEEP() returns 1 instead of failing: stopped is
                // stopped, whatever the statement made of it.
                if lock.withLock({ userCanceled }) {
                    throw DatabaseError(kind: .canceled, message: "The query was stopped.", resultsBefore: results)
                }
                return results
            }
        }
    }

    private static func sources(of result: UnsafeMutablePointer<MYSQL_RES>) -> [QueryResult.Source.Column?] {
        (0..<mysql_num_fields(result)).map { index in
            let field = mysql_fetch_field_direct(result, index).pointee
            let (table, name) = (text(field.org_table), text(field.org_name))
            return table.isEmpty || name.isEmpty ? nil : .init(schema: text(field.db), table: table, name: name)
        }
    }

    /// Runs several statements as one thing to stop: a stop that comes
    /// between two of them is seen by `checkCanceled`.
    func inOneRun<T>(_ body: () throws -> T) rethrows -> T {
        startRunning()
        defer { lock.withLock { isRunning = false } }
        return try body()
    }

    /// In `inOneRun`, what is not to be stopped once it is sent.
    func withoutStopping(_ body: () throws -> Void) rethrows {
        lock.withLock { isRunning = false }
        defer { lock.withLock { isRunning = true } }
        try body()
    }

    func checkCanceled() throws {
        try stopRequest?.check()
        if lock.withLock({ userCanceled }) { throw DatabaseError(kind: .canceled, message: "The query was stopped.") }
    }

    /// Up to `rowLimit` rows, marked cut short when there were more.
    private func read(_ result: UnsafeMutablePointer<MYSQL_RES>, rowLimit: Int) -> (result: QueryResult, isCutShort: Bool) {
        let fields = fields(of: result)
        var rows: [[String?]] = []
        while let row = mysql_fetch_row(result) {
            guard rows.count < rowLimit else {
                return (QueryResult(columns: fields.columns, rows: rows, isCutShort: true), true)
            }
            rows.append(values(row, result, fields.binary))
        }
        let count = rows.count
        return (QueryResult(columns: fields.columns, rows: rows, status: "\(count) \(count == 1 ? "row" : "rows")"), false)
    }

    /// The status of a statement that returned no rows, in the mysql
    /// command's words.
    private func done(_ mysql: UnsafeMutablePointer<MYSQL>) -> QueryResult {
        let affected = mysql_affected_rows(mysql)
        // All ones: the statement does not say.
        let count: Int? = affected == UInt64.max ? nil : Int(affected)
        var status = "Query OK, \(count ?? 0) \(count == 1 ? "row" : "rows") affected"
        let warnings = mysql_warning_count(mysql)
        if warnings > 0 { status += ", \(warnings) \(warnings == 1 ? "warning" : "warnings")" }
        if let info = mysql_info(mysql).map({ String(cString: $0) }), !info.isEmpty { status += " (\(info))" }
        return QueryResult(status: status, rowsAffected: count)
    }

    /// Reads away what is left of a run after it stopped, so the connection
    /// is fit for the next query.
    private func drainResults(_ mysql: UnsafeMutablePointer<MYSQL>) {
        while mysql_more_results(mysql) != 0, mysql_next_result(mysql) == 0 {
            mysql_free_result(mysql_use_result(mysql))
        }
    }

    /// Counts a statement that set something in the session.
    private func countSettings(_ mysql: UnsafeMutablePointer<MYSQL>) {
        var data: UnsafePointer<CChar>?
        var length = 0
        let isSet = [SESSION_TRACK_SYSTEM_VARIABLES, SESSION_TRACK_STATE_CHANGE].contains {
            mysql_session_track_get_first(mysql, $0, &data, &length) == 0
        }
        if isSet { settingsVersion += 1 }
    }

    /// What the server says the last statement left in the session. `USE`
    /// is noted as the database it is on, and is nothing to lose: a new
    /// connection can be made to that one.
    private func noteSessionChange(_ mysql: UnsafeMutablePointer<MYSQL>) {
        var data: UnsafePointer<CChar>?
        var length = 0
        if mysql_session_track_get_first(mysql, SESSION_TRACK_SCHEMA, &data, &length) == 0 {
            sessionDatabase = data.map {
                String(decoding: UnsafeRawBufferPointer(start: $0, count: length), as: UTF8.self)
            }
        } else if sessionChange == nil, mysql_session_track_get_first(mysql, SESSION_TRACK_STATE_CHANGE, &data, &length) == 0 {
            sessionChange = "holds session state (SET, variables or temporary tables)"
        }
    }

    private func startFetch(_ sql: String) throws -> [QueryResult.Column] {
        try checkMayRun()
        let mysql = try open()
        try execute("START TRANSACTION READ ONLY", mysql)
        // One statement only: no second one can slip a write in.
        mysql_set_server_option(mysql, MYSQL_OPTION_MULTI_STATEMENTS_OFF)
        startRunning()
        let bytes = Array(sql.utf8)
        guard mysql_real_query(mysql, bytes, UInt(bytes.count)) == 0, let result = mysql_use_result(mysql) else {
            let error =
                mysql_errno(mysql) != 0
                ? failure(mysql, sql, []) : DatabaseError(kind: .query, message: "The query returned no rows to export.")
            endFetch()
            throw error
        }
        fetching = result
        let fields = fields(of: result)
        fetchingBinary = fields.binary
        return fields.columns
    }

    private func fetchRows(_ count: Int) throws -> [[String?]] {
        let mysql = try open()
        guard let result = fetching else { return [] }
        var rows: [[String?]] = []
        while rows.count < count, let row = mysql_fetch_row(result) {
            rows.append(values(row, result, fetchingBinary))
        }
        if rows.count < count, mysql_errno(mysql) != 0 { throw failure(mysql, "", []) }
        return rows
    }

    private func endFetch() {
        guard let mysql else { return }
        if let result = fetching {
            // Rows still to come are stopped, not read.
            if mysql_eof(result) == 0 { kill(byUser: false) }
            mysql_free_result(result)
            fetching = nil
        }
        lock.withLock { isRunning = false }
        drainResults(mysql)
        mysql_set_server_option(mysql, MYSQL_OPTION_MULTI_STATEMENTS_ON)
        try? execute("ROLLBACK", mysql)
    }

    func execute(_ sql: String, _ mysql: UnsafeMutablePointer<MYSQL>) throws {
        guard mysql_query(mysql, sql) == 0 else { throw failure(mysql, sql, []) }
        mysql_free_result(mysql_store_result(mysql))
    }

    /// Stops the statement running on this connection, from another one, as
    /// the mysql command does on Control-C. The lock is held throughout, so
    /// a stop meant for one query cannot reach the next.
    private func kill(byUser: Bool) {
        lock.withLock {
            guard isRunning else { return }
            if byUser { userCanceled = true }
            guard let killer = try? endpoint.open() else { return }
            _ = mysql_query(killer, "KILL QUERY \(threadID)")
            mysql_close(killer)
        }
    }

    private func fields(of result: UnsafeMutablePointer<MYSQL_RES>) -> (columns: [QueryResult.Column], binary: [Bool]) {
        let count = mysql_num_fields(result)
        var columns: [QueryResult.Column] = []
        var binary: [Bool] = []
        for index in 0..<count {
            let field = mysql_fetch_field_direct(result, index).pointee
            columns.append(QueryResult.Column(name: Self.text(field.name), typeName: Self.typeName(field)))
            binary.append(Self.isBinary(field))
        }
        return (columns, binary)
    }

    private func values(_ row: MYSQL_ROW, _ result: UnsafeMutablePointer<MYSQL_RES>, _ binary: [Bool]) -> [String?] {
        let lengths = mysql_fetch_lengths(result)
        return binary.indices.map { column in
            guard let value = row[column] else { return nil }
            let bytes = UnsafeRawBufferPointer(start: value, count: Int(lengths?[column] ?? 0))
            // Bytes as the mysql command shows them with --binary-as-hex.
            if binary[column] { return "0x" + bytes.map { String(format: "%02X", $0) }.joined() }
            return String(decoding: bytes, as: UTF8.self)
        }
    }

    /// What went wrong with the statement that ran last.
    private func failure(_ mysql: UnsafeMutablePointer<MYSQL>, _ sql: String, _ before: [QueryResult]) -> DatabaseError {
        var error = Self.error(mysql, kind: .query)
        // Nobody is left to ask on a connection that is lost.
        if error.kind != .connection { hasFailed = true }
        if mysql_errno(mysql) == Self.queryInterrupted, lock.withLock({ userCanceled }) {
            error = DatabaseError(kind: .canceled, message: "The query was stopped.")
        } else {
            error.position = Self.position(of: error.message, in: sql, dialect: Self.dialect(of: mysql))
        }
        error.resultsBefore = before
        drainResults(mysql)
        return error
    }

    static func error(_ mysql: UnsafeMutablePointer<MYSQL>, kind: DatabaseError.Kind) -> DatabaseError {
        let number = mysql_errno(mysql)
        let message = text(mysql_error(mysql))
        // 2000 and up are the client's own: the server is gone or was never reached.
        let lost = number >= 2000 && number < 3000
        return DatabaseError(
            kind: lost ? .connection : kind, message: message.isEmpty ? "could not connect" : message,
            code: number == 0 ? nil : String(number))
    }

    /// MySQL points at a syntax error by quoting the text from there on:
    /// `... near 'frm t' at line 1`. Where that text is in what ran, when
    /// it is there once, or once on that line of a single statement.
    static func position(of message: String, in sql: String, dialect: SQLDialect = .mysql) -> Int? {
        guard let near = message.range(of: "near '"), let end = message.range(of: "' at line ", options: .backwards),
            near.upperBound <= end.lowerBound
        else { return nil }
        let quoted = String(message[near.upperBound..<end.lowerBound])
        // It read to the end, and something is still missing.
        if quoted.isEmpty { return sql.unicodeScalars.count + 1 }
        /// The first place from `start` on that begins before `end`, when it is the only one.
        func only(from start: String.Index, before end: String.Index) -> (place: String.Index?, isTwice: Bool) {
            guard let first = sql.range(of: quoted, options: .literal, range: start..<sql.endIndex)?.lowerBound, first < end
            else { return (nil, false) }
            let next = sql.unicodeScalars.index(after: first)
            let second = sql.range(of: quoted, options: .literal, range: next..<sql.endIndex)?.lowerBound
            return second.map { $0 < end } == true ? (nil, true) : (first, false)
        }
        var found = only(from: sql.startIndex, before: sql.endIndex)
        if found.isTwice, let number = Int(message[end.upperBound...].prefix(while: \.isNumber)),
            isOneStatement(sql, dialect), let line = line(number, of: sql) {
            found = only(from: line.lowerBound, before: line.upperBound)
        }
        return found.place.map { sql.unicodeScalars.distance(from: sql.startIndex, to: $0) + 1 }
    }

    /// Whether what was sent is known to be one statement. The server counts
    /// lines from the start of the one that failed, and does not say which that is.
    private static func isOneStatement(_ sql: String, _ dialect: SQLDialect) -> Bool {
        let statements = SQLScript.statements(in: sql, dialect: dialect)
        return statements.count == 1 && (!statements[0].isRest || statements[0].isOneRoutine)
    }

    /// A line as the server counts them: from 1, after the space a statement starts with.
    private static func line(_ number: Int, of sql: String) -> Range<String.Index>? {
        let bytes = sql.utf8
        guard var start = bytes.firstIndex(where: { $0 != 32 && !(9...13).contains($0) }) else { return nil }
        for _ in 1..<max(number, 1) {
            guard let end = bytes[start...].firstIndex(of: 10) else { return nil }
            start = bytes.index(after: end)
        }
        return start..<(bytes[start...].firstIndex(of: 10) ?? sql.endIndex)
    }

    private static func isBinary(_ field: MYSQL_FIELD) -> Bool {
        guard field.charsetnr == binaryCharset else { return false }
        switch field.type {
        case MYSQL_TYPE_TINY_BLOB, MYSQL_TYPE_MEDIUM_BLOB, MYSQL_TYPE_LONG_BLOB, MYSQL_TYPE_BLOB,
            MYSQL_TYPE_VAR_STRING, MYSQL_TYPE_STRING, MYSQL_TYPE_VARCHAR, MYSQL_TYPE_BIT, MYSQL_TYPE_GEOMETRY,
            MYSQL_TYPE_VECTOR:
            return true
        default:
            return false
        }
    }

    /// The type as a column definition writes it, as near as a result's
    /// description allows: it does not say a column's length.
    static func typeName(_ field: MYSQL_FIELD) -> String {
        let binary = field.charsetnr == binaryCharset
        let flags = field.flags
        let base: String
        switch field.type {
        case MYSQL_TYPE_DECIMAL, MYSQL_TYPE_NEWDECIMAL: base = "decimal"
        case MYSQL_TYPE_TINY: base = "tinyint"
        case MYSQL_TYPE_SHORT: base = "smallint"
        case MYSQL_TYPE_INT24: base = "mediumint"
        case MYSQL_TYPE_LONG: base = "int"
        case MYSQL_TYPE_LONGLONG: base = "bigint"
        case MYSQL_TYPE_FLOAT: base = "float"
        case MYSQL_TYPE_DOUBLE: base = "double"
        case MYSQL_TYPE_NULL: base = "null"
        case MYSQL_TYPE_TIMESTAMP, MYSQL_TYPE_TIMESTAMP2: base = "timestamp"
        case MYSQL_TYPE_DATE, MYSQL_TYPE_NEWDATE: base = "date"
        case MYSQL_TYPE_TIME, MYSQL_TYPE_TIME2: base = "time"
        case MYSQL_TYPE_DATETIME, MYSQL_TYPE_DATETIME2: base = "datetime"
        case MYSQL_TYPE_YEAR: base = "year"
        case MYSQL_TYPE_BIT: base = "bit"
        case MYSQL_TYPE_JSON: base = "json"
        case MYSQL_TYPE_GEOMETRY: base = "geometry"
        case MYSQL_TYPE_VECTOR: base = "vector"
        case MYSQL_TYPE_ENUM: base = "enum"
        case MYSQL_TYPE_SET: base = "set"
        case MYSQL_TYPE_VARCHAR, MYSQL_TYPE_VAR_STRING: base = binary ? "varbinary" : "varchar"
        case MYSQL_TYPE_STRING:
            if flags & UInt32(ENUM_FLAG) != 0 {
                base = "enum"
            } else if flags & UInt32(SET_FLAG) != 0 {
                base = "set"
            } else {
                base = binary ? "binary" : "char"
            }
        case MYSQL_TYPE_TINY_BLOB, MYSQL_TYPE_MEDIUM_BLOB, MYSQL_TYPE_LONG_BLOB, MYSQL_TYPE_BLOB:
            base = binary ? "blob" : "text"
        default: base = "type \(field.type.rawValue)"
        }
        let numeric = [
            MYSQL_TYPE_DECIMAL, MYSQL_TYPE_NEWDECIMAL, MYSQL_TYPE_TINY, MYSQL_TYPE_SHORT, MYSQL_TYPE_INT24,
            MYSQL_TYPE_LONG, MYSQL_TYPE_LONGLONG, MYSQL_TYPE_FLOAT, MYSQL_TYPE_DOUBLE,
        ].contains(field.type)
        return numeric && flags & UInt32(UNSIGNED_FLAG) != 0 ? base + " unsigned" : base
    }

    private static func text(_ pointer: UnsafePointer<CChar>?) -> String {
        pointer.map { String(cString: $0) } ?? ""
    }

    private static func text(_ pointer: UnsafeMutablePointer<CChar>?) -> String {
        text(UnsafePointer(pointer))
    }
}

extension SQLDialect {
    /// MySQL's reserved words, and the unreserved ones that read as keywords
    /// where they are used. Names are quoted with backticks, and `"` quotes a
    /// string unless the server runs with ANSI_QUOTES.
    public static let mysql = SQLDialect(
        keywords: Set(
            """
            add all alter analyze and as asc before between both by call cascade case change check collate
            column condition constraint continue convert create cross current_date current_time
            current_timestamp current_user cursor database databases declare default delete desc describe
            distinct distinctrow div drop dual each else elseif enclosed escaped exists exit explain false
            fetch for force foreign from fulltext generated grant group having if ignore in index infile
            inner inout insert interval into is iterate join key keys kill lateral leading leave left like
            limit lines load lock loop match modifies natural not null on optimize option optionally or
            order out outer outfile over partition primary procedure purge range read reads recursive
            references regexp release rename repeat replace require resignal restrict return revoke right
            rlike schema schemas select separator set show signal spatial sql sql_calc_found_rows
            starting stored straight_join table terminated then to trailing trigger true undo union unique
            unlock unsigned update usage use using values virtual when where while window with write xor
            zerofill
            """.split(whereSeparator: \.isWhitespace).map(String.init)),
        // Not those often used as column names (`status`, `type`, `data`, `level`).
        unreservedKeywords: Set(
            """
            after algorithm auto_increment begin charset commit committed deterministic do duplicate
            end engine events execute function handler isolation local logs no prepare privileges
            processlist returns rollback savepoint security session start temporary transaction truncate
            uncommitted until view
            """.split(whereSeparator: \.isWhitespace).map(String.init)),
        typeNames: Set(
            """
            bigint binary bit blob bool boolean char character date datetime dec decimal double enum fixed
            float geometry int integer json linestring longblob longtext mediumblob mediumint mediumtext
            multipoint multipolygon national nchar numeric nvarchar point polygon precision real serial
            smallint text time timestamp tinyblob tinyint tinytext varbinary varchar varying vector year
            """.split(whereSeparator: \.isWhitespace).map(String.init)),
        functions: Set(
            """
            avg bit_and bit_or bit_xor count group_concat json_arrayagg json_objectagg max min std stddev
            stddev_pop stddev_samp sum var_pop var_samp variance any_value grouping first_value lag last_value
            lead nth_value ntile ascii bin char char_length concat concat_ws elt export_set field find_in_set
            format from_base64 hex insert instr lcase left length locate lower lpad ltrim md5 mid octet_length
            ord position quote regexp_instr regexp_like regexp_replace regexp_substr repeat replace reverse
            right rpad rtrim sha1 sha2 soundex space strcmp substr substring substring_index to_base64 trim
            ucase unhex upper adddate addtime convert_tz date date_add date_format date_sub datediff day dayname
            dayofmonth dayofweek dayofyear extract from_days from_unixtime hour last_day makedate maketime
            microsecond minute month monthname period_add period_diff quarter sec_to_time second str_to_date
            subdate subtime time time_format time_to_sec timediff timestamp timestampadd timestampdiff to_days
            unix_timestamp week weekday weekofyear year yearweek abs acos asin atan atan2 ceil ceiling conv cos
            cot crc32 degrees exp floor ln log log10 log2 mod pow power radians rand round sign sin sqrt tan
            truncate json_array json_array_append json_contains json_contains_path json_depth json_extract
            json_insert json_keys json_length json_merge_patch json_merge_preserve json_object json_overlaps
            json_pretty json_quote json_remove json_replace json_search json_set json_type json_unquote
            json_valid json_value cast coalesce convert greatest if ifnull interval isnull least nullif
            bin_to_uuid uuid_to_bin is_uuid inet_aton inet_ntoa inet6_aton inet6_ntoa last_insert_id get_lock
            release_lock sleep benchmark
            """.split(whereSeparator: \.isWhitespace).map(String.init)),
        functionsWithoutArguments: Set(
            """
            row_number rank dense_rank percent_rank cume_dist now curdate curtime sysdate utc_date utc_time
            utc_timestamp pi uuid uuid_short version database schema user connection_id found_rows row_count
            """.split(whereSeparator: \.isWhitespace).map(String.init)),
        identifierQuotes: [QuotePair("`", "`")],
        stringQuotes: ["'", "\""],
        stringsUseBackslashEscapes: true,
        // `--` starts a comment only when a space or a control character follows it.
        lineCommentStarts: ["-- ", "--\t", "#", "--\r", "--\u{0B}", "--\u{0C}"],
        hasDelimiterCommand: true)
}
