import DatabaseDriver
import Foundation
import Testing

@testable import MySQLDriver

/// A MySQL server of the tests' own: a new data directory in the temporary
/// folder, reached over TCP on 127.0.0.1 and over a socket there, with a
/// user who has a password, so MySQL's default sign-in
/// (`caching_sha2_password`) is the one tested. Started for the first test
/// that needs it and stopped when the tests exit. Nil where no MySQL is
/// installed; the tests are then skipped. `TTYRANT_TEST_MYSQL_BIN` names the
/// directory holding `mysqld` and `mysql` when it is not one of the usual ones.
private final class TestServer: Sendable {
    static let shared = TestServer()

    let directory: String
    let port = "53307"
    let password = "s3cret pass"
    let database = "ttyrant_test"
    var socket: String { directory + "/sock" }

    var settings: ConnectionSettings {
        ConnectionSettings([
            "host": "127.0.0.1", "port": port, "user": "tester", "password": password, "database": database,
        ])
    }

    private init?() {
        let named = ProcessInfo.processInfo.environment["TTYRANT_TEST_MYSQL_BIN"]
        let usual = ["8.4", "9"].flatMap { ["/opt/homebrew/opt/mysql@\($0)/bin", "/usr/local/opt/mysql@\($0)/bin"] }
        let candidates = [named].compactMap { $0 } + usual + ["/opt/homebrew/opt/mysql/bin", "/usr/local/opt/mysql/bin"]
        guard let bin = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0 + "/mysqld") })
        else { return nil }

        // Short: a socket's path may not be much over a hundred characters.
        directory = NSTemporaryDirectory() + "ttyrant-my-\(getpid())"
        try? FileManager.default.removeItem(atPath: directory)
        guard (try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)) != nil,
            Self.run(
                bin + "/mysqld",
                ["--no-defaults", "--initialize-insecure", "--datadir=\(directory)/data", "--log-error=\(directory)/init.log"])
        else { return nil }

        let server = Process()
        server.executableURL = URL(fileURLWithPath: bin + "/mysqld")
        server.arguments = [
            "--no-defaults", "--datadir=\(directory)/data", "--socket=\(directory)/sock", "--port=\(port)",
            "--bind-address=127.0.0.1", "--mysqlx=OFF", "--log-error=\(directory)/log", "--pid-file=\(directory)/pid",
            "--innodb-flush-log-at-trx-commit=0", "--skip-log-bin",
        ]
        server.standardOutput = FileHandle.nullDevice
        server.standardError = FileHandle.nullDevice
        guard (try? server.run()) != nil else { return nil }
        serverProcess = server
        cleanupDirectory = directory
        atexit {
            serverProcess?.terminate()
            serverProcess?.waitUntilExit()
            if let directory = cleanupDirectory { try? FileManager.default.removeItem(atPath: directory) }
        }

        let setup = """
            CREATE USER 'tester'@'%' IDENTIFIED BY '\(password)';
            GRANT ALL ON *.* TO 'tester'@'%';
            CREATE DATABASE \(database);
            """
        var ready = false
        for _ in 0..<120 where !ready {
            ready = Self.run(bin + "/mysql", ["--no-defaults", "--socket=\(directory)/sock", "-uroot", "-e", setup])
            if !ready { usleep(250_000) }
        }
        guard ready else { return nil }
    }

    @discardableResult
    static func run(_ executable: String, _ arguments: [String]) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }
}

/// For the exit handler, which can hold nothing itself.
nonisolated(unsafe) private var serverProcess: Process?
nonisolated(unsafe) private var cleanupDirectory: String?

/// CI sets `TTYRANT_TEST_MYSQL_REQUIRED`, so a server that fails to start
/// there fails the run instead of quietly skipping every test below.
@Test(.enabled(if: ProcessInfo.processInfo.environment["TTYRANT_TEST_MYSQL_REQUIRED"] != nil))
func aMySQLServerStartsWhereOneIsRequired() {
    #expect(TestServer.shared != nil, "TTYRANT_TEST_MYSQL_REQUIRED is set, but no MySQL server started")
}

