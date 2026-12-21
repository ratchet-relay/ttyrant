import DatabaseDriver
import Foundation
import PostgresDriver
import Testing

/// A PostgreSQL server of the tests' own: a new data directory in the
/// temporary folder, reached over a socket there, and over TLS on
/// 127.0.0.1 with a certificate made for the run. Started for the first test that needs it and stopped when
/// the tests exit. Nil where no PostgreSQL is installed; the tests are then
/// skipped. `TTYRANT_TEST_POSTGRES_BIN` names the directory holding
/// `initdb` and `pg_ctl` when it is not one of the usual ones.
private final class TestServer: Sendable {
    static let shared = TestServer()

    let directory: String
    let port = "54329"

    var settings: ConnectionSettings {
        ConnectionSettings(["host": directory, "port": port, "user": "tester", "dbname": "postgres"])
    }

    private init?() {
        let named = ProcessInfo.processInfo.environment["TTYRANT_TEST_POSTGRES_BIN"]
        let usual = ["18", "17", "16"].flatMap {
            ["/opt/homebrew/opt/postgresql@\($0)/bin", "/usr/local/opt/postgresql@\($0)/bin"]
        }
        let candidates = [named].compactMap { $0 } + usual + ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"]
        guard let bin = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0 + "/initdb") })
        else { return nil }

        // Short: a socket's path may not be much over a hundred characters.
        directory = NSTemporaryDirectory() + "ttyrant-pg-\(getpid())"
        try? FileManager.default.removeItem(atPath: directory)
        guard (try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)) != nil,
            Self.run(bin + "/initdb", ["-D", directory + "/data", "-U", "tester", "--auth=trust", "-E", "UTF8", "--no-sync"]),
            // macOS's own openssl, so the certificate owes nothing to the libpq under test.
            Self.run(
                "/usr/bin/openssl",
                [
                    "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2", "-subj", "/CN=localhost",
                    "-keyout", directory + "/data/server.key", "-out", directory + "/data/server.crt",
                ]),
            (try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: directory + "/data/server.key")) != nil,
            Self.run(
                bin + "/pg_ctl",
                [
                    "-D", directory + "/data", "-l", directory + "/log", "-w",
                    "-o", "-c listen_addresses=127.0.0.1 -c ssl=on -c fsync=off -k \(directory) -p \(port)", "start",
                ])
        else { return nil }

        stopCommand = [bin + "/pg_ctl", "-D", directory + "/data", "-m", "immediate", "stop"]
        cleanupDirectory = directory
        atexit {
            if let command = stopCommand { _ = TestServer.run(command[0], Array(command.dropFirst())) }
            if let directory = cleanupDirectory { try? FileManager.default.removeItem(atPath: directory) }
        }
    }

    @discardableResult
    fileprivate static func run(_ executable: String, _ arguments: [String]) -> Bool {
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
nonisolated(unsafe) private var stopCommand: [String]?
nonisolated(unsafe) private var cleanupDirectory: String?

/// CI sets `TTYRANT_TEST_POSTGRES_REQUIRED`, so a server that fails to start
/// there fails the run instead of quietly skipping every test below.
@Test(.enabled(if: ProcessInfo.processInfo.environment["TTYRANT_TEST_POSTGRES_REQUIRED"] != nil))
func aServerStartsWhereOneIsRequired() {
    #expect(TestServer.shared != nil, "TTYRANT_TEST_POSTGRES_REQUIRED is set, but no PostgreSQL server started")
}

@Suite(.enabled(if: TestServer.shared != nil, "needs a PostgreSQL installation to start a server from"))
struct PostgresDriverTests {
    private let driver = PostgresDriver()

    private func connect() async throws -> any DatabaseConnection {
        try await driver.connect(try #require(TestServer.shared).settings)
    }

    @Test func connectsAndSaysWhereItIs() async throws {
        let connection = try await connect()
        #expect(connection.summary.hasPrefix("tester@local:54329/postgres, PostgreSQL "))
        await connection.close()
    }

    @Test func aURLAloneIsEnough() async throws {
        let server = try #require(TestServer.shared)
        let host = try #require(server.directory.addingPercentEncoding(withAllowedCharacters: .alphanumerics))
        let url = "postgresql://tester@\(host):\(server.port)/postgres"
        let connection = try await driver.connect(ConnectionSettings(["url": url]))
        #expect(try await connection.run("select 1", rowLimit: 10).first?.rows == [["1"]])
        await connection.close()
    }

    /// libpq links the OpenSSL in Vendor/openssl, not a copy of its own:
    /// this is the test that its TLS still works.
    @Test func connectsOverTLS() async throws {
        let server = try #require(TestServer.shared)
        let url = "postgresql://tester@127.0.0.1:\(server.port)/postgres?sslmode=require"
        let connection = try await driver.connect(ConnectionSettings(["url": url]))
        let row = try await connection.run(
            "select ssl, version from pg_catalog.pg_stat_ssl where pid = pg_catalog.pg_backend_pid()", rowLimit: 1
        ).first?.rows.first
        #expect(row?.first == "t")
        #expect(row?.last??.hasPrefix("TLSv1.") == true)
        await connection.close()
    }

    @Test func aServerThatIsNotThereIsAConnectionError() async throws {
        let server = try #require(TestServer.shared)
        var settings = server.settings
        settings["port"] = "1"
        let error = await #expect(throws: DatabaseError.self) { try await driver.connect(settings) }
        #expect(error?.kind == .connection)
        #expect(error?.message.isEmpty == false)
    }

    @Test func valuesComeAsTheTextPsqlPrintsWithTheirTypeNames() async throws {
        let connection = try await connect()
        let sql = """
            select 7 as n, 'héllo'::text as t, null::text as nothing, date '2026-12-19' as d,
                   1.50::numeric(10,2) as price, '{1,2}'::int[] as list, '{"a": 1}'::jsonb as doc, true as yes
            """
        let result = try #require(try await connection.run(sql, rowLimit: 10).first)
        #expect(result.rows == [["7", "héllo", nil, "2026-12-19", "1.50", "{1,2}", "{\"a\": 1}", "t"]])
        #expect(result.columns.map(\.name) == ["n", "t", "nothing", "d", "price", "list", "doc", "yes"])
        // The array's type is not one of the common ones: the server was asked for its name.
        #expect(
            result.columns.map(\.typeName)
                == ["integer", "text", "text", "date", "numeric", "integer[]", "jsonb", "boolean"])
        #expect(result.status == "SELECT 1")
        await connection.close()
    }

    @Test func eachStatementGivesItsOwnResult() async throws {
        let connection = try await connect()
        let results = try await connection.run(
            "create temp table t (x int); insert into t values (1), (2); select x from t order by x", rowLimit: 10)
        #expect(results.map(\.status) == ["CREATE TABLE", "INSERT 0 2", "SELECT 2"])
        #expect(results[1].rowsAffected == 2)
        #expect(results[1].columns.isEmpty)
        #expect(results[2].rows == [["1"], ["2"]])
        await connection.close()
    }

    @Test func anErrorPointsIntoTheWholeTextAndKeepsWhatRanBefore() async throws {
        let connection = try await connect()
        let sql = "select 1;\nselect * from no_such_table"
        let error = await #expect(throws: DatabaseError.self) { try await connection.run(sql, rowLimit: 10) }
        #expect(error?.kind == .query)
        #expect(error?.code == "42P01")
        #expect(error?.message == "relation \"no_such_table\" does not exist")
        // Counted from 1, in characters of everything that was sent.
        #expect(error?.position == 25)
        #expect(error?.resultsBefore.map(\.rows) == [[["1"]]])
        // The connection is still good.
        #expect(try await connection.run("select 2", rowLimit: 10).first?.rows == [["2"]])
        await connection.close()
    }

    @Test func aResultPastTheLimitIsCutShortAndTheQueryStopped() async throws {
        let connection = try await connect()
        let started = ContinuousClock.now
        // Left to finish, this would send a hundred million rows.
        let results = try await connection.run("select generate_series(1, 100000000)", rowLimit: 1000)
        #expect(ContinuousClock.now - started < .seconds(10))
        #expect(results.count == 1)
        #expect(results[0].rows.count == 1000)
        #expect(results[0].rows.last == ["1000"])
        #expect(results[0].isCutShort)

        let small = try await connection.run("select generate_series(1, 3)", rowLimit: 1000)
        #expect(small[0].rows.count == 3)
        #expect(!small[0].isCutShort)
        await connection.close()
    }

    @Test func aRunningQueryCanBeStopped() async throws {
        let connection = try await connect()
        let started = ContinuousClock.now
        let running = Task { try await connection.run("select pg_sleep(30)", rowLimit: 10) }
        try await Task.sleep(for: .milliseconds(300))
        connection.cancel()
        let error = await #expect(throws: DatabaseError.self) { try await running.value }
        #expect(error?.kind == .canceled)
        #expect(ContinuousClock.now - started < .seconds(10))
        // Stopping when nothing runs does nothing, and the connection is still good.
        connection.cancel()
        #expect(try await connection.run("select 3", rowLimit: 10).first?.rows == [["3"]])
        await connection.close()
    }

    @Test func aClosedConnectionRefusesToRun() async throws {
        let connection = try await connect()
        await connection.close()
        let error = await #expect(throws: DatabaseError.self) { try await connection.run("select 1", rowLimit: 1) }
        #expect(error?.kind == .connection)
    }

    @Test func theCatalogIsATreeOfSchemasTablesAndColumns() async throws {
        let connection = try await connect()
        _ = try await connection.run(
            """
            create schema if not exists shop;
            create table if not exists shop.orders (id bigint primary key, placed timestamptz, note varchar(40));
            create or replace view shop.recent as select id from shop.orders
            """, rowLimit: 1)
        let catalog = try await connection.catalog()
        let shop = try #require(catalog.first { $0.name == "shop" })
        #expect(shop.kind == "schema")
        #expect(shop.children.map(\.name) == ["orders", "recent"])
        #expect(shop.children.map(\.kind) == ["table", "view"])
        #expect(
            shop.children[0].children == [
                CatalogNode(name: "id", kind: "column", detail: "bigint"),
                CatalogNode(name: "placed", kind: "column", detail: "timestamp with time zone"),
                CatalogNode(name: "note", kind: "column", detail: "character varying(40)"),
            ])
        // The server's own schemas are read too, and known for what they are.
        #expect(catalog.contains { $0.name == "pg_catalog" })
        #expect(PostgresDriver().isSystemSchema("pg_catalog"))
        #expect(PostgresDriver().isSystemSchema("information_schema"))
        #expect(!PostgresDriver().isSystemSchema("shop"))
        await connection.close()
    }

    /// The schema names land in follows the search path, and is not asked
    /// in a failed transaction.
    @Test func itSaysWhichSchemaItIsIn() async throws {
        let connection = try await connect()
        #expect(await connection.currentSchema() == "public")
        _ = try await connection.run("create schema if not exists sales; set search_path = sales, public", rowLimit: 1)
        #expect(await connection.currentSchema() == "sales")
        _ = try await connection.run("begin", rowLimit: 1)
        _ = try? await connection.run("select nope", rowLimit: 1)
        #expect(await connection.currentSchema() == nil)
        _ = try await connection.run("rollback; drop schema sales", rowLimit: 1)
        await connection.close()
    }

    /// What a new connection would not have: an open transaction, `SET`
    /// values, temporary tables. What the connection itself set does not count.
    @Test func itSaysWhatClosingWouldLose() async throws {
        let connection = try await connect()
        #expect(await connection.reasonToStayOpen() == nil)
        _ = try await connection.run("begin", rowLimit: 1)
        #expect(await connection.reasonToStayOpen() == "in a transaction")
        _ = try? await connection.run("select nope", rowLimit: 1)
        #expect(await connection.reasonToStayOpen() == "in a transaction")
        _ = try await connection.run("rollback", rowLimit: 1)
        #expect(await connection.reasonToStayOpen() == nil)
        _ = try await connection.run("set search_path = public", rowLimit: 1)
        #expect(await connection.reasonToStayOpen() == "has settings made with SET")
        _ = try await connection.run("create temp table scratch (x int)", rowLimit: 1)
        #expect(await connection.reasonToStayOpen() == "holds temporary tables")
        await connection.close()
        #expect(await connection.reasonToStayOpen() == nil)
    }

    @Test func anEmptySchemaStillShows() async throws {
        let connection = try await connect()
        _ = try await connection.run("create schema if not exists bare", rowLimit: 1)
        let catalog = try await connection.catalog()
        #expect(catalog.first { $0.name == "bare" } == CatalogNode(name: "bare", kind: "schema"))
        await connection.close()
    }

    @Test func itListsTheServersDatabasesAndSaysWhichItIsOn() async throws {
        let connection = try await connect()
        let current = try #require(connection.database)
        let databases = try await connection.databases()
        #expect(databases.contains(current))
        #expect(databases.contains("postgres"))
        // Templates cannot be browsed into.
        #expect(!databases.contains("template0") && !databases.contains("template1"))
        #expect(databases == databases.sorted())
        await connection.close()
    }

    @Test func theDialectSaysWhatIsParticularToPostgres() {
        let dialect = driver.dialect
        #expect(dialect.hasDollarQuotedStrings)
        #expect(dialect.blockCommentsNest)
        #expect(dialect.keywords.isSuperset(of: ["select", "returning", "ilike"]))
        #expect(dialect.keywords.allSatisfy { $0 == $0.lowercased() && !$0.isEmpty })
    }

    @Test func fetchesInBatchesThroughACursorAndStopsAtTheLimit() async throws {
        let connection = try await connect()
        let batches = Batches()
        try await connection.fetch("select g as n from generate_series(1, 1203) g", batchSize: 500, limit: nil) { columns, rows in
            await batches.add(columns.map(\.name), rows)
            return true
        }
        #expect(await batches.sizes == [500, 500, 203])
        #expect(await batches.names == ["n"])
        #expect(await batches.rows.last == ["1203"])

        let limited = Batches()
        try await connection.fetch("select g from generate_series(1, 1203) g", batchSize: 500, limit: 700) { columns, rows in
            await limited.add(columns.map(\.name), rows)
            return true
        }
        #expect(await limited.sizes == [500, 200])
        // The transaction is over, and the connection still works.
        #expect(await connection.reasonToStayOpen() == nil)
        #expect(try await connection.run("select 2", rowLimit: 10).first?.rows == [["2"]])
        await connection.close()
    }

    @Test func fetchingWritesNothing() async throws {
        let connection = try await connect()
        _ = try await connection.run("create temporary table kept (n int)", rowLimit: 0)
        let error = await #expect(throws: DatabaseError.self) {
            try await connection.fetch("insert into kept values (1) returning n", batchSize: 500, limit: nil) { _, _ in true }
        }
        #expect(error?.kind == .query)
        #expect(try await connection.run("select count(*) from kept", rowLimit: 10).first?.rows == [["0"]])
        await connection.close()
    }

}

