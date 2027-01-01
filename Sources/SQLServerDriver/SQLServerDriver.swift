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
            ConnectionField(
                id: "auth", label: "Authentication",
                kind: .choice([
                    .init("", "SQL Server login", note: "With a user and a password of the server's own."),
                    .init("entra", "Entra ID", note: EntraToken().note),
                ])),
            ConnectionField(id: "user", label: "User", condition: .init("auth", in: [""]), isRequired: true),
            ConnectionField(id: "password", label: "Password", kind: .secret, condition: .init("auth", in: [""])),
            ConnectionField(id: "tenant", label: "Tenant", placeholder: "the az command's default", condition: .init("auth", in: ["entra"])),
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
    public var capabilities: DriverCapabilities {
        DriverCapabilities(
            replaceableKinds: [.view], renamableKinds: [.table, .view, .function, .procedure], hasTransactionalDDL: true, canDesignTables: true,
            identityTypes: ["tinyint", "smallint", "int", "bigint", "decimal", "numeric"],
            collatedTypes: ["char", "varchar", "nchar", "nvarchar", "text", "ntext"],
            columnTypes: [
                "int", "bigint", "nvarchar(255)", "nvarchar(max)", "bit", "datetime2", "date", "decimal(18,2)", "uniqueidentifier",
                "varchar(255)", "varchar(max)", "smallint", "tinyint", "float", "real", "datetimeoffset", "time", "money", "varbinary(max)",
                "datetime",
            ],
            otherColumnTypes: [
                "numeric", "char", "nchar", "varbinary", "binary", "smalldatetime", "smallmoney", "rowversion", "xml", "geography", "geometry",
                "hierarchyid", "sql_variant", "text", "ntext", "image",
            ],
            neededLengths: ["varchar": 255, "nvarchar": 255, "varbinary": 255, "char": 1, "nchar": 1, "binary": 1],
            typesNeedingLength: ["varchar", "nvarchar", "varbinary", "char", "nchar", "binary", "decimal", "numeric"],
            typeAliases: ["integer": "int", "dec": "decimal", "timestamp": "rowversion"],
            typesWithLength: [
                ["char", "varchar", "nchar", "nvarchar"], ["binary", "varbinary"], ["decimal", "numeric"], ["datetime2", "datetimeoffset", "time"], ["vector"],
            ],
            typesWithDecimals: ["decimal", "numeric"], foreignKeyActions: ["NO ACTION", "CASCADE", "SET NULL", "SET DEFAULT"],
            indexMethods: ["nonclustered", "clustered", "nonclustered columnstore"], orderedIndexMethods: ["nonclustered", "clustered"],
            // It refuses a value too, but for a session that asks to give one.
            hasIdentityAlways: false, canDisableTriggers: true, hasTriggerComments: true, canEditRoutines: true, duplicateParts: [.foreignKeys, .triggers],
            maintenance: Self.maintenance,
            databaseOptions: [.init(id: "collation", label: "Collation", isLongList: true)], canSetSchema: false,
            editabilityClearsWarnings: true)
    }

    private static let maintenance: [TableMaintenance] = [
        .init(
            "Rebuild", object: "Indexes", statement: "ALTER INDEX ALL ON", end: " REBUILD",
            warning: """
                Nothing can write to the table until it is done, and most queries that read it have to wait too. Each index is written anew, \
                which needs room on the server's disk for a second copy. One that is disabled is enabled by it.
                """),
        .init("Reorganize", object: "Indexes", statement: "ALTER INDEX ALL ON", end: " REORGANIZE"),
        .init("Update", object: "Statistics", statement: "UPDATE STATISTICS"),
        .init("Check", statement: "DBCC CHECKTABLE (", end: ")", quotesName: true),
    ]
    public var urlSchemes: [String] { ["sqlserver", "mssql"] }
    public var defaultPort: Int? { 1433 }
    public var databaseField: String? { "database" }
    public var serverDatabase: String? { "master" }

    public func isSystemSchema(_ name: String) -> Bool {
        let name = name.lowercased()
        return Self.systemSchemas.contains(name)
    }

    /// The server's own, and one for each of its fixed roles.
    private static let systemSchemas: Set = [
        "sys", "information_schema", "guest", "db_owner", "db_accessadmin", "db_securityadmin", "db_ddladmin", "db_backupoperator",
        "db_datareader", "db_datawriter", "db_denydatareader", "db_denydatawriter",
    ]

    public func isSystemDatabase(_ name: String) -> Bool {
        ["master", "model", "msdb", "tempdb"].contains(name.lowercased())
    }

    /// The longest name there can be, in UTF-16 units.
    static let longestName = 128

    /// `sp_rename` takes the new name as it is, and cuts one that is too long. It leaves the old one in the text of a
    /// module: see `SQLServerConnection.script(renaming:to:)`.
    public func statement(renaming object: CatalogObject, to name: String) throws -> String {
        guard name.utf16.count <= Self.longestName else {
            throw DatabaseError(kind: .query, message: "The name is too long: SQL Server takes \(Self.longestName) characters.")
        }
        let old = SQLServerConnection.qualified(object.schema, object.name)
        return "EXEC sp_rename \(Self.quoted(old, prefix: "N")), \(Self.quoted(name, prefix: "N")), N'OBJECT'"
    }

    public func statement(creatingDatabase name: String, options: [String: String]) throws -> String {
        guard let collation = options["collation"] else { return "CREATE DATABASE \(dialect.identifier(name))" }
        // It is a word and no name, so it cannot be in brackets. After a space, another statement could begin.
        guard collation.allSatisfy({ $0 == "_" || ($0.isASCII && ($0.isLetter || $0.isNumber)) }) else {
            throw DatabaseError(kind: .query, message: "There is no collation \(collation).")
        }
        return "CREATE DATABASE \(dialect.identifier(name)) COLLATE \(collation)"
    }

    /// `sqlcmd` has QUOTED_IDENTIFIER off, and then the server takes no row for a table with a filtered index or an indexed computed column.
    /// It is read before a batch runs, so it needs one of its own.
    public func insertSession(copyingTable: Bool) -> InsertSession {
        InsertSession(
            opening: "SET ANSI_NULLS, ANSI_PADDING, ANSI_WARNINGS, ARITHABORT, CONCAT_NULL_YIELDS_NULL, QUOTED_IDENTIFIER ON;\nGO\n", maxRows: 1000)
    }

    /// Only where one of them is the table's own identity: the server refuses this for a table without one, and then wants
    /// a value for it. A query can give the identity of another table.
    public func givingIdentities(to table: String, columns: [String]) -> (before: String, after: String)? {
        let object = "OBJECT_ID(\(Self.quoted(table, prefix: "N")))"
        let isOne = columns.map { "COLUMNPROPERTY(\(object), \(Self.quoted($0, prefix: "N")), 'IsIdentity') = 1" }.joined(separator: " OR ")
        func set(_ value: String) -> String { "IF \(isOne) SET IDENTITY_INSERT \(table) \(value);" }
        return (set("ON"), set("OFF"))
    }

    public func literal(_ value: String?, type: String) -> String {
        guard let value else { return "NULL" }
        let isNumber = !value.isEmpty && value.utf8.allSatisfy { (0x30...0x39).contains($0) || "+-.eE".utf8.contains($0) }
        switch type.lowercased().prefix(while: { $0.isLetter || $0.isNumber }) {
        // Never as strings: in a statement of several rows one would take the type of the numbers beside it.
        case "tinyint", "smallint", "int", "bigint", "decimal", "numeric", "money", "smallmoney", "bit":
            if isNumber { return value }
        case "float", "real":
            // With an exponent it is a float, and keeps the sign of -0.
            if isNumber { return value.lowercased().contains("e") ? value : value + "e0" }
        case "datetime", "smalldatetime":
            // With a space the session's DATEFORMAT says which is the day.
            return Self.quoted(value.replacingOccurrences(of: " ", with: "T"))
        case "binary", "varbinary", "image", "timestamp", "rowversion", "udt":
            if value.hasPrefix("0x") { return value }
        case "char", "varchar", "text", "date", "time", "datetime2", "datetimeoffset", "uniqueidentifier":
            // A longer one beside one of the last line's would be cut at 4,000: the column of the statement is then
            // `nvarchar(4000)`. With the N it is `nvarchar(max)`.
            if value.utf8.count <= 4000, value.utf8.allSatisfy({ $0 < 128 }) { return Self.quoted(value) }
        default: break
        }
        return Self.quoted(value, prefix: "N")
    }

    /// The server drops a backslash at the end of a line with the line end, even in a string. So another such pair
    /// is written after it, for the server to drop instead. Doubling both is not enough before a return alone, where a
    /// long text and a short one are read differently. In pieces put together with `+`, a few thousand such
    /// lines are more than the server can take.
    ///
    /// For what is dropped like that, `sqlcmd` also finds none of its variables in `$(HOME)`. It would put their values there.
    static func quoted(_ value: String, prefix: String = "") -> String {
        let escaped = Array(value.escaping(["'": "''"]).utf8)
        var written: [UInt8] = []
        written.reserveCapacity(escaped.count + 2)
        for (index, byte) in escaped.enumerated() {
            written.append(byte)
            if byte == 0x5C, index + 1 < escaped.count, [10, 13].contains(escaped[index + 1]) { written += [0x5C, 10] }
            if byte == 0x24, index + 1 < escaped.count, escaped[index + 1] == 0x28 { written += [0x5C, 10] }
        }
        return "\(prefix)'\(String(decoding: written, as: UTF8.self))'"
    }

    public func wholeValue(of column: String, type: String) -> String { column }

    public func savable(_ settings: ConnectionSettings) -> ConnectionSettings {
        var kept = withoutSecrets(settings)
        kept.values["url"] = settings.values["url"].flatMap(Self.withoutPassword)
        return kept
    }

    /// `sqlserver://user:secret@host/db?password=secret` loses both. Nil for one that
    /// is not read as it was meant, where the password could be anywhere: a `#`, `/` or `?` in
    /// it does that, and so do the form JDBC has, `;password=secret`, and a parameter of another client's, `pwd`.
    static func withoutPassword(_ url: String) -> String? {
        guard var parts = URLComponents(string: url.trimmingCharacters(in: .whitespaces)),
            SQLServerDriver().urlSchemes.contains(parts.scheme?.lowercased() ?? "")
        else { return nil }
        guard (parts.queryItems ?? []).allSatisfy({ SQLServerEndpoint.parameters.contains($0.name.lowercased()) }) else { return nil }
        parts.password = nil
        parts.queryItems = parts.queryItems?.filter { $0.name.lowercased() != "password" }
        if parts.queryItems?.isEmpty == true { parts.queryItems = nil }
        guard parts.fragment == nil, let kept = parts.string, !kept.contains(";"),
            !(parts.percentEncodedPath + (parts.percentEncodedQuery ?? "")).contains("@")
        else { return nil }
        return kept
    }

    public func connect(_ settings: ConnectionSettings) async throws -> any DatabaseConnection {
        let endpoint = try SQLServerEndpoint(settings)
        return try await Self.waitingForPaused { try await SQLServerConnection.connect(endpoint) }
    }

    /// The first sign-in to a paused Azure database wakes it, which takes about a minute. Azure holds the sign-in
    /// meanwhile, for longer than the library waits, or refuses it. Either can also mean that it is down.
    static func waitingForPaused<T>(
        patience: Duration = .seconds(90), pause: Duration = .seconds(2), _ connect: () async throws -> T
    ) async throws -> T {
        let start = ContinuousClock.now
        while true {
            do {
                return try await connect()
            } catch var error as DatabaseError where SQLServerEndpoint.mayBeWaking(error) {
                guard ContinuousClock.now - start + pause < patience else {
                    error.wasWaitedFor = true
                    throw error
                }
                try await Task.sleep(for: pause)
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

    enum SignIn: String, Sendable {
        /// A login of the server's own, or a database's user, with a password.
        case login
        /// A Microsoft account, through a token.
        case entra
    }

    var host: String
    var port: UInt16 = 1433
    var signIn: SignIn = .login
    /// Empty with Entra ID: the token says who it is.
    var user = ""
    /// Entra's, for someone with several.
    var tenant: String?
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
        for key in ["host", "port", "database", "user", "password", "encrypt", "auth", "tenant"] {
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
        if let name = values["auth"] {
            guard let signIn = SignIn(rawValue: name.lowercased()) else { throw Self.problem("auth=\(name) is not one of login and entra.") }
            self.signIn = signIn
        }
        // What is left over from the other way to sign in does not count.
        switch signIn {
        case .login:
            guard let user = values["user"] else {
                throw Self.problem("The user is missing. To sign in with Entra ID, choose it as the authentication, or put auth=entra in the URL.")
            }
            self.user = user
            password = values["password"]
        case .entra:
            tenant = values["tenant"]
        }
        database = values["database"]
        if let mode = values["encrypt"] {
            guard let encryption = Encryption(rawValue: mode.lowercased()) else {
                throw Self.problem("encrypt=\(mode) is not one of verify, strict and trust.")
            }
            self.encryption = encryption
        }
        // Whoever has the token is the user, on every server that takes it.
        guard signIn != .entra || encryption != .trust else {
            throw Self.problem("Signing in with Entra ID needs a server whose certificate is verified. Choose another SSL mode than “Do not verify”.")
        }
        // One left over from another mode does not count.
        certificateAuthority = encryption == .trust ? nil : values["ca-file"]
        if let certificateAuthority, !FileManager.default.isReadableFile(atPath: certificateAuthority) {
            throw Self.problem("The CA certificate \(certificateAuthority) cannot be read.")
        }
    }

    private static func problem(_ message: String) -> DatabaseError { DatabaseError(kind: .connection, message: message) }

    /// What a URL can have after its `?`.
    static let parameters: Set = ["database", "encrypt", "ca-file", "password", "auth", "tenant"]

    /// `sqlserver://user:password@host:port/database?encrypt=strict&ca-file=/path`.
    private static func values(fromURL url: String) throws -> [String: String] {
        guard let parts = URLComponents(string: url.trimmingCharacters(in: .whitespaces)),
            SQLServerDriver().urlSchemes.contains(parts.scheme?.lowercased() ?? ""), parts.fragment == nil, !url.contains(";")
        else {
            var error = problem("Not a SQL Server URL. Write it as sqlserver://user@host:port/database.")
            error.hint = "In a password, write # as %23, / as %2F, ? as %3F, @ as %40 and ; as %3B."
            throw error
        }
        var values: [String: String] = [:]
        values["host"] = parts.host.flatMap { $0.isEmpty ? nil : $0 }
        values["port"] = parts.port.map(String.init)
        values["user"] = parts.user
        values["password"] = parts.password
        let path = parts.path.drop { $0 == "/" }
        values["database"] = path.isEmpty ? nil : String(path)
        for item in parts.queryItems ?? [] {
            let name = item.name.lowercased()
            guard parameters.contains(name) else {
                throw problem("\(item.name) in the URL is not known. It can have database, encrypt, ca-file, auth and tenant.")
            }
            guard let value = item.value, !value.isEmpty else { continue }
            if name == "database", let instance = values["database"] {
                // Other clients have the database here, and an instance where ours is.
                throw problem("The URL names a database twice, \(instance) and \(value). A named instance cannot be looked up: give its port.")
            }
            values[name] = value
        }
        return values
    }

    /// FreeTDS's first connections race in what it sets up once, so one is made alone. Until one
    /// has been made, each waits for the one before it.
    private static let first = NSLock()
    nonisolated(unsafe) private static var hasConnected = false

    /// Opens a connection as these settings say, or throws what the server
    /// or the library said. `token` is Entra's, and is not kept.
    func open(token: String?) throws -> OpaquePointer {
        SQLServerConnection.libraryReady
        Self.first.lock()
        if Self.hasConnected {
            Self.first.unlock()
            return try login(token)
        }
        defer { Self.first.unlock() }
        let opened = try login(token)
        Self.hasConnected = true
        return opened
    }

    private func login(_ token: String?) throws -> OpaquePointer {
        guard let login = dblogin() else { throw Self.problem("out of memory") }
        defer { dbloginfree(login) }
        func set(_ value: String, _ which: Int32, _ what: String) throws {
            guard !value.utf8.contains(0), dbsetlname(login, value, which) == SUCCEED else { throw Self.problem("The \(what) is too long.") }
        }
        // Always set: without a version the library tries older ones, which know no encryption.
        dbsetlversion(login, BYTE(DBVERSION_74))
        if let token {
            guard dbsetlaccesstoken(login, token) == SUCCEED else { throw Self.problem("out of memory") }
        } else {
            try set(user, Int32(DBSETUSER), "user")
        }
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

    /// What Azure says of a database that is paused, and wakes it. It can be down for another reason, too.
    private static let notAvailable = 40613
    private static let refusedWhileWaking = "It may be waking up. Try again in a minute."
    private static let heldWhileWaking = "The database may be waking up. Try again in a minute."

    /// Whether `failure` said so of it.
    static func mayBeWaking(_ error: DatabaseError) -> Bool { [refusedWhileWaking, heldWhileWaking].contains(error.hint) }

    /// Why there is no connection.
    func failure(_ said: Said) -> DatabaseError {
        let errors = said.messages.filter { $0.severity > 10 }
        // Cannot open the database. A failed login is reported after it.
        if let refused = errors.first(where: { $0.number == 4060 }) {
            var error = DatabaseError(kind: .connection, message: refused.text, code: "4060")
            error.refusesOnlyDatabase = true
            return error
        }
        if let refused = errors.first {
            var error = DatabaseError(kind: .connection, message: refused.text, code: String(refused.number))
            if refused.number == Self.notAvailable { error.hint = Self.refusedWhileWaking }
            // It calls the user “<token-identified principal>”. Azure says the same of a database that does not exist.
            if refused.number == 18456, signIn == .entra {
                error.hint = "Either the server does not know the account that the az command is signed in as, or \(database ?? "the default database") does not exist or has no user for it."
            }
            return error
        }
        let place = "\(host):\(port)"
        let numbers = Set(said.libraryErrors.map(\.number))
        if numbers.contains(Int32(SYBEUHST)) { return Self.problem("The host \(host) was not found.") }
        if let refused = said.libraryErrors.first(where: { $0.number == Int32(SYBEFCON) }), refused.reason > 0 {
            var error = Self.problem("The server's certificate was not accepted: \(Self.reason(refused.reason, host: host)).")
            error.hint = "Give the certificate of the authority that signed it" + (signIn == .entra ? "." : ", or choose not to verify it.")
            return error
        }
        if let unreachable = said.libraryErrors.first(where: { $0.number == Int32(SYBECONN) }), unreachable.reason > 0 {
            return Self.problem("\(place) could not be reached: \(String(cString: strerror(unreachable.reason))).")
        }
        if numbers.contains(Int32(SYBETIME)) {
            var error = Self.problem("\(place) did not answer in time.")
            // Azure can also hold the sign-in to a paused database until it is awake, which takes longer than we wait.
            if host.lowercased().hasSuffix(".database.windows.net") { error.hint = Self.heldWhileWaking }
            return error
        }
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
    /// T-SQL. The functions are SQL Server 2022's, and at the end of the list those that came with 2025.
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
            """
            after apply catch committed conversation dialog encryption fast_forward following go include instead isolation matched
            maxrecursion next nocount nolock offset only out output partition persisted preceding readonly readpast recompile
            repeatable returns row rowlock rows schemabinding scroll sequence serializable snapshot sparse synonym tablock throw
            ties try unbounded uncommitted updlock using xact_abort
            """.split(whereSeparator: \.isWhitespace).map(String.init)),
        // `regexp_like` since SQL Server 2025.
        reservedWords: Set(
            "regexp_like semantickeyphrasetable semanticsimilaritydetailstable semanticsimilaritytable try_convert"
                .split(separator: " ").map(String.init)),
        typeNames: Set(
            """
            bigint binary bit char date datetime datetime2 datetimeoffset decimal float geography geometry hierarchyid image int json
            money nchar ntext numeric nvarchar real rowversion smalldatetime smallint smallmoney sql_variant sysname text time timestamp tinyint
            uniqueidentifier varbinary varchar vector xml
            """.split(whereSeparator: \.isWhitespace).map(String.init)),
        functions: Set(
            """
            avg checksum_agg count count_big grouping grouping_id max min percentile_cont percentile_disc stdev stdevp string_agg sum
            var varp first_value lag last_value lead ntile ascii char charindex concat concat_ws difference format left len lower
            ltrim nchar patindex quotename replace replicate reverse right rtrim soundex space str string_escape stuff substring
            translate trim unicode upper cast choose coalesce convert greatest iif isnull least nullif parse try_cast try_convert
            try_parse date_bucket dateadd datediff datediff_big datefromparts datename datepart datetime2fromparts
            datetimefromparts datetimeoffsetfromparts datetrunc day eomonth isdate month smalldatetimefromparts switchoffset
            timefromparts todatetimeoffset year abs acos asin atan atn2 bit_count ceiling cos cot degrees exp floor log log10 power
            radians rand round sign sin sqrt square tan isjson json_array json_modify json_object json_path_exists json_query
            json_value binary_checksum checksum compress decompress hashbytes isnumeric col_length col_name columnproperty
            databasepropertyex db_id db_name formatmessage has_perms_by_name ident_current indexproperty object_definition
            object_id object_name object_schema_name objectproperty parsename schema_id schema_name serverproperty session_context
            sql_variant_property suser_id suser_name suser_sname trigger_nestlevel type_id type_name user_id user_name
            json_arrayagg json_objectagg regexp_count regexp_instr regexp_like regexp_replace regexp_substr vector_distance
            """.split(whereSeparator: \.isWhitespace).map(String.init)),
        functionsWithoutArguments: Set(
            """
            app_name cume_dist current_timezone dense_rank error_line error_message error_number error_procedure error_severity
            error_state getdate getutcdate host_name newid newsequentialid original_login percent_rank pi rank row_number
            scope_identity sysdatetime sysdatetimeoffset sysutcdatetime xact_state
            """.split(whereSeparator: \.isWhitespace).map(String.init)),
        tableFunctions: ["generate_series", "openjson", "regexp_matches", "regexp_split_to_table", "string_split"],
        identifierQuotes: [QuotePair("[", "]"), QuotePair("\"", "\"")],
        blockCommentsNest: true, batchSeparator: "go", limitsWithTop: true, callWords: ["exec", "execute"],
        callsHaveParentheses: false, functionsNeedSchema: true, nameMarks: ["@", "#"],
        globalVariables: Set(
            """
            @@connections @@cursor_rows @@datefirst @@dbts @@error @@fetch_status @@identity @@langid @@language @@lock_timeout
            @@max_connections @@max_precision @@nestlevel @@options @@procid @@rowcount @@servername @@servicename @@spid
            @@textsize @@trancount @@version
            """.split(whereSeparator: \.isWhitespace).map(String.init)),
        stringPrefixes: ["N", "n"], bareNamesKeepCase: true, transactionStart: "BEGIN TRANSACTION",
        statementsWithBegin: ["tran", "transaction", "distributed", "dialog", "conversation"])
}