@Suite(.enabled(if: TestServer.shared != nil, "needs a MySQL installation to start a server from"))
struct MySQLDriverTests {
    private let driver = MySQLDriver()

    private func connect(_ change: (inout ConnectionSettings) -> Void = { _ in }) async throws -> any DatabaseConnection {
        var settings = try #require(TestServer.shared).settings
        change(&settings)
        return try await driver.connect(settings)
    }

    /// A table of the numbers 1 to 1000, which a cross join of makes as
    /// many rows as wanted, sent as soon as they are made.
    private func numbers(on connection: any DatabaseConnection) async throws {
        _ = try await connection.run(
            """
            create table if not exists numbers (n int primary key);
            insert ignore into numbers
              with recursive s(n) as (select 1 union all select n + 1 from s where n < 1000) select n from s
            """, rowLimit: 1)
    }

    private func value(_ sql: String, on connection: any DatabaseConnection) async throws -> String? {
        try await connection.run(sql, rowLimit: 10).last?.rows.first?.last ?? nil
    }

    @Test func connectsWithAPasswordAndSaysWhereItIs() async throws {
        let connection = try await connect()
        #expect(connection.summary.hasPrefix("tester@127.0.0.1:53307/ttyrant_test, MySQL 8."))
        #expect(connection.database == "ttyrant_test")
        #expect(try await value("select current_user()", on: connection) == "tester@%")
        await connection.close()
    }

    /// TLS whenever the server offers it, its certificate (self-signed, as
    /// every new MySQL server's is) not checked: as psql does.
    @Test func usesTLSByDefault() async throws {
        let connection = try await connect()
        let cipher = try await value("show session status like 'Ssl_cipher'", on: connection)
        #expect(cipher?.isEmpty == false)
        await connection.close()
    }

    @Test func sslModeSaysHowHardToInsistOnTLS() async throws {
        let server = try #require(TestServer.shared)
        let base = "mysql://tester@127.0.0.1:\(server.port)/\(server.database)"
        func cipher(_ mode: String) async throws -> String? {
            var settings = ConnectionSettings(["url": "\(base)?ssl-mode=\(mode)"])
            settings["password"] = server.password
            let connection = try await driver.connect(settings)
            defer { Task { await connection.close() } }
            return try await value("show session status like 'Ssl_cipher'", on: connection)
        }
        #expect(try await cipher("DISABLED") == "")
        #expect(try await cipher("required")?.isEmpty == false)
        // The library checks a local address's certificate only against an
        // authority named with ssl-ca: the server's own passes, another fails.
        let own = server.directory + "/data/ca.pem"
        #expect(try await cipher("VERIFY_CA&ssl-ca=\(own)")?.isEmpty == false)
        let other = server.directory + "/other-ca.pem"
        #expect(
            TestServer.run(
                "/usr/bin/openssl",
                [
                    "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2", "-subj", "/CN=other",
                    "-keyout", server.directory + "/other-ca.key", "-out", other,
                ]))
        let error = await #expect(throws: DatabaseError.self) { try await cipher("VERIFY_CA&ssl-ca=\(other)") }
        #expect(error?.kind == .connection)
        let unknown = await #expect(throws: DatabaseError.self) { try await cipher("sometimes") }
        #expect(unknown?.message.contains("is not one of") == true)
    }

    @Test func aURLAloneIsEnough() async throws {
        let server = try #require(TestServer.shared)
        let password = try #require(server.password.addingPercentEncoding(withAllowedCharacters: .alphanumerics))
        let url = "mysql://tester:\(password)@127.0.0.1:\(server.port)/\(server.database)"
        let connection = try await driver.connect(ConnectionSettings(["url": url]))
        #expect(try await connection.run("select 1", rowLimit: 10).first?.rows == [["1"]])
        await connection.close()
    }

    /// A server that offers no TLS never sees the password itself, and one that
    /// had to have TLS is refused before anyone signs in. Each time an account
    /// of its own: a server that remembers one asks for less.
    @Test(arguments: ["caching_sha2_password", "sha256_password"])
    func aPasswordIsNeverSentInPlainText(plugin: String) async throws {
        let server = try #require(TestServer.shared)
        let serverPort = try #require(UInt16(server.port))
        let password = "correct-horse-battery"
        let admin = try await connect()
        func attempt(_ mode: String?) async throws -> (error: DatabaseError?, user: String, sent: Data) {
            let user = "plain_" + UUID().uuidString.prefix(8).lowercased()
            _ = try await admin.run("CREATE USER '\(user)'@'%' IDENTIFIED WITH \(plugin) BY '\(password)'", rowLimit: 1)
            let proxy = try #require(PlainTextProxy(to: serverPort))
            let query = mode.map { "?ssl-mode=\($0)" } ?? ""
            var failure: DatabaseError?
            do {
                let url = "mysql://\(user):\(password)@127.0.0.1:\(proxy.port)/\(query)"
                await (try driver.connect(ConnectionSettings(["url": url]))).close()
            } catch {
                failure = error as? DatabaseError
            }
            return (failure, user, proxy.sent())
        }
        for mode in [nil, "DISABLED"] {
            let (error, user, sent) = try await attempt(mode)
            #expect(error == nil, "\(mode ?? "default")")
            #expect(sent.range(of: Data(user.utf8)) != nil)
            #expect(sent.range(of: Data(password.utf8)) == nil, "\(mode ?? "default") sent the password")
        }
        for mode in ["REQUIRED", "VERIFY_CA", "VERIFY_IDENTITY"] {
            let (error, user, sent) = try await attempt(mode)
            #expect(error?.kind == .connection, "\(mode)")
            #expect(sent.range(of: Data(user.utf8)) == nil, "\(mode) signed in")
            #expect(sent.range(of: Data(password.utf8)) == nil, "\(mode) sent the password")
        }
        await admin.close()
    }

    @Test func aPathForAHostIsASocket() async throws {
        let server = try #require(TestServer.shared)
        let connection = try await connect { $0["host"] = server.socket; $0["port"] = nil }
        #expect(connection.summary.hasPrefix("tester@local/ttyrant_test, MySQL "))
        #expect(try await value("select 5", on: connection) == "5")
        await connection.close()
    }

    /// The library alone would take the socket and ignore the port.
    @Test func aPortWithNoHostOrLocalhostIsTCP() async throws {
        for host in [nil, "localhost"] {
            let connection = try await connect { $0["host"] = host }
            #expect(connection.summary.hasPrefix("tester@localhost:53307/ttyrant_test, MySQL "))
            #expect(try await value("select 5", on: connection) == "5")
            await connection.close()
        }
    }

    @Test func aServerThatIsNotThereIsAConnectionError() async throws {
        let error = await #expect(throws: DatabaseError.self) { try await connect { $0["port"] = "1" } }
        #expect(error?.kind == .connection)
        #expect(error?.message.isEmpty == false)
    }

    @Test func aWrongPasswordIsAConnectionError() async throws {
        let error = await #expect(throws: DatabaseError.self) { try await connect { $0["password"] = "nope" } }
        #expect(error?.kind == .connection)
        #expect(error?.code == "1045")
    }

    @Test func valuesComeAsTheTextTheMysqlCommandPrintsWithTheirTypeNames() async throws {
        let connection = try await connect()
        let sql = """
            select cast(7 as signed) as n, 'héllo' as t, null as nothing, date '2026-12-19' as d,
                   cast(1.50 as decimal(10,2)) as price, json_object('a', 1) as doc, x'00ff' as raw,
                   cast(5 as unsigned) as u, "double quoted" as dq
            """
        let result = try #require(try await connection.run(sql, rowLimit: 10).first)
        #expect(result.rows == [["7", "héllo", nil, "2026-12-19", "1.50", "{\"a\": 1}", "0x00FF", "5", "double quoted"]])
        #expect(result.columns.map(\.name) == ["n", "t", "nothing", "d", "price", "doc", "raw", "u", "dq"])
        #expect(
            result.columns.map(\.typeName)
                == ["bigint", "varchar", "null", "date", "decimal", "json", "varbinary", "bigint unsigned", "varchar"])
        await connection.close()
    }

    @Test func eachStatementGivesItsOwnResult() async throws {
        let connection = try await connect()
        let results = try await connection.run(
            """
            drop table if exists each_statement;
            create table each_statement (x int);
            insert into each_statement values (1), (2);
            select x from each_statement order by x
            """, rowLimit: 10)
        #expect(results.count == 4)
        #expect(results[1].status == "Query OK, 0 rows affected")
        #expect(results[2].status == "Query OK, 2 rows affected (Records: 2  Duplicates: 0  Warnings: 0)")
        #expect(results[2].rowsAffected == 2)
        #expect(results[2].columns.isEmpty)
        #expect(results[3].rows == [["1"], ["2"]])
        #expect(results[3].status == "2 rows")
        await connection.close()
    }

    @Test func anErrorKeepsWhatRanBeforeAndTheConnectionStillWorks() async throws {
        let connection = try await connect()
        let error = await #expect(throws: DatabaseError.self) {
            try await connection.run("select 1;\nselect * from no_such_table;\nselect 2", rowLimit: 10)
        }
        #expect(error?.kind == .query)
        #expect(error?.code == "1146")
        #expect(error?.message == "Table 'ttyrant_test.no_such_table' doesn't exist")
        #expect(error?.resultsBefore.map(\.rows) == [[["1"]]])
        #expect(try await value("select 3", on: connection) == "3")
        await connection.close()
    }

    /// MySQL quotes the text from the error on; where that is, counted from
    /// 1 in characters of everything that ran.
    @Test func aSyntaxErrorPointsIntoTheWholeText() async throws {
        let connection = try await connect()
        let sql = "select 1;\nselect * frm thing"
        let error = await #expect(throws: DatabaseError.self) { try await connection.run(sql, rowLimit: 10) }
        #expect(error?.code == "1064")
        #expect(error?.position == 20)
        #expect(try await value("select 3", on: connection) == "3")
        await connection.close()
    }

    @Test func aPositionIsGivenOnlyWhereTheQuotedTextIsFoundOnce() {
        let message = "You have an error in your SQL syntax; check the manual ... near 'frm t' at line 1"
        #expect(MySQLConnection.position(of: message, in: "select * frm t") == 10)
        #expect(MySQLConnection.position(of: message, in: "select frm t; select frm t") == nil)
        #expect(MySQLConnection.position(of: "near '' at line 1", in: "select") == nil)
        #expect(MySQLConnection.position(of: "Unknown column 'x'", in: "select x") == nil)
    }

    @Test func aResultPastTheLimitIsCutShortAndTheQueryStopped() async throws {
        let connection = try await connect()
        try await numbers(on: connection)
        let started = ContinuousClock.now
        // Left to finish, this would send a billion rows.
        let results = try await connection.run(
            "select a.n from numbers a, numbers b, numbers c; select 'never'", rowLimit: 1000)
        #expect(ContinuousClock.now - started < .seconds(10))
        #expect(results.count == 1)
        #expect(results[0].rows.count == 1000)
        #expect(results[0].isCutShort)
        #expect(try await value("select 2", on: connection) == "2")
        await connection.close()
    }

    /// One row over: the server may have sent everything before the stop
    /// reaches it. The stop must not land on the next query.
    @Test func aStopAtTheLimitDoesNotReachTheNextQuery() async throws {
        let connection = try await connect()
        try await numbers(on: connection)
        let rows = "select n from numbers union all select 1001"
        for _ in 0..<5 {
            let cut = try await connection.run(rows, rowLimit: 1000)
            #expect(cut.first?.isCutShort == true)
            #expect(try await value("select sleep(0.2), 9", on: connection) == "9")
        }
        let small = try await connection.run("select 1 union all select 2", rowLimit: 1000)
        #expect(small[0].rows.count == 2)
        #expect(!small[0].isCutShort)
        await connection.close()
    }

    @Test func aRunningQueryCanBeStopped() async throws {
        let connection = try await connect()
        let started = ContinuousClock.now
        let running = Task { try await connection.run("select sleep(30)", rowLimit: 10) }
        try await Task.sleep(for: .milliseconds(300))
        connection.cancel()
        let error = await #expect(throws: DatabaseError.self) { try await running.value }
        #expect(error?.kind == .canceled)
        #expect(ContinuousClock.now - started < .seconds(10))
        // Stopping when nothing runs does nothing, and the connection is still good.
        connection.cancel()
        #expect(try await value("select 3", on: connection) == "3")
        await connection.close()
    }

    @Test func aStoppedLongResultIsCanceled() async throws {
        let connection = try await connect()
        let running = Task {
            try await connection.run(
                "select count(*) from information_schema.COLUMNS a, information_schema.COLUMNS b, information_schema.COLUMNS c",
                rowLimit: 10)
        }
        try await Task.sleep(for: .milliseconds(300))
        connection.cancel()
        let error = await #expect(throws: DatabaseError.self) { try await running.value }
        #expect(error?.kind == .canceled)
        #expect(try await value("select 3", on: connection) == "3")
        await connection.close()
    }

    @Test func aClosedConnectionRefusesToRun() async throws {
        let connection = try await connect()
        await connection.close()
        let error = await #expect(throws: DatabaseError.self) { try await connection.run("select 1", rowLimit: 1) }
        #expect(error?.kind == .connection)
    }

    /// No schemas in a MySQL database: its tables and views are the top.
    @Test func theCatalogIsTheDatabasesTablesAndTheirColumns() async throws {
        let server = try #require(TestServer.shared)
        _ = try await connect().run("create database if not exists shop", rowLimit: 1)
        let connection = try await connect { $0["database"] = "shop" }
        _ = try await connection.run(
            """
            create table if not exists orders (id bigint unsigned primary key, placed datetime(6), note varchar(40));
            create or replace view recent as select id from orders
            """, rowLimit: 1)
        let catalog = try await connection.catalog()
        #expect(catalog.map(\.name) == ["orders", "recent"])
        #expect(catalog.map(\.kind) == ["table", "view"])
        #expect(
            catalog[0].children == [
                CatalogNode(name: "id", kind: "column", detail: "bigint unsigned"),
                CatalogNode(name: "placed", kind: "column", detail: "datetime(6)"),
                CatalogNode(name: "note", kind: "column", detail: "varchar(40)"),
            ])
        await connection.close()
        _ = server
    }

    @Test func itListsTheServersDatabases() async throws {
        let connection = try await connect()
        let databases = try await connection.databases()
        #expect(databases.contains("ttyrant_test"))
        #expect(databases.contains("mysql"))
        await connection.close()
    }

    /// What a new connection would not have: an open transaction, or what
    /// the server says a statement left in the session.
    @Test func itSaysWhatClosingWouldLose() async throws {
        let connection = try await connect()
        #expect(await connection.reasonToStayOpen() == nil)
        _ = try await connection.run("begin", rowLimit: 1)
        #expect(await connection.reasonToStayOpen() == "in a transaction")
        _ = try await connection.run("rollback", rowLimit: 1)
        #expect(await connection.reasonToStayOpen() == nil)
        _ = try await connection.run("select 1; select now()", rowLimit: 1)
        #expect(await connection.reasonToStayOpen() == nil)
        _ = try await connection.run("set @kept = 1", rowLimit: 1)
        #expect(await connection.reasonToStayOpen() == "holds session state (SET, variables or temporary tables)")
        await connection.close()
        #expect(await connection.reasonToStayOpen() == nil)

        let temporary = try await connect()
        _ = try await temporary.run("create temporary table scratch (x int)", rowLimit: 1)
        #expect(await temporary.reasonToStayOpen() == "holds session state (SET, variables or temporary tables)")
        await temporary.close()

        let moved = try await connect()
        _ = try await moved.run("use mysql", rowLimit: 1)
        #expect(await moved.reasonToStayOpen() == "switched database with USE")
        await moved.close()
    }

    @Test func fetchesInBatchesAndStopsAtTheLimit() async throws {
        let connection = try await connect()
        let rows = "with recursive s(n) as (select 1 union all select n + 1 from s where n < 999) select n from s"
        let batches = Batches()
        try await connection.fetch(rows, batchSize: 400, limit: nil) { columns, rows in
            await batches.add(columns.map(\.name), rows)
            return true
        }
        #expect(await batches.sizes == [400, 400, 199])
        #expect(await batches.names == ["n"])
        #expect(await batches.rows.last == ["999"])

        let limited = Batches()
        try await numbers(on: connection)
        let huge = "select 1 as one from numbers a, numbers b"
        try await connection.fetch(huge, batchSize: 500, limit: 700) { columns, rows in
            await limited.add(columns.map(\.name), rows)
            return true
        }
        #expect(await limited.sizes == [500, 200])
        // The transaction is over, and the connection still works.
        #expect(await connection.reasonToStayOpen() == nil)
        #expect(try await value("select 2", on: connection) == "2")
        await connection.close()
    }

    @Test func fetchingWritesNothing() async throws {
        let connection = try await connect()
        _ = try await connection.run(
            "create table if not exists kept (x int); delete from kept; insert into kept values (1)", rowLimit: 1)
        await #expect(throws: DatabaseError.self) {
            try await connection.fetch("insert into kept values (2)", batchSize: 10, limit: nil) { _, _ in true }
        }
        // A second statement is not run at all, so one that would end the
        // read-only transaction cannot slip through.
        await #expect(throws: DatabaseError.self) {
            try await connection.fetch("select 1; drop table kept", batchSize: 10, limit: nil) { _, _ in true }
        }
        #expect(try await value("select count(*) from kept", on: connection) == "1")
        // Several statements run again outside an export.
        #expect(try await connection.run("select 1; select 2", rowLimit: 1).count == 2)
        await connection.close()
    }

    @Test func theDialectSaysWhatIsParticularToMySQL() {
        let dialect = driver.dialect
        #expect(dialect.identifierQuotes == [SQLDialect.QuotePair("`", "`")])
        #expect(dialect.stringQuotes == ["'", "\""])
        #expect(dialect.stringsUseBackslashEscapes)
        #expect(!dialect.hasDollarQuotedStrings)
        #expect(dialect.lineCommentStarts.contains("#"))
        #expect(dialect.keywords.isSuperset(of: ["select", "straight_join", "rlike"]))
        #expect(dialect.keywords.allSatisfy { $0 == $0.lowercased() && !$0.isEmpty })
    }
}