/// What a query tab may write to disk. Needs no server.
struct PostgresSavableSettingsTests {
    private func saved(_ values: [String: String]) -> [String: String] {
        PostgresDriver().savable(ConnectionSettings(values)).values
    }

    @Test func dropsThePasswordField() {
        #expect(saved(["host": "db", "password": "secret"]) == ["host": "db"])
    }

    @Test func takesThePasswordOutOfAURL() {
        #expect(saved(["url": "postgresql://me:secret@db:5432/app"]) == ["url": "postgresql://me@db:5432/app"])
        #expect(saved(["url": "postgres://me:p%40ss@db/app?sslmode=require&password=secret"])
            == ["url": "postgres://me@db/app?sslmode=require"])
        #expect(saved(["url": "postgresql://db/app?password=secret"]) == ["url": "postgresql://db/app"])
        #expect(saved(["url": "postgresql://me@db/app"]) == ["url": "postgresql://me@db/app"])
    }

    @Test func takesThePasswordOutOfAConnectionString() {
        #expect(saved(["url": #"host=db password='it\'s a secret' user=me"#]) == ["url": "host=db user=me"])
        #expect(saved(["url": "host=db password = secret"]) == ["url": "host=db"])
        #expect(saved(["url": "app"]) == ["url": "app"])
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