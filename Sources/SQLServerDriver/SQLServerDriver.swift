import CFreeTDS
import DatabaseDriver
import Foundation

/// SQL Server and Azure SQL, through FreeTDS's db-lib. This module is the only
/// one that imports it. The library reads no configuration file and no environment variable:
/// see the patch in Vendor/freetds.
public struct SQLServerDriver: DatabaseDriver {
    public init() {}

    public var id: String { "sqlserver" }
    public var name: String { "SQL Server" }

    public var connectionFields: [ConnectionField] {
        [
            // `connect` also takes a `url` setting, `sqlserver://user@host:port/database`,
            // for the query tab's connection line; the form does not show it.
            ConnectionField(id: "host", label: "Host", placeholder: "such as localhost", isRequired: true),
            ConnectionField(id: "port", label: "Port", kind: .number, placeholder: "1433"),
            ConnectionField(id: "database", label: "Database", placeholder: "the user's default"),
            ConnectionField(id: "user", label: "User", isRequired: true),
            ConnectionField(id: "password", label: "Password", kind: .secret),
        ] + ConnectionField.sshTunnel + [
            ConnectionField(
                id: "encrypt", label: "Mode",
                kind: .choice([
                    .init("", "Verify certificate and host name", note: "Encrypts or does not connect, and checks that it is the right server."),
                    .init("strict", "Strict", note: "The same, with TDS 8.0: for SQL Server 2022 and newer, and Azure SQL."),
                    .init("trust", "Do not verify", note: "Encrypts or does not connect. Does not check that it is the right server."),
                ]), section: .ssl),
            ConnectionField(
                id: "ca-file", label: "CA Certificate", kind: .file, placeholder: "the system's authorities", section: .ssl,
                condition: .init("encrypt", in: ["", "strict"], hides: false)),
        ]
    }

    public var dialect: SQLDialect { .sqlServer }
    public var urlSchemes: [String] { ["sqlserver", "mssql"] }
    public var defaultPort: Int? { 1433 }
    public var databaseField: String? { "database" }
    public var serverDatabase: String? { "master" }

    public func isSystemSchema(_ name: String) -> Bool {
        let name = name.lowercased()
        return ["sys", "information_schema", "guest"].contains(name) || name.hasPrefix("db_")
    }

    public func isSystemDatabase(_ name: String) -> Bool {
        ["master", "model", "msdb", "tempdb"].contains(name.lowercased())
    }

    public func insertSession(copyingTable: Bool) -> InsertSession { InsertSession(reading: [], opening: "", closing: "") }

    public func literal(_ value: String?, type: String) -> String {
        guard let value else { return "NULL" }
        switch type.lowercased().prefix(while: { $0.isLetter || $0.isNumber }) {
        case "tinyint", "smallint", "int", "bigint", "decimal", "numeric", "float", "real", "money", "smallmoney", "bit":
            if isPlainNumber(value) { return value }
        case "binary", "varbinary", "image", "timestamp", "rowversion":
            if value.hasPrefix("0x") { return value }
        case "char", "varchar", "text", "date", "time", "datetime", "datetime2", "smalldatetime", "datetimeoffset", "uniqueidentifier":
            if value.allSatisfy(\.isASCII) { return Self.quoted(value) }
        default: break
        }
        return "N" + Self.quoted(value)
    }

    private static func quoted(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "''") + "'" }

    public func wholeValue(of column: String, type: String) -> String { column }

    public func savable(_ settings: ConnectionSettings) -> ConnectionSettings {
        var kept = withoutSecrets(settings)
        if let url = settings.values["url"] { kept.values["url"] = Self.withoutPassword(url) }
        return kept
    }

    /// `sqlserver://user:secret@host/db?password=secret` loses both.
    static func withoutPassword(_ url: String) -> String {
        guard var parts = URLComponents(string: url.trimmingCharacters(in: .whitespaces)),
            SQLServerDriver().urlSchemes.contains(parts.scheme?.lowercased() ?? "")
        else { return url }
        parts.password = nil
        parts.queryItems = parts.queryItems?.filter { $0.name.lowercased() != "password" }
        if parts.queryItems?.isEmpty == true { parts.queryItems = nil }
        return parts.string ?? url
    }

    public func connect(_ settings: ConnectionSettings) async throws -> any DatabaseConnection {
        let endpoint = try SQLServerEndpoint(settings)
        return try await withCheckedThrowingContinuation { continuation in
            // Connecting blocks, on the network and on name lookup.
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try SQLServerConnection(endpoint) as any DatabaseConnection })
            }
        }
    }
}