/// Needs no server.
struct MySQLSettingsTests {
    @Test func dropsThePasswordField() {
        let kept = MySQLDriver().savable(ConnectionSettings(["host": "db", "password": "secret"]))
        #expect(kept == ConnectionSettings(["host": "db"]))
    }

    @Test func takesThePasswordOutOfAURL() {
        #expect(
            MySQLDriver.withoutPassword("mysql://me:secret@db:3306/shop?ssl-mode=required&password=secret")
                == "mysql://me@db:3306/shop?ssl-mode=required")
        #expect(MySQLDriver.withoutPassword("mysql://me@db/shop") == "mysql://me@db/shop")
    }

    @Test func aURLGivesWhatTheFieldsLeaveOut() throws {
        let endpoint = try Endpoint(
            ConnectionSettings(["url": "mysql://me:pw@db.example:3307/shop?ssl-mode=VERIFY_IDENTITY", "user": "you"]))
        #expect(endpoint.host == "db.example")
        #expect(endpoint.port == 3307)
        #expect(endpoint.user == "you")
        #expect(endpoint.password == "pw")
        #expect(endpoint.database == "shop")
        #expect(endpoint.tls == .verifyIdentity)
        #expect(try Endpoint(ConnectionSettings()).tls == .preferred)
        #expect(throws: DatabaseError.self) { try Endpoint(ConnectionSettings(["url": "postgres://db"])) }
        #expect(throws: DatabaseError.self) { try Endpoint(ConnectionSettings(["port": "99999"])) }
    }
}

private actor Batches {
    var sizes: [Int] = []
    var names: [String] = []
    var rows: [[String?]] = []

    func add(_ names: [String], _ rows: [[String?]]) {
        sizes.append(rows.count)
        self.names = names
        self.rows += rows
    }
}