/// Where and how to connect, from the settings: a URL first, then the
/// fields, which win.
struct SQLServerEndpoint: Sendable {
    enum Encryption: String, Sendable {
        /// TLS with a certificate that a trusted authority signed for the host named.
        case verify
        /// The same, before anything of SQL Server's own protocol.
        case strict
        /// TLS or no connection, its certificate not checked.
        case trust
    }

    var host: String
    var port: UInt16 = 1433
    var user: String
    var password: String?
    var database: String?
    var encryption: Encryption = .verify
    /// A file of authorities to trust; the system's when nil.
    var certificateAuthority: String?
    /// The way there when it is through SSH.
    var tunnel: SSHTunnelLease?

    init(_ settings: ConnectionSettings) throws {
        try settings.requireTunnelIfOn()
        tunnel = settings.tunnel
        var values: [String: String] = [:]
        if let url = settings["url"] { values = try Self.values(fromURL: url) }
        for key in ["host", "port", "database", "user", "password", "encrypt"] {
            if let value = settings[key] { values[key] = value }
        }
        if let path = settings.path("ca-file") { values["ca-file"] = path }

        guard let host = values["host"] else { throw Self.problem("The host is missing.") }
        guard !host.contains("\\") else {
            throw Self.problem("A named instance, as in \(host), cannot be looked up. Give the host and the port the instance listens on.")
        }
        self.host = host
        if let port = values["port"] {
            guard let number = UInt16(port), number > 0 else { throw Self.problem("The port \(port) is not a port number.") }
            self.port = number
        }
        guard let user = values["user"] else { throw Self.problem("The user is missing. Only SQL Server logins can be used.") }
        self.user = user
        password = values["password"]
        database = values["database"]
        if let mode = values["encrypt"] {
            guard let encryption = Encryption(rawValue: mode.lowercased()) else {
                throw Self.problem("encrypt=\(mode) is not one of verify, strict and trust.")
            }
            self.encryption = encryption
        }
        // One left over from another mode does not count.
        certificateAuthority = encryption == .trust ? nil : values["ca-file"]
        if let certificateAuthority, !FileManager.default.isReadableFile(atPath: certificateAuthority) {
            throw Self.problem("The CA certificate \(certificateAuthority) cannot be read.")
        }
    }

    private static func problem(_ message: String) -> DatabaseError { DatabaseError(kind: .connection, message: message) }

    /// `sqlserver://user:password@host:port/database?encrypt=strict&ca-file=/path`.
    private static func values(fromURL url: String) throws -> [String: String] {
        guard let parts = URLComponents(string: url.trimmingCharacters(in: .whitespaces)),
            SQLServerDriver().urlSchemes.contains(parts.scheme?.lowercased() ?? "")
        else { throw problem("Not a SQL Server URL. Write it as sqlserver://user@host:port/database.") }
        var values: [String: String] = [:]
        values["host"] = parts.host.flatMap { $0.isEmpty ? nil : $0 }
        values["port"] = parts.port.map(String.init)
        values["user"] = parts.user
        values["password"] = parts.password
        let path = parts.path.drop { $0 == "/" }
        values["database"] = path.isEmpty ? nil : String(path)
        for item in parts.queryItems ?? [] {
            guard let value = item.value, !value.isEmpty else { continue }
            let name = item.name.lowercased()
            if ["encrypt", "ca-file", "password"].contains(name) { values[name] = value }
        }
        return values
    }

    /// FreeTDS's first connections race in what it sets up once, so one is made alone. Until one
    /// has been made, each waits for the one before it.
    private static let first = NSLock()
    nonisolated(unsafe) private static var hasConnected = false

    /// Opens a connection as these settings say, or throws what the server
    /// or the library said.
    func open() throws -> OpaquePointer {
        SQLServerConnection.libraryReady
        Self.first.lock()
        if Self.hasConnected {
            Self.first.unlock()
            return try login()
        }
        defer { Self.first.unlock() }
        let opened = try login()
        Self.hasConnected = true
        return opened
    }

    private func login() throws -> OpaquePointer {
        guard let login = dblogin() else { throw Self.problem("out of memory") }
        defer { dbloginfree(login) }
        func set(_ value: String, _ which: Int32, _ what: String) throws {
            guard !value.utf8.contains(0), dbsetlname(login, value, which) == SUCCEED else { throw Self.problem("The \(what) is too long.") }
        }
        // Always set: without a version the library tries older ones, which know no encryption.
        dbsetlversion(login, BYTE(DBVERSION_74))
        try set(user, Int32(DBSETUSER), "user")
        if let password { try set(password, Int32(DBSETPWD), "password") }
        if let database { try set(database, Int32(DBSETDBNAME), "database's name") }
        try set("TTYrant", Int32(DBSETAPP), "app's name")
        try set("UTF-8", Int32(DBSETCHARSET), "character set")
        try set(encryption == .strict ? "strict" : "require", Int32(DBSETENCRYPTION), "encryption")
        // Always set too: a path, or none for a certificate that is not checked.
        dbsetlcafile(login, encryption == .trust ? "" : certificateAuthority ?? "/etc/ssl/cert.pem")
        var server = "\(host):\(port)"
        if let tunnel {
            server = "127.0.0.1:\(tunnel.port)"
            // The certificate is for the database's own name.
            dbsetlcerthost(login, host)
        }
        let said = Said()
        guard let opened = said.hears({ tdsdbopen(login, server, 1) }) else { throw failure(said) }
        return opened
    }

    /// Why there is no connection.
    private func failure(_ said: Said) -> DatabaseError {
        let errors = said.messages.filter { $0.severity > 10 }
        // Cannot open the database. A failed login is reported after it.
        if let refused = errors.first(where: { $0.number == 4060 }) {
            var error = DatabaseError(kind: .connection, message: refused.text, code: "4060")
            error.refusesOnlyDatabase = true
            return error
        }
        if let refused = errors.first { return DatabaseError(kind: .connection, message: refused.text, code: String(refused.number)) }
        let place = "\(host):\(port)"
        let numbers = Set(said.libraryErrors.map(\.number))
        if numbers.contains(Int32(SYBEUHST)) { return Self.problem("The host \(host) was not found.") }
        if let refused = said.libraryErrors.first(where: { $0.number == Int32(SYBEFCON) }), refused.reason > 0 {
            var error = Self.problem("The server's certificate was not accepted: \(Self.reason(refused.reason, host: host)).")
            error.hint = "Give the certificate of the authority that signed it, or choose not to verify it."
            return error
        }
        if let unreachable = said.libraryErrors.first(where: { $0.number == Int32(SYBECONN) }), unreachable.reason > 0 {
            return Self.problem("\(place) could not be reached: \(String(cString: strerror(unreachable.reason))).")
        }
        if numbers.contains(Int32(SYBETIME)) { return Self.problem("\(place) did not answer in time.") }
        var error = Self.problem("The server at \(place) did not complete the sign-in.")
        if encryption == .strict { error.hint = "It may not support strict encryption." }
        return error
    }

    /// OpenSSL's reasons for refusing a certificate that a user is likely to meet.
    private static func reason(_ code: Int32, host: String) -> String {
        switch code {
        case 9: "it is not valid yet"
        case 10: "it has expired"
        case 18: "it is self-signed"
        case 19, 20, 21: "it is signed by an authority that is not trusted"
        case 62, 64: "it is for another host than \(host)"
        default: "error \(code)"
        }
    }
}

extension SQLDialect {
    /// The words a query is colored with. Completion and the rest of T-SQL are issue 673's.
    public static let sqlServer = SQLDialect(
        keywords: Set(
            """
            add all alter and any as asc authorization backup begin between break browse bulk by cascade case check checkpoint
            close clustered coalesce collate column commit compute constraint contains containstable continue convert create cross
            current current_date current_time current_timestamp current_user cursor database dbcc deallocate declare default delete
            deny desc disk distinct distributed double drop dump else end errlvl escape except exec execute exists exit external
            fetch file fillfactor for foreign freetext freetexttable from full function goto grant group having holdlock identity
            identity_insert identitycol if in index inner insert intersect into is join key kill left like lineno load merge
            national nocheck nonclustered not null nullif of off offsets on open opendatasource openquery openrowset openxml option
            or order outer over percent pivot plan precision primary print proc procedure public raiserror read readtext
            reconfigure references replication restore restrict return revert revoke right rollback rowcount rowguidcol rule save
            schema securityaudit select session_user set setuser shutdown some statistics system_user table tablesample textsize
            then to top tran transaction trigger truncate tsequal union unique unpivot update updatetext use user values varying
            view waitfor when where while with within writetext
            """.split(whereSeparator: \.isWhitespace).map(String.init)),
        unreservedKeywords: Set(
            "apply catch go isolation nolock output partition returns throw try".split(separator: " ").map(String.init)),
        typeNames: Set(
            """
            bigint binary bit char date datetime datetime2 datetimeoffset decimal float geography geometry hierarchyid image int json
            money nchar ntext numeric nvarchar real rowversion smalldatetime smallint smallmoney sql_variant sysname text time timestamp tinyint
            uniqueidentifier varbinary varchar vector xml
            """.split(whereSeparator: \.isWhitespace).map(String.init)),
        identifierQuotes: [QuotePair("[", "]"), QuotePair("\"", "\"")],
        blockCommentsNest: true)
}
