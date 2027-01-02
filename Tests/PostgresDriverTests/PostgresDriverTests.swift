@testable import DatabaseDriver
import AppKit
import Foundation
@testable import PostgresDriver
import os
import Testing
import TTYrantKit
@testable import TTYrantUI

/// A PostgreSQL server of the tests' own: a new data directory in the
/// temporary folder, reached over a socket there, and over TLS on
/// 127.0.0.1 with a certificate made for the run. Started for the first test that needs it and stopped when
/// the tests exit. Nil where no PostgreSQL is installed; the tests are then
/// skipped. One that is installed and does not start fails the run (see
/// `aPostgresServerStarts`). `TTYRANT_TEST_POSTGRES_BIN` names the directory holding
/// `initdb` and `pg_ctl` when it is not one of the usual ones.
/// `TTYRANT_TEST_POSTGRES_LOG` names a file for the server's log, which else
/// goes with the server; it then has every connection too.
private final class TestServer: Sendable {
    /// The directory its programs are in; nil where it is not installed.
    static let bin: String? = {
        let named = ProcessInfo.processInfo.environment["TTYRANT_TEST_POSTGRES_BIN"]
        let usual = ["18", "17", "16"].flatMap {
            ["/opt/homebrew/opt/postgresql@\($0)/bin", "/usr/local/opt/postgresql@\($0)/bin"]
        }
        let candidates = [named].compactMap { $0 } + usual + ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0 + "/initdb") }
    }()
    static let started = Result { try bin.map(TestServer.init) }
    static var shared: TestServer? { (try? started.get()) ?? nil }

    /// Why a server that is installed did not start.
    struct StartFailure: Error, CustomStringConvertible {
        var description: String

        /// With the end of a log, where there is one.
        init(_ what: String, log: String? = nil) {
            let lines = log.flatMap { try? String(contentsOfFile: $0, encoding: .utf8) }?.split(separator: "\n").suffix(6) ?? []
            description = ([what] + lines.map(String.init)).joined(separator: "\n")
        }
    }

    let directory: String
    let port: String

    var settings: ConnectionSettings {
        ConnectionSettings(["host": directory, "port": port, "user": "tester", "dbname": "postgres"])
    }

    private init(bin: String) throws {
        // Short: a socket's path may not be much over a hundred characters.
        let directory = NSTemporaryDirectory() + "ttyrant-pg-\(getpid())"
        self.directory = directory
        var isStarted = false
        defer { if !isStarted { try? FileManager.default.removeItem(atPath: directory) } }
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
                [.posixPermissions: 0o600], ofItemAtPath: directory + "/data/server.key")) != nil
        else { throw StartFailure("Its data directory could not be made with \(bin)/initdb.") }

        let keptLog = ProcessInfo.processInfo.environment["TTYRANT_TEST_POSTGRES_LOG"]
        let log = keptLog ?? directory + "/log"
        let logOptions = keptLog == nil ? "" : " -c log_connections=on -c log_disconnections=on"

        // Each connection's process keeps up to max_files_per_process files open, 1000 unless
        // told otherwise. With all the tests connected at once that is more than a CI machine
        // has for the whole system, and connections drop. 64 is the least the server takes.
        // The tests have about 100 connections open at once, which is all it takes unless told otherwise.
        let options = "-c listen_addresses=127.0.0.1 -c ssl=on -c ssl_ca_file=server.crt -c fsync=off -c max_files_per_process=64 -c max_connections=300"

        // Another process can take the port before the server does.
        var port = ""
        for _ in 0..<3 where !isStarted {
            port = String(try SSHTunnel.freePort())
            isStarted = Self.run(
                bin + "/pg_ctl",
                [
                    "-D", directory + "/data", "-l", log, "-w",
                    "-o", "\(options) -k \(directory) -p \(port)\(logOptions)", "start",
                ])
        }
        self.port = port
        guard isStarted else { throw StartFailure("\(bin)/pg_ctl did not start it.", log: log) }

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

/// Takes the export wizard through its steps to the end; returns the file's text.
@MainActor
private func exported(
    _ export: TableExport, _ object: CatalogObject, format: ResultExport = .sql, rowsPerStatement: Int = 2,
    driver: any DatabaseDriver, connect: @escaping () async throws -> any DatabaseConnection
) async throws -> String {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let model = export.wizard(object, database: "db", connection: "Test", driver: driver, connect: connect)
    model.folder = folder
    model.format = format
    model.rowsPerStatementText = String(rowsPerStatement)
    while model.step != .progress {
        try #require(model.canGoNext)
        model.next()
    }
    while model.isRunning { try await Task.sleep(for: .milliseconds(5)) }
    guard case .finished(let url) = model.outcome else {
        throw DatabaseError(kind: .query, message: "The export did not finish: \(String(describing: model.outcome))")
    }
    return String(decoding: try Data(contentsOf: url), as: UTF8.self)
}

/// A server that is installed and does not start fails the run, instead of
/// quietly skipping every test below. CI sets `TTYRANT_TEST_POSTGRES_REQUIRED`,
/// so there one that is not installed does too.
@Test(.enabled(
    if: TestServer.bin != nil || ProcessInfo.processInfo.environment["TTYRANT_TEST_POSTGRES_REQUIRED"] != nil,
    "needs a PostgreSQL installation"))
func aPostgresServerStarts() throws {
    #expect(try TestServer.started.get() != nil, "TTYRANT_TEST_POSTGRES_REQUIRED is set, but PostgreSQL is not installed")
}

/// Starts `body` and returns once the server says that its statement on `connection` sleeps or waits for a lock. A
/// stop sent earlier can find nothing to stop, and is lost.
private func waiting<T: Sendable>(
    on connection: any DatabaseConnection, _ body: @escaping @Sendable () async throws -> T
) async throws -> Task<T, any Error> {
    let id = try #require(try await connection.run("select pg_backend_pid()", rowLimit: 1).first?.rows.first?.first ?? nil)
    let looker = try await PostgresDriver().connect(try #require(TestServer.shared).settings)
    let task = Task { try await body() }
    let sql = "select count(*) from pg_stat_activity where pid = \(id) and state = 'active' and wait_event_type in ('Lock', 'Timeout')"
    let start = ContinuousClock.now
    var isWaiting = false
    while !isWaiting, ContinuousClock.now - start < .seconds(30) {
        isWaiting = try await looker.run(sql, rowLimit: 1).first?.rows == [["1"]]
        if !isWaiting { try await Task.sleep(for: .milliseconds(10)) }
    }
    await looker.close()
    try #require(isWaiting, "The statement never waited.")
    return task
}

@Suite(.enabled(if: TestServer.shared != nil, "no PostgreSQL server: it is not installed, or aPostgresServerStarts says why"))
struct PostgresDriverTests {
    private let driver = PostgresDriver()

    private func connect() async throws -> any DatabaseConnection {
        try await driver.connect(try #require(TestServer.shared).settings)
    }

    @Test func connectsAndSaysWhereItIs() async throws {
        let port = try #require(TestServer.shared).port
        let connection = try await connect()
        #expect(connection.summary.hasPrefix("tester@local:\(port)/postgres, PostgreSQL "))
        #expect(connection.place?.login == "tester@local:\(port)")
        #expect(connection.place?.product.wholeMatch(of: /PostgreSQL [0-9a-z.]+/) != nil)
        await connection.close()
    }

    /// It goes to the tunnel's end on this Mac, and still checks the
    /// certificate for the name of the server beyond it.
    @Test func connectsThroughATunnelAndChecksTheServersOwnName() async throws {
        let server = try #require(TestServer.shared)
        var settings = server.settings
        settings["host"] = "localhost"
        settings["port"] = "6000"
        settings["sslmode"] = "verify-full"
        settings["sslrootcert"] = server.directory + "/data/server.crt"
        settings.setOn(.ssh, true)
        settings["ssh-host"] = "jump"
        // Never straight there when a tunnel was asked for.
        let error = await #expect(throws: DatabaseError.self) { try await driver.connect(settings) }
        #expect(error?.message == "The SSH tunnel is not open.")

        settings.tunnel = SSHTunnelLease(
            port: try #require(UInt16(server.port)), output: SSHOutput(),
            plan: try SSHTunnelPlan(settings, defaultPort: driver.defaultPort)) {}
        let connection = try await driver.connect(settings)
        #expect(connection.summary.hasPrefix("tester@localhost:6000/postgres, PostgreSQL "))
        await connection.close()

        settings["host"] = "db.invalid"
        let wrongName = await #expect(throws: DatabaseError.self) { try await driver.connect(settings) }
        #expect(wrongName?.message.contains("does not match host name \"db.invalid\"") == true)
        settings["sslmode"] = "require"
        settings["sslrootcert"] = nil
        await (try driver.connect(settings)).close()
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

    /// The SSL page's fields. The server's certificate, self-signed, is its
    /// own authority, and stands in for a client's too.
    @Test func theSSLFieldsCountOnlyWithAModeThatUsesSSL() async throws {
        let server = try #require(TestServer.shared)
        let certificate = server.directory + "/data/server.crt"
        func session(_ ssl: [String: String], host: String = "localhost") async throws -> [String?] {
            var settings = server.settings
            settings["host"] = host
            settings.values.merge(ssl) { $1 }
            let connection = try await driver.connect(settings)
            let row = try await connection.run(
                "select ssl, client_dn from pg_catalog.pg_stat_ssl where pid = pg_catalog.pg_backend_pid()", rowLimit: 1
            ).first?.rows.first
            await connection.close()
            return try #require(row)
        }
        let full = ["sslmode": "verify-full", "sslrootcert": certificate]
        #expect(try await session(full).first == "t")
        // The certificate is for localhost, and says nothing of this address.
        await #expect(throws: DatabaseError.self) { try await session(full, host: "127.0.0.1") }
        #expect(try await session(full.merging(["sslmode": "verify-ca"]) { $1 }, host: "127.0.0.1").first == "t")

        let missing = ["sslrootcert": "/nonexistent/ca.crt"]
        await #expect(throws: DatabaseError.self) { try await session(missing.merging(["sslmode": "verify-full"]) { $1 }) }
        #expect(try await session(missing).first == "t")
        #expect(try await session(missing.merging(["sslmode": "disable"]) { $1 }).first == "f")

        let client = ["sslmode": "require", "sslcert": certificate, "sslkey": server.directory + "/data/server.key"]
        #expect(try await session(client) == ["t", "/CN=localhost"])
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

    private static let big = "select generate_series(1, 100000000)"

    private func count(_ table: String, on connection: any DatabaseConnection) async throws -> String? {
        try await connection.run("select count(*) from \(table)", rowLimit: 1).first?.rows.first?.first ?? nil
    }

    @Test func aScriptKeepsItsWritesAndGoesOnPastTheLimit() async throws {
        let connection = try await connect()
        _ = try await connection.run("create table limit_script (x int)", rowLimit: 1)
        let started = ContinuousClock.now
        let results = try await connection.run(
            "insert into limit_script values (1); \(Self.big); insert into limit_script values (2); select 'last' -- done",
            rowLimit: 1000)
        #expect(ContinuousClock.now - started < .seconds(10))
        #expect(results.map(\.isCutShort) == [false, true, false, false])
        #expect(results[1].rows.count == 1000)
        #expect(results[3].rows == [["last"]])
        #expect(await connection.isInTransaction() == false)
        // Committed: another connection sees both.
        let other = try await connect()
        #expect(try await count("limit_script", on: other) == "2")
        await other.close()
        _ = try await connection.run("drop table limit_script", rowLimit: 1)
        await connection.close()
    }

    @Test func anOpenTransactionOutlivesAQueryPastTheLimit() async throws {
        let connection = try await connect()
        _ = try await connection.run("create table limit_open (x int)", rowLimit: 1)
        _ = try await connection.run("begin", rowLimit: 1000)
        _ = try await connection.run("insert into limit_open values (1)", rowLimit: 1000)
        #expect(try await connection.run(Self.big, rowLimit: 1000).first?.isCutShort == true)
        // One row over: the stop can come after the server is done.
        for _ in 0..<5 {
            #expect(try await connection.run("select generate_series(1, 1001)", rowLimit: 1000).first?.isCutShort == true)
        }
        #expect(await connection.isInTransaction())
        #expect(try await count("limit_open", on: connection) == "1")
        _ = try await connection.run("rollback", rowLimit: 1)
        #expect(try await count("limit_open", on: connection) == "0")

        // A script's own `begin` leaves the transaction open, as it always did.
        _ = try await connection.run("begin; insert into limit_open values (1); \(Self.big)", rowLimit: 1000)
        #expect(await connection.isInTransaction())
        _ = try await connection.run("commit; drop table limit_open", rowLimit: 1)
        await connection.close()
    }

    @Test func aWriteThatReturnsRowsPastTheLimitIsKept() async throws {
        let connection = try await connect()
        _ = try await connection.run("create table limit_returning (x int)", rowLimit: 1)
        let insert = "insert into limit_returning select generate_series(1, 50000) returning x"
        let alone = try await connection.run(insert, rowLimit: 1000)
        #expect(alone.first?.rows.count == 1000)
        #expect(alone.first?.isCutShort == true)
        _ = try await connection.run("with w as (\(insert)) select x from w; select 1", rowLimit: 1000)
        #expect(try await count("limit_returning", on: connection) == "100000")
        _ = try await connection.run("drop table limit_returning", rowLimit: 1)
        await connection.close()
    }

    /// An error in a function's body is counted from the start of what is sent, as any other.
    @Test func anErrorInAFunctionsBodyPointsIntoTheScript() async throws {
        let connection = try await connect()
        for (body, quote) in [("begin\n  retrun 1;\nend", "$$"), ("begin\n  perform ''é''; retrun 1;\nend", "'")] {
            let function = "create function pointed() returns int language plpgsql as \(quote)\n\(body)\n\(quote)"
            let script = TableScript(statements: ["select 'é👍🏽'", function], isAtomic: true)
            let error = await #expect(throws: DatabaseError.self) { try await connection.run(script.sql, rowLimit: 1) }
            let place = try #require(error?.position.flatMap(script.statement))
            #expect(place.index == 1)
            #expect(String(String.UnicodeScalarView(function.unicodeScalars.dropFirst(place.position - 1))).hasPrefix("retrun"))
            // The script began the transaction, so it is the script's to end.
            _ = try await connection.run("rollback", rowLimit: 1)
        }
        await connection.close()
    }

    @Test func aScriptThatFailsIsStillAllOrNothing() async throws {
        let connection = try await connect()
        _ = try await connection.run("create table limit_failing (x int)", rowLimit: 1)
        let sql = "insert into limit_failing values (1); select nope"
        let error = await #expect(throws: DatabaseError.self) { try await connection.run(sql, rowLimit: 10) }
        #expect(error?.position == 46)
        #expect(error?.resultsBefore.map(\.status) == ["INSERT 0 1"])
        #expect(error?.rolledBackBefore == true)
        #expect(await connection.isInTransaction() == false)
        #expect(try await count("limit_failing", on: connection) == "0")

        // What the script committed itself stays.
        let committed = "begin; insert into limit_failing values (1); commit; select nope"
        let later = await #expect(throws: DatabaseError.self) { try await connection.run(committed, rowLimit: 10) }
        #expect(later?.rolledBackBefore == false)
        #expect(try await count("limit_failing", on: connection) == "1")

        let running = try await waiting(on: connection) {
            try await connection.run("insert into limit_failing values (2); select pg_sleep(30)", rowLimit: 10)
        }
        connection.cancel()
        let canceled = await #expect(throws: DatabaseError.self) { try await running.value }
        #expect(canceled?.kind == .canceled)
        #expect(try await count("limit_failing", on: connection) == "1")
        _ = try await connection.run("drop table limit_failing", rowLimit: 1)
        await connection.close()
    }

    @Test func aRoutineWithoutQuotesRunsWholeInAScript() async throws {
        let connection = try await connect()
        let results = try await connection.run(
            """
            create function pg_temp.limit_body(x int) returns int begin atomic
              select 1; select case when x > 0 then 1 else 2 end;
            end;
            select pg_temp.limit_body(5)
            """, rowLimit: 10)
        #expect(results.count == 2)
        #expect(results.last?.rows == [["1"]])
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

    @Test func everyMaintenanceStatementRunsAndSaysWhatItDid() async throws {
        let connection = try await freshDatabase("maintained")
        _ = try await connection.run(
            #"create table "Order Lines" (id int primary key); insert into "Order Lines" select generate_series(1, 100)"#,
            rowLimit: 1)
        #expect(driver.capabilities.maintenance.count == 8)
        for maintenance in driver.capabilities.maintenance {
            let messages = OSAllocatedUnfairLock(initialState: [ServerMessage]())
            try await connection.maintain(maintenance.sql(#"public."Order Lines""#)) { message in
                messages.withLock { $0.append(message) }
            }
            let said = messages.withLock { $0 }
            #expect(!said.isEmpty && said.allSatisfy { $0.level == .info }, "\(maintenance.statement)")
            #expect(said.contains { $0.text.hasPrefix("INFO: ") && $0.text.contains("Order Lines") }, "\(maintenance.statement)")
        }
        await connection.close()
    }

    /// A table the user may not vacuum or analyze is skipped and the statement
    /// succeeds; one the user may not reindex is an error.
    @Test func maintenanceTheUserMayNotDoIsDenied() async throws {
        let connection = try await freshDatabase("maintained_denied")
        _ = try await connection.run(
            """
            create table kept (id int primary key);
            drop role if exists maintains_denied; create role maintains_denied; set role maintains_denied
            """, rowLimit: 1)
        for maintenance in driver.capabilities.maintenance {
            let messages = OSAllocatedUnfairLock(initialState: [ServerMessage]())
            let run = { try await connection.maintain(maintenance.sql("kept")) { message in messages.withLock { $0.append(message) } } }
            if maintenance.name == "Reindex" {
                let refused = await #expect(throws: DatabaseError.self) { try await run() }
                #expect(refused?.kind == .query && refused?.message.contains("kept") == true)
                continue
            }
            try await run()
            let said = messages.withLock { $0 }
            #expect(said.map(\.level) == [.denied], "\(maintenance.statement)")
            #expect(said.first?.text.contains("kept") == true, "\(maintenance.statement)")
        }
        _ = try await connection.run("reset role; drop role maintains_denied", rowLimit: 1)
        await connection.close()
    }

    /// Some partitions done and one skipped: both are said. Any other warning is only that.
    @Test func maintenanceTellsADeniedPartitionFromOtherWarnings() async throws {
        let connection = try await freshDatabase("maintained_partly")
        _ = try await connection.run(
            """
            drop role if exists maintains_partly; create role maintains_partly;
            create table parted (id int) partition by range (id);
            create table mine partition of parted for values from (0) to (10);
            create table theirs partition of parted for values from (10) to (20);
            alter table parted owner to maintains_partly; alter table mine owner to maintains_partly;
            set role maintains_partly
            """, rowLimit: 1)
        let messages = OSAllocatedUnfairLock(initialState: [ServerMessage]())
        try await connection.maintain("VACUUM (VERBOSE) parted") { message in messages.withLock { $0.append(message) } }
        let said = messages.withLock { $0 }
        #expect(said.contains { $0.level == .info && $0.text.contains("mine") })
        #expect(said.filter { $0.level != .info }.map(\.level) == [.denied])
        #expect(said.contains { $0.level == .denied && $0.text.contains("theirs") })

        messages.withLock { $0 = [] }
        try await connection.maintain("do $$ begin raise warning 'permission denied to vacuum'; end $$") { message in
            messages.withLock { $0.append(message) }
        }
        #expect(messages.withLock { $0 }.map(\.level) == [.warning])
        _ = try await connection.run("reset role; drop owned by maintains_partly; drop role maintains_partly", rowLimit: 1)
        await connection.close()
    }

    @Test func maintenanceHandsOverErrorsAndCanBeStopped() async throws {
        let connection = try await freshDatabase("maintained_not")
        _ = try await connection.run("create table kept (id int)", rowLimit: 1)
        let refused = await #expect(throws: DatabaseError.self) { try await connection.maintain("VACUUM (VERBOSE) gone") { _ in } }
        #expect(refused?.message.contains("gone") == true)

        var settings = try #require(TestServer.shared).settings
        settings["dbname"] = "maintained_not"
        let blocker = try await driver.connect(settings)
        _ = try await blocker.run("begin; lock table kept in access exclusive mode", rowLimit: 1)
        let running = try await waiting(on: connection) { try await connection.maintain("VACUUM (FULL, VERBOSE) kept") { _ in } }
        connection.cancel()
        let stopped = await #expect(throws: DatabaseError.self) { try await running.value }
        #expect(stopped?.kind == .canceled)
        await blocker.close()
        await connection.close()
    }

    @Test func aRunningQueryCanBeStopped() async throws {
        let connection = try await connect()
        let running = try await waiting(on: connection) { try await connection.run("select pg_sleep(30)", rowLimit: 10) }
        let start = ContinuousClock.now
        connection.cancel()
        let error = await #expect(throws: DatabaseError.self) { try await running.value }
        #expect(error?.kind == .canceled)
        #expect(ContinuousClock.now - start < .seconds(10))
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

    /// The chosen schema goes in front of the path, in place of the one
    /// chosen before, and closing loses nothing by it.
    @Test func aChosenSchemaGoesInFrontOfThePath() async throws {
        let connection = try await connect()
        func path() async throws -> String? {
            try await connection.run("show search_path", rowLimit: 1).first?.rows.first?.first ?? nil
        }
        _ = try await connection.run(
            """
            create schema "Chosen, 'One'"; create schema chosen_two;
            create table "Chosen, 'One'".here (x int); create table public.chosen_fallback (x int)
            """, rowLimit: 1)
        #expect(try await connection.schemas().contains("Chosen, 'One'"))
        #expect(try await !connection.schemas().contains("pg_toast"))
        try await connection.setSchema("chosen_two")
        try await connection.setSchema("Chosen, 'One'")
        #expect(try await path() == "\"Chosen, 'One'\", \"$user\", public")
        #expect(await connection.currentSchema() == "Chosen, 'One'")
        _ = try await connection.run("select * from here, chosen_fallback", rowLimit: 1)
        #expect(await connection.reasonToStayOpen() == nil)

        // The user's own path is a reason, and the one the next goes in front of.
        _ = try await connection.run("set search_path = public", rowLimit: 1)
        #expect(await connection.reasonToStayOpen() == "has settings made with SET")
        try await connection.setSchema("chosen_two")
        #expect(try await path() == "chosen_two, public")

        // Rolled back, the path is what it was.
        _ = try await connection.run("begin", rowLimit: 1)
        try await connection.setSchema("Chosen, 'One'")
        #expect(await connection.currentSchema() == "Chosen, 'One'")
        _ = try await connection.run("rollback", rowLimit: 1)
        #expect(await connection.currentSchema() == "chosen_two")
        #expect(await connection.reasonToStayOpen() == nil)

        await #expect(throws: DatabaseError.self) { try await connection.setSchema("chosen_nowhere") }
        #expect(await connection.currentSchema() == "chosen_two")
        _ = try await connection.run(
            "drop schema \"Chosen, 'One'\" cascade; drop schema chosen_two; drop table public.chosen_fallback", rowLimit: 1)
        await connection.close()
    }

    /// What a new connection would not have: an open transaction, `SET`
    /// values, temporary tables. What the connection itself set does not count.
    @Test func itSaysWhatClosingWouldLose() async throws {
        let connection = try await connect()
        #expect(await connection.reasonToStayOpen() == nil)
        #expect(await !connection.isInTransaction())
        _ = try await connection.run("begin", rowLimit: 1)
        #expect(await connection.reasonToStayOpen() == "in a transaction")
        #expect(await connection.isInTransaction())
        _ = try? await connection.run("select nope", rowLimit: 1)
        #expect(await connection.reasonToStayOpen() == "in a transaction")
        #expect(await connection.isInTransaction())
        _ = try await connection.run("rollback", rowLimit: 1)
        #expect(await connection.reasonToStayOpen() == nil)
        #expect(await !connection.isInTransaction())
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

    @Test func theCatalogMarksWhatAnExtensionBrought() async throws {
        let connection = try await freshDatabase("extension_functions")
        _ = try await connection.run(
            """
            create schema identity;
            create extension pgcrypto schema identity;
            create function identity.hashed(word text) returns text language sql
              as $$ select identity.crypt(word, identity.gen_salt('bf')) $$;
            """, rowLimit: 1)
        let nodes = try #require(try await connection.catalog().first { $0.name == "identity" }).children
        #expect(nodes.filter { !$0.isFromExtension }.map(\.name) == ["hashed"])
        let crypt = try #require(nodes.first { $0.name == "crypt" })
        #expect(crypt.isFromExtension)
        // Still there for completion and the parameter hint.
        #expect(crypt.parameters?.map(\.type) == ["text", "text"])
        await connection.close()
    }

    /// In a database of its own: another test reading the catalog as the enum
    /// goes would fail on the default that is a value of it.
    @Test func theCatalogSaysWhatACallTakes() async throws {
        let connection = try await freshDatabase("call_parameters")
        _ = try await connection.run(
            """
            create schema calls;
            create type calls.mood as enum ('ok');
            create function calls.users(customer uuid, "limit" integer default 50, note text default 'a, b',
                feeling calls.mood default 'ok', since date default null, at timestamptz default now(),
                mixed text default 'a'::text || 'b',
                out total bigint, out name text)
              language sql as 'select 1::bigint, null::text';
            create function calls.many(text, variadic parts text[]) returns text language sql as 'select $1';
            create function calls.listed(a int) returns table (b int) language sql as 'select 1';
            create function calls.nothing() returns int language sql as 'select 1';
            create procedure calls.tidy(days int, inout kept int, out gone int) language sql as 'select 1, 2';
            """, rowLimit: 1)
        let catalog = try await connection.catalog()
        await connection.close()
        let routines = try #require(catalog.first { $0.name == "calls" }).children
        func parameters(_ name: String) -> [RoutineParameter]? { routines.first { $0.name == name }?.parameters }
        // What comes back is not passed.
        #expect(parameters("users") == [
            .init(name: "customer", type: "uuid"),
            .init(name: "limit", type: "integer", defaultValue: "50"),
            .init(name: "note", type: "text", defaultValue: "'a, b'"),
            .init(name: "feeling", type: "calls.mood", defaultValue: "'ok'"),
            .init(name: "since", type: "date", defaultValue: "NULL"),
            .init(name: "at", type: "timestamp with time zone", defaultValue: "now()"),
            // Only a constant loses the cast the server writes after it.
            .init(name: "mixed", type: "text", defaultValue: "('a'::text || 'b'::text)"),
        ])
        #expect(parameters("many") == [.init(name: nil, type: "text"), .init(name: "parts", type: "text[]", isVariadic: true)])
        #expect(parameters("listed") == [.init(name: "a", type: "integer")])
        #expect(parameters("nothing") == [])
        #expect(parameters("tidy") == [
            .init(name: "days", type: "integer"), .init(name: "kept", type: "integer", mode: "INOUT"),
            .init(name: "gone", type: "integer", mode: "OUT"),
        ])
    }

    /// An enum's value taken from under a function's default leaves what a
    /// drop during the read does, for good: said, not tried forever.
    @Test func aCatalogErrorThatStaysIsReported() async throws {
        let connection = try await freshDatabase("catalog_broken")
        _ = try await connection.run(
            """
            create type mood as enum ('ok');
            create function f(a mood default 'ok') returns int language sql as 'select 1';
            set allow_system_table_mods = on;
            delete from pg_catalog.pg_enum where enumtypid = 'mood'::regtype
            """, rowLimit: 1)
        let error = await #expect(throws: DatabaseError.self) { try await connection.catalog() }
        #expect(error?.code == "22P03")
        // The connection is none the worse for it.
        #expect(try await connection.run("drop function f; select 1", rowLimit: 1).last?.rows == [["1"]])
        #expect(try await connection.catalog().contains { $0.name == "public" })
        await connection.close()
    }

    @Test func theServerHasEveryFunctionOffered() async throws {
        let connection = try await connect()
        let has = try await connection.run("select distinct proname from pg_proc where pronamespace = 'pg_catalog'::regnamespace", rowLimit: .max)
        await connection.close()
        let known = Set(has[0].rows.compactMap { $0[0] })
        // The grammar's own.
        let syntax: Set = ["cast", "coalesce", "greatest", "grouping", "least", "nullif", "trim"]
        #expect(driver.dialect.functions.subtracting(known).subtracting(syntax).sorted() == [])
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

    // MARK: Descriptions and DDL

    /// A database of a test's own, dropped and made again.
    private func freshDatabase(_ name: String) async throws -> any DatabaseConnection {
        let connection = try await connect()
        _ = try await connection.run("drop database if exists \(name) with (force)", rowLimit: 1)
        _ = try await connection.run("create database \(name)", rowLimit: 1)
        await connection.close()
        var settings = try #require(TestServer.shared).settings
        settings["dbname"] = name
        return try await driver.connect(settings)
    }

    /// Runs an object's DDL in an empty database holding only what `needs`
    /// makes, and expects the same object there. Returns the DDL.
    @discardableResult
    private func expectSame(
        _ object: CatalogObject, on original: any DatabaseConnection, in name: String, needs: String
    ) async throws -> String {
        let ddl = try await original.ddl(for: object)
        let copy = try await freshDatabase(name)
        _ = try await copy.run(needs, rowLimit: 1)
        do {
            _ = try await copy.run(ddl, rowLimit: 1)
        } catch {
            Issue.record("\(error)\n\(ddl)")
        }
        #expect(try await copy.ddl(for: object) == ddl)
        if !object.kind.isRoutine {
            #expect(try await copy.describe(object) == original.describe(object))
        }
        await copy.close()
        return ddl
    }

    private static let shopNeeds = """
        create schema shop; create schema "Odd Place";
        create type "Odd Place"."Mood" as enum ('ok', 'it''s bad');
        create table shop.customers (region int, id int, primary key (region, id));
        """

    private static let shopTable = #"""
        create function shop.touch() returns trigger language plpgsql as $$ begin new.note := 'a;b'; return new; end $$;
        create unlogged table shop."Order Lines" (
          id bigint generated always as identity (start with 100 increment by 5),
          serial_no smallserial,
          "select" text collate "C" default 'it''s \ odd' not null,
          mood "Odd Place"."Mood" default 'it''s bad',
          region int, customer int,
          price numeric(10,2) constraint price_given not null check (price > 0),
          total numeric generated always as (price * 2) stored,
          during tstzrange, note varchar(40), parent bigint,
          primary key (id) include (price),
          constraint "Unique One" unique nulls not distinct (note, region) deferrable initially deferred,
          constraint to_customer foreign key (region, customer) references shop.customers on delete cascade on update set null,
          constraint to_self foreign key (parent) references shop."Order Lines",
          constraint no_overlap exclude using gist (during with &&)
        ) with (fillfactor = 70);
        alter table shop."Order Lines" drop column parent cascade;
        alter table shop."Order Lines" add column later int default 7;
        alter table shop."Order Lines" add constraint unchecked check (later < 1000) not valid;
        create unique index by_mood on shop."Order Lines" (lower(note), price desc) include (region) where price > 5;
        create index on shop."Order Lines" using hash (region);
        create trigger "Touch It" before insert or update of note on shop."Order Lines"
          for each row when (new.note is not null) execute function shop.touch('x');
        create trigger touch_again before delete on shop."Order Lines" for each row execute function shop.touch();
        alter table shop."Order Lines" disable trigger touch_again;
        comment on table shop."Order Lines" is 'What''s in an order \ a line';
        comment on column shop."Order Lines"."select" is 'odd name';
        comment on index shop.by_mood is 'an index';
        comment on constraint to_customer on shop."Order Lines" is 'a key';
        comment on trigger "Touch It" on shop."Order Lines" is 'a trigger'
        """#

    @Test func aTableIsDescribedInFull() async throws {
        let connection = try await freshDatabase("described")
        _ = try await connection.run(Self.shopNeeds + Self.shopTable, rowLimit: 1)
        let table = try await connection.describe(CatalogObject(kind: .table, schema: "shop", name: "Order Lines"))

        #expect(
            table.columns.map(\.name)
                == ["id", "serial_no", "select", "mood", "region", "customer", "price", "total", "during", "note", "later"])
        let columns = Dictionary(uniqueKeysWithValues: table.columns.map { ($0.name, $0) })
        #expect(columns["id"] == .init(name: "id", type: "bigint", isNullable: false, generation: .identity(always: true)))
        #expect(columns["serial_no"]?.defaultValue == "nextval('shop.\"Order Lines_serial_no_seq\"'::regclass)")
        #expect(
            columns["select"]
                == .init(
                    name: "select", type: "text", isNullable: false, defaultValue: #"'it''s \ odd'::text"#,
                    collation: "pg_catalog.\"C\"", comment: "odd name"))
        #expect(columns["mood"]?.type == "\"Odd Place\".\"Mood\"")
        #expect(columns["price"]?.isNullable == false)
        #expect(columns["price"]?.type == "numeric(10,2)")
        guard case .expression(let total, isStored: true)? = columns["total"]?.generation else {
            Issue.record("total is not generated")
            return
        }
        #expect(total.contains("price"))
        #expect(columns["total"]?.defaultValue == nil)
        #expect(columns["later"]?.defaultValue == "7")

        #expect(table.primaryKey?.columns == ["id"])
        #expect(table.primaryKey?.definition == "PRIMARY KEY (id) INCLUDE (price)")
        #expect(table.uniqueConstraints.map(\.name) == ["Unique One"])
        #expect(table.uniqueConstraints.first?.columns == ["note", "region"])
        #expect(table.checks.map(\.name) == ["Order Lines_price_check", "unchecked"])
        #expect(table.checks.last?.expression == "(later < 1000)")
        #expect(table.foreignKeys.count == 1)
        let key = try #require(table.foreignKeys.first)
        #expect(key.name == "to_customer")
        #expect(key.columns == ["region", "customer"])
        #expect(key.referencedSchema == "shop" && key.referencedTable == "customers")
        #expect(key.referencedColumns == ["region", "id"])
        #expect(key.onDelete == "CASCADE" && key.onUpdate == "SET NULL")

        let indexes = Dictionary(uniqueKeysWithValues: table.indexes.map { ($0.name, $0) })
        #expect(indexes.count == 5)
        let byMood = try #require(indexes["by_mood"])
        #expect(byMood.parts == [.init(.expression("lower((note)::text)")), .init(.column("price"), isDescending: true)])
        #expect(byMood.includedColumns == ["region"])
        #expect(byMood.isUnique && byMood.method == "btree" && byMood.constraint == nil)
        #expect(byMood.predicate == "(price > (5)::numeric)")
        #expect(byMood.comment == "an index")
        #expect(indexes["Order Lines_region_idx"]?.method == "hash")
        #expect(indexes["Unique One"]?.constraint == "Unique One")
        #expect(indexes["no_overlap"]?.constraint == "no_overlap")

        #expect(table.triggers.map(\.name) == ["Touch It", "touch_again"])
        #expect(table.triggers.map(\.isEnabled) == [true, false])
        #expect(table.triggers[0].definition.hasPrefix("CREATE TRIGGER \"Touch It\" BEFORE INSERT OR UPDATE OF note"))
        let function = try #require(table.triggers[0].function)
        #expect(function == CatalogObject(kind: .function, schema: "shop", name: "touch", signature: ""))
        #expect(try await connection.ddl(for: function).contains("new.note := 'a;b'"))
        #expect(table.comment == #"What's in an order \ a line"#)
        #expect(table.options == [.init(id: "tablespace", label: "Tablespace", value: "pg_default")])
        await connection.close()
    }

    /// The definition runs on an empty database and gives the table back.
    @Test func aTablesDDLMakesItAgain() async throws {
        let connection = try await freshDatabase("ddl_table")
        _ = try await connection.run(Self.shopNeeds + Self.shopTable, rowLimit: 1)
        let table = CatalogObject(kind: .table, schema: "shop", name: "Order Lines")
        let ddl = try await expectSame(table, on: connection, in: "ddl_table_copy", needs: Self.shopNeeds)
        #expect(ddl.contains("CREATE UNLOGGED TABLE shop.\"Order Lines\" ("))
        #expect(ddl.contains("NOT VALID"))
        #expect(ddl.contains("CONSTRAINT price_given NOT NULL"))
        #expect(ddl.contains("(INCREMENT BY 5 START WITH 100)"))
        #expect(ddl.contains("DISABLE TRIGGER touch_again"))
        // One function runs both triggers, and is written once.
        #expect(ddl.components(separatedBy: "FUNCTION shop.touch()\n").count == 2)
        await connection.close()
    }

    /// A copy that showed every row would be worse than none.
    @Test func aTablesRowSecurityIsMadeAgain() async throws {
        let connection = try await freshDatabase("ddl_policies")
        // Roles are the whole server's, so they are there for the copy too.
        _ = try await connection.run(
            #"""
            create role "Row Reader"; create role row_writer;
            create table notes (id int, author name, body text);
            create policy "Own Notes" on notes using (author = current_user);
            create policy reading on notes as restrictive for select to "Row Reader", row_writer using (id > 0);
            create policy adding on notes for insert to row_writer with check (body <> 'it''s');
            create policy changing on notes for update using (id > 1) with check (id > 2);
            create policy removing on notes for delete using (false);
            comment on policy reading on notes is 'who reads';
            alter table notes enable row level security, force row level security;
            create table resting (id int); create policy later on resting using (id = 1);
            create table forced (id int); alter table forced force row level security
            """#, rowLimit: 1)
        func table(_ name: String) -> CatalogObject { CatalogObject(kind: .table, schema: "public", name: name) }
        let ddl = try await expectSame(table("notes"), on: connection, in: "ddl_policies_copy", needs: "")
        for expected in [
            #"CREATE POLICY "Own Notes" ON public.notes AS PERMISSIVE FOR ALL TO PUBLIC USING ("#,
            #"CREATE POLICY reading ON public.notes AS RESTRICTIVE FOR SELECT TO "Row Reader", row_writer USING ((id > 0));"#,
            "CREATE POLICY adding ON public.notes AS PERMISSIVE FOR INSERT TO row_writer WITH CHECK (",
            "FOR UPDATE TO PUBLIC USING ((id > 1)) WITH CHECK ((id > 2));",
            "FOR DELETE TO PUBLIC USING (false);",
            "ALTER TABLE ONLY public.notes ENABLE ROW LEVEL SECURITY;",
            "ALTER TABLE ONLY public.notes FORCE ROW LEVEL SECURITY;",
            "COMMENT ON POLICY reading ON public.notes IS 'who reads';",
        ] { #expect(ddl.contains(expected), "\(expected)\n\(ddl)") }

        // Off is written as off, with the policies that wait for it.
        let resting = try await expectSame(table("resting"), on: connection, in: "ddl_policies_copy", needs: "")
        #expect(resting.contains("CREATE POLICY later") && !resting.contains("ROW LEVEL SECURITY"))
        let forced = try await expectSame(table("forced"), on: connection, in: "ddl_policies_copy", needs: "")
        #expect(forced.contains("FORCE ROW LEVEL") && !forced.contains("ENABLE ROW LEVEL"))

        // The copy hides what the original hides.
        let copy = try await freshDatabase("ddl_policies_copy")
        _ = try await copy.run(ddl, rowLimit: 1)
        let seen = try await copy.run(
            """
            insert into notes values (1, 'Row Reader', 'mine'), (2, 'row_writer', 'not mine');
            grant select on notes to "Row Reader"; set role "Row Reader"; select body from notes
            """, rowLimit: 10)
        #expect(seen.last?.rows == [["mine"]])
        await copy.close()
        await connection.close()
    }

    @Test func partitionsAndInheritedTablesAreMadeAgain() async throws {
        let parents = """
            create table events (id int not null, at date not null, kind text, primary key (id, at)) partition by range (at);
            create index on events (kind);
            create function noted() returns trigger language plpgsql as $$ begin return new; end $$;
            create trigger noting after insert on events for each row execute function noted();
            create table base (id int, label text)
            """
        let connection = try await freshDatabase("ddl_partitions")
        _ = try await connection.run(
            """
            \(parents);
            create table events_2026 partition of events for values from ('2026-01-01') to ('2027-01-01');
            create table derived (extra int) inherits (base);
            alter table derived alter column label set default 'x', alter column label set not null;
            create table watchers (id int, at date, foreign key (id, at) references events)
            """, rowLimit: 1)
        func table(_ name: String) -> CatalogObject { CatalogObject(kind: .table, schema: "public", name: name) }
        let whole = try await expectSame(table("events"), on: connection, in: "ddl_partitions_copy", needs: "")
        #expect(whole.contains("PARTITION BY RANGE (at)"))
        let part = try await expectSame(table("events_2026"), on: connection, in: "ddl_partitions_copy", needs: parents)
        #expect(part.contains("ATTACH PARTITION public.events_2026 FOR VALUES FROM ('2026-01-01') TO ('2027-01-01')"))
        let derived = try await expectSame(table("derived"), on: connection, in: "ddl_partitions_copy", needs: parents)
        #expect(derived.contains("INHERITS (public.base)"))
        // The server keeps a key for each partition referred to; the user made one.
        #expect(try await connection.describe(table("watchers")).foreignKeys.count == 1)
        try await expectSame(table("watchers"), on: connection, in: "ddl_partitions_copy", needs: parents)
        await connection.close()
    }

    // MARK: Exports

    private func settings(_ database: String) throws -> ConnectionSettings {
        var settings = try #require(TestServer.shared).settings
        settings["dbname"] = database
        return settings
    }

    @Test func aTableComesBackFromItsExportWithTheSameRows() async throws {
        let original = try await freshDatabase("export_rows")
        _ = try await original.run(
            #"""
            create schema shop;
            create table shop."Order Lines" (
              id bigint generated always as identity primary key, code serial, parent bigint references shop."Order Lines",
              "Select" text, price numeric(10, 2), small real, big double precision, ok boolean, raw bytea, doc jsonb,
              tags text[], at timestamptz, span interval, day date, bits bit(3),
              twice numeric generated always as (price * 2) stored, touched int default 0);
            insert into shop."Order Lines" (parent, "Select", price, small, big, ok, raw, doc, tags, at, span, day, bits) values
              (3, 'it''s; -- "x"', 1.50, 0.1, 0.1::float8 + 0.2, true, '\x00ff27', '{"a": "\\ ''"}', '{a,"b,c",null}',
               '2026-11-01 01:30:00.123456-05', '-1 day 02:03:04', '0044-03-15 BC', '101'),
              (1, E'back\\slash\nline ''\u0301 é', 'NaN', '-0', 'Infinity', false, '', 'null', '{}', 'infinity', '1 year', 'infinity', null),
              (null, '', -3, 3.4028235e38, 5e-324, null, null, null, null, null, null, null, '000'),
              (5, null, 0, 1, -1e300, true, null, '1', null, null, null, '2026-01-02', null),
              (5, 'last', 0, 1, 1, true, null, '1', null, null, null, '2026-01-02', null);
            create function shop.touch() returns trigger language plpgsql as $$ begin new.touched := 1; return new; end $$;
            create trigger touching before insert on shop."Order Lines" for each row execute function shop.touch();
            alter table shop."Order Lines" enable row level security, force row level security;
            alter table shop."Order Lines" add constraint later check (price <> 0) not valid;
            select setval(pg_get_serial_sequence('shop."Order Lines"', 'id'), 41);
            alter database export_rows set datestyle = 'SQL, DMY'; alter database export_rows set intervalstyle = 'sql_standard'
            """#, rowLimit: 1)
        let table = CatalogObject(kind: .table, schema: "shop", name: "Order Lines")
        let rows = #"set extra_float_digits = 3; select * from shop."Order Lines" order by id"#
        let wanted = try await original.run(rows, rowLimit: 100).last?.rows
        #expect(wanted?.count == 5)
        let settings = try settings("export_rows")

        let whole = try await exported(.structureAndData, table, driver: driver) { try await driver.connect(settings) }
        let copy = try await freshDatabase("export_rows_copy")
        _ = try await copy.run("create schema shop", rowLimit: 1)
        do { _ = try await copy.run(whole, rowLimit: 1) } catch { Issue.record("\(error)\n\(whole)") }
        #expect(try await copy.run(rows, rowLimit: 100).last?.rows == wanted)
        #expect(try await copy.ddl(for: table) == original.ddl(for: table))
        #expect(whole.components(separatedBy: "INSERT INTO").count == 4)
        // The counters go on, and the trigger runs again.
        let next = #"insert into shop."Order Lines" (price) values (9) returning id, code, touched"#
        #expect(try await copy.run(next, rowLimit: 1).last?.rows == [["42", "6", "1"]])

        let data = try await exported(.data, table, rowsPerStatement: 100, driver: driver) { try await driver.connect(settings) }
        #expect(!data.contains("CREATE TABLE") && !data.contains("twice"))
        _ = try await copy.run(
            #"truncate shop."Order Lines"; alter table shop."Order Lines" disable trigger user, drop constraint later; "# + data,
            rowLimit: 1)
        #expect(try await copy.run(rows, rowLimit: 100).last?.rows == wanted)

        for format in [ResultExport.csv, .json, .excel] {
            let text = try await exported(.data, table, format: format, driver: driver) { try await driver.connect(settings) }
            #expect(text.contains("last"), "\(format)")
        }
        await copy.close()
        await original.close()
    }

    /// Each row refers to a later one or to itself, and with one row to a statement no order of these would do: two refer to each other.
    @Test func rowsThatReferToLaterOnesLoadWithoutTheStructure() async throws {
        let original = try await freshDatabase("export_self")
        let tables = """
            create table "Staff" (
              id int generated always as identity primary key, "Boss" int references "Staff", pay numeric(8, 2) not null,
              twice numeric generated always as (pay * 2) stored);
            create table parts (id int, at int, up int, up_at int, primary key (id, at), foreign key (up, up_at) references parts)
              partition by range (at);
            create table parts_low partition of parts for values from (0) to (10);
            create table parts_high partition of parts for values from (10) to (20);
            create table plain (id int primary key, staff int references "Staff")
            """
        _ = try await original.run(
            tables + """
                ;insert into "Staff" ("Boss", pay) values (3, 1.5), (1, 2), (2, 3), (4, 4), (null, 5);
                insert into parts values (1, 1, 2, 2), (2, 2, 3, 11), (3, 11, 1, 1);
                insert into plain values (1, 1), (2, 2)
                """, rowLimit: 1)
        let settings = try settings("export_self")
        let copy = try await freshDatabase("export_self_copy")
        _ = try await copy.run(tables, rowLimit: 1)
        func data(_ name: String) async throws -> String {
            try await exported(
                .data, CatalogObject(kind: .table, schema: "public", name: name), rowsPerStatement: 1, driver: driver
            ) { try await driver.connect(settings) }
        }
        for (name, sql) in [("Staff", #"select * from "Staff" order by id"#), ("parts", "select tableoid::regclass, * from parts order by id")] {
            let text = try await data(name)
            do { _ = try await copy.run(text, rowLimit: 1) } catch {
                _ = try? await copy.run("rollback", rowLimit: 1)
                Issue.record("\(error)\n\(text)")
            }
            let wanted = try await original.run(sql, rowLimit: 10).last?.rows
            #expect(wanted?.isEmpty == false)
            #expect(try await copy.run(sql, rowLimit: 10).last?.rows == wanted)
        }
        // Nothing is left behind, and a key to another table needs none of it.
        #expect(try await copy.run("select to_regclass('pg_temp.ttyrant_rows')", rowLimit: 1).last?.rows == [[nil]])
        #expect(try await data("plain") == "INSERT INTO public.plain (id, staff) VALUES\n(1, 1);\n\nINSERT INTO public.plain (id, staff) VALUES\n(2, 2);\n")

        // A partition by itself has the key of its parent.
        _ = try await original.run("delete from parts; insert into parts values (1, 1, 2, 2), (2, 2, 1, 1)", rowLimit: 1)
        _ = try await copy.run("delete from parts", rowLimit: 1)
        _ = try await copy.run(try await data("parts_low"), rowLimit: 1)
        #expect(try await copy.run("select id, up from parts order by id", rowLimit: 10).last?.rows == [["1", "2"], ["2", "1"]])

        // A client that goes on after an error, as psql does, loads all of the rows or none. No other row refers to the broken one.
        _ = try await copy.run(#"truncate "Staff" cascade"#, rowLimit: 1)
        let broken = try await data("Staff").replacingOccurrences(of: "5.00", with: "'x'")
        #expect(broken.contains("'x'"))
        for statement in broken.components(separatedBy: ";\n") { _ = try? await copy.run(statement, rowLimit: 1) }
        #expect(try await copy.run(#"select count(*) from "Staff""#, rowLimit: 1).last?.rows == [["0"]])
        await copy.close()
        await original.close()
    }

    @Test func aPartitionedTableIsExportedWithItsPartitions() async throws {
        let original = try await freshDatabase("export_parts")
        _ = try await original.run(
            """
            create table kinds (kind text primary key); insert into kinds values ('a'), ('b');
            create table events (id int generated by default as identity, at date not null, kind text references kinds, primary key (id, at))
              partition by range (at);
            create index on events (kind);
            create table events_2026 partition of events for values from ('2026-01-01') to ('2027-01-01') partition by range (at);
            create table events_h1 partition of events_2026 for values from ('2026-01-01') to ('2026-07-01');
            create table events_rest partition of events default;
            create function noted() returns trigger language plpgsql as $$ begin return new; end $$;
            create trigger noting after insert on events for each row execute function noted();
            insert into events (at, kind) values ('2026-02-03', 'a'), ('2030-01-01', 'b'), ('2026-03-01', null)
            """, rowLimit: 1)
        let table = CatalogObject(kind: .table, schema: "public", name: "events")
        let settings = try settings("export_parts")
        let whole = try await exported(.structureAndData, table, driver: driver) { try await driver.connect(settings) }
        let copy = try await freshDatabase("export_parts_copy")
        _ = try await copy.run("create table kinds (kind text primary key); insert into kinds values ('a'), ('b')", rowLimit: 1)
        do { _ = try await copy.run(whole, rowLimit: 1) } catch { Issue.record("\(error)\n\(whole)") }
        let rows = "select tableoid::regclass, * from events order by id"
        #expect(try await copy.run(rows, rowLimit: 10).last?.rows == original.run(rows, rowLimit: 10).last?.rows)
        for name in ["events", "events_2026", "events_h1", "events_rest"] {
            let part = CatalogObject(kind: .table, schema: "public", name: name)
            #expect(try await copy.ddl(for: part) == original.ddl(for: part))
        }
        await copy.close()
        await original.close()
    }

    // MARK: Duplicates

    private func duplicate(
        _ name: String, as copy: TableDuplicate, on connection: any DatabaseConnection
    ) async throws {
        let table = CatalogObject(kind: .table, schema: "Shop", name: name)
        let script = try await connection.script(duplicating: table, as: copy)
        #expect(script.setup.isEmpty && script.finish.isEmpty && script.undo.isEmpty)
        do { _ = try await connection.run(script.create, rowLimit: 1) } catch {
            _ = try? await connection.run("rollback", rowLimit: 1)
            Issue.record("\(error)\n\(script.create)")
        }
    }

    private static let toDuplicate = #"""
        create schema "Shop"; set search_path = "Shop";
        create table makers (id int primary key);
        insert into makers values (1);
        create function touch() returns trigger language plpgsql as 'begin new.touched := new.touched + 1; return new; end';
        create sequence shared;
        create table "Order" (
          gone int, id serial primary key, "It's" smallserial, always int generated always as identity (start 5 increment 5),
          shared int default nextval('shared'), parent int constraint up references "Order", maker int constraint made references makers on delete cascade,
          price int constraint positive check (price > 0), twice int generated always as (price * 2) stored,
          touched int not null default 0, owner text default current_user, unique (price, id)
        ) with (fillfactor = 70);
        alter table "Order" drop column gone;
        create index cheap on "Order" (price) where price < 10;
        comment on table "Order" is 'it''s'; comment on column "Order".price is 'p'; comment on index cheap is 'c';
        insert into "Order" (parent, maker, price) values (null, 1, 3), (1, 1, 4), (1, 1, 5), (1, 1, 6);
        delete from "Order" where id = 4;
        alter table "Order" add constraint late check (price > 3) not valid;
        comment on constraint made on "Order" is 'm';
        create trigger touching before insert or update of price on "Order" for each row when (new.price > 0) execute function touch();
        create trigger off before insert on "Order" for each row execute function touch();
        alter table "Order" disable trigger off; comment on trigger off on "Order" is 'o';
        create policy mine on "Order" using (owner = current_user and '"Order".id' <> '' and exists (
          select 1 from makers m where m.id = "Order".maker));
        comment on policy mine on "Order" is 'y';
        alter table "Order" enable row level security;
        """#

    @Test func aTableIsDuplicatedWithItsRows() async throws {
        let connection = try await freshDatabase("duplicate_rows")
        _ = try await connection.run(Self.toDuplicate, rowLimit: 1)
        let original = CatalogObject(kind: .table, schema: "Shop", name: "Order")
        let copy = CatalogObject(kind: .table, schema: "Shop", name: "Copy of \"it\"")
        let ddl = try await connection.ddl(for: original)
        let rows = "select * from \"Order\" order by id"
        let wanted = try await connection.run(rows, rowLimit: 100).last?.rows
        #expect(wanted?.count == 3)

        try await duplicate(
            "Order", as: .init(name: copy.name, includesRows: true, parts: Set(TableDuplicate.Part.allCases)), on: connection)
        let copied = #"select * from "Copy of ""it""" order by id"#
        #expect(try await connection.run(copied, rowLimit: 100).last?.rows == wanted)
        // The original is as it was, its counters too.
        #expect(try await connection.ddl(for: original) == ddl)
        #expect(try await connection.run(rows, rowLimit: 100).last?.rows == wanted)

        let (old, new) = (try await connection.describe(original), try await connection.describe(copy))
        #expect(new.columns.map(\.name) == old.columns.map(\.name) && new.columns.map(\.type) == old.columns.map(\.type))
        #expect(new.comment == "it's" && new.columns.map(\.comment) == old.columns.map(\.comment))
        #expect(new.primaryKey?.columns == ["id"] && new.uniqueConstraints.map(\.columns) == [["price", "id"]])
        #expect(Set(new.checks.map(\.definition)) == Set(old.checks.map(\.definition)) && new.checks.count == 2)
        #expect(new.indexes.count == old.indexes.count && new.indexes.contains { $0.predicate != nil && $0.comment == "c" })
        // A key into itself is into the copy; the other goes where it went.
        #expect(new.foreignKeys.map(\.name) == ["made", "up"] && new.foreignKeys.map(\.referencedTable) == ["makers", copy.name])
        #expect(new.foreignKeys[0].onDelete == "CASCADE" && new.foreignKeys[0].comment == "m")
        #expect(new.triggers.map(\.name) == ["off", "touching"] && new.triggers.map(\.isEnabled) == [false, true])
        #expect(new.triggers[0].comment == "o")
        let made = try await connection.ddl(for: copy)
        #expect(made.contains("fillfactor='70'") && made.contains("ENABLE ROW LEVEL SECURITY"))
        #expect(made.contains(#"(m.id = "Copy of ""it""".maker)"#) && made.contains(#"'"Order".id'"#), "\(made)")

        // It counts on by itself, past the row that was deleted; the shared sequence is still shared.
        let insert = #"insert into "Copy of ""it""" (price) values (9) returning id, "It's", always, shared, touched"#
        #expect(try await connection.run(insert, rowLimit: 1).last?.rows == [["5", "5", "25", "5", "1"]])
        #expect(
            try await connection.run(#"insert into "Order" (price) values (9) returning id, "It's", always, shared"#, rowLimit: 1).last?.rows
                == [["5", "5", "25", "6"]])
        // Nothing of the copy hangs on the original.
        _ = try await connection.run(#"drop table "Order""#, rowLimit: 1)
        await connection.close()
    }

    @Test func aTableIsDuplicatedWithoutItsRowsOrWhatWasNotAskedFor() async throws {
        let connection = try await freshDatabase("duplicate_bare")
        _ = try await connection.run(Self.toDuplicate, rowLimit: 1)
        try await duplicate("Order", as: .init(name: "bare", includesRows: false), on: connection)
        let copy = CatalogObject(kind: .table, schema: "Shop", name: "bare")
        let new = try await connection.describe(copy)
        #expect(new.foreignKeys.isEmpty && new.triggers.isEmpty && new.checks.count == 2)
        #expect(try await !connection.ddl(for: copy).contains("POLICY"))
        #expect(
            try await connection.run(#"insert into bare (price) values (9) returning id, "It's", always"#, rowLimit: 1).last?.rows
                == [["1", "1", "5"]])
        #expect(try await connection.run("select count(*) from bare", rowLimit: 1).last?.rows == [["1"]])
        // A name that is there is refused, and one the server would cut short too.
        let table = CatalogObject(kind: .table, schema: "Shop", name: "Order")
        let again = try await connection.script(duplicating: table, as: .init(name: "bare", includesRows: true))
        await #expect(throws: DatabaseError.self) { try await connection.run(again.create, rowLimit: 1) }
        _ = try await connection.run("rollback", rowLimit: 1)
        await #expect(throws: DatabaseError.self) {
            try await connection.script(duplicating: table, as: .init(name: String(repeating: "é", count: 32), includesRows: true))
        }
        await connection.close()
    }

    /// Row security that hides rows from this user is an error, not a copy with rows missing.
    @Test func rowsThatCannotBeSeenAreNotLeftOutSilently() async throws {
        let connection = try await freshDatabase("duplicate_hidden")
        _ = try await connection.run(
            Self.toDuplicate + """
                ;create role duplicator; grant all on schema "Shop" to duplicator; grant all on all tables in schema "Shop" to duplicator;
                grant all on all sequences in schema "Shop" to duplicator; set role duplicator
                """, rowLimit: 1)
        let table = CatalogObject(kind: .table, schema: "Shop", name: "Order")
        let script = try await connection.script(duplicating: table, as: .init(name: "seen", includesRows: true))
        await #expect(throws: DatabaseError.self) { try await connection.run(script.create, rowLimit: 1) }
        _ = try await connection.run("rollback", rowLimit: 1)
        #expect(try await connection.run("select to_regclass('seen')", rowLimit: 1).last?.rows == [[nil]])
        _ = try await connection.run("reset role; drop owned by duplicator; drop role duplicator", rowLimit: 1)
        await connection.close()
    }

    @Test func aPartitionedTableAndAPartitionBecomePlainTables() async throws {
        let connection = try await freshDatabase("duplicate_parts")
        _ = try await connection.run(
            """
            create schema "Shop"; set search_path = "Shop";
            create table events (id int generated by default as identity, day int, primary key (id, day)) partition by range (day);
            create table early partition of events for values from (0) to (10);
            create table later partition of events for values from (10) to (20);
            insert into events (day) values (1), (2), (11)
            """, rowLimit: 1)
        try await duplicate("events", as: .init(name: "all_events", includesRows: true), on: connection)
        #expect(
            try await connection.run("insert into all_events (day) values (99) returning id", rowLimit: 1).last?.rows == [["4"]])
        #expect(try await connection.run("select count(*) from all_events", rowLimit: 1).last?.rows == [["4"]])
        try await duplicate("early", as: .init(name: "early_copy", includesRows: true), on: connection)
        #expect(try await connection.run("select id, day from early_copy order by id", rowLimit: 9).last?.rows == [["1", "1"], ["2", "2"]])
        await connection.close()
    }

    @Test func aViewIsExportedAsRowsAndAForeignTableNeverWithItsStructure() async throws {
        let original = try await freshDatabase("export_view")
        _ = try await original.run("create view answers as select 42 as n, 'x' as \"T\"", rowLimit: 1)
        let settings = try settings("export_view")
        let view = CatalogObject(kind: .view, schema: "public", name: "answers")
        let text = try await exported(.data, view, driver: driver) { try await driver.connect(settings) }
        #expect(text == "INSERT INTO public.answers (n, \"T\") VALUES\n(42, 'x');\n")
        #expect(TableExport.choices(for: .foreignTable) == [.structure, .data])
        await original.close()
    }

    @Test func viewsRoutinesAndForeignTablesAreMadeAgain() async throws {
        let needs = """
            create schema shop; create type shop.size as enum ('s', 'l');
            create table shop.orders (id int primary key, note text);
            create foreign data wrapper nowhere; create server away foreign data wrapper nowhere
            """
        let connection = try await freshDatabase("ddl_others")
        _ = try await connection.run(
            #"""
            \#(needs);
            create view shop.recent with (security_barrier) as select id, note as "The Note" from shop.orders where id > 5
              with local check option;
            comment on view shop.recent is 'recent ones'; comment on column shop.recent."The Note" is 'said';
            create materialized view shop.counted as select count(*) as n from shop.orders with no data;
            create unique index counted_n on shop.counted (n);
            create function shop.add(a int, b int default 2) returns int language sql as 'select a + b';
            create function shop.add(a shop.size) returns text language sql as $$ select 'one'::text $$;
            create procedure shop.tidy(inout n int) language plpgsql as $$ begin n := 1; end $$;
            create aggregate shop.total(int) (sfunc = int4pl, stype = int);
            comment on function shop.add(int, int) is 'adds';
            create foreign table shop.far (id int options (col 'it''s') not null) server away options (place 'x y')
            """#, rowLimit: 1)

        let catalog = try await connection.catalog()
        let shop = try #require(catalog.first { $0.name == "shop" })
        #expect(
            shop.children.map { "\($0.kind) \($0.name)" } == [
                "materialized view counted", "foreign table far", "table orders", "view recent", "function add",
                "function add", "procedure tidy",
            ])
        let routines = shop.children.filter { $0.signature != nil }
        #expect(routines.map(\.signature) == ["a integer, b integer", "a shop.size", "INOUT n integer"])
        #expect(routines.prefix(2).map(\.detail) == ["integer", "text"])

        // Whatever the catalog lists, its DDL makes again.
        for node in shop.children where node.name != "orders" {
            let object = try #require(CatalogObject(node, schema: "shop"))
            let ddl = try await expectSame(object, on: connection, in: "ddl_others_copy", needs: needs)
            if node.name == "recent" { #expect(ddl.contains("security_barrier") && ddl.contains("check_option")) }
            if node.name == "counted" { #expect(ddl.contains("WITH NO DATA") && ddl.contains("counted_n")) }
            if node.signature == "a integer, b integer" {
                #expect(ddl.contains("COMMENT ON FUNCTION shop.add(a integer, b integer) IS 'adds'"))
            }
        }
        // Without its arguments an overloaded name says too little.
        let error = await #expect(throws: DatabaseError.self) {
            try await connection.ddl(for: CatalogObject(kind: .function, schema: "shop", name: "add"))
        }
        #expect(error?.message.contains("arguments") == true)
        await connection.close()
    }

    /// What Edit View runs: its options come along, and what is not in it stays.
    @Test func aViewIsReplacedInPlace() async throws {
        let connection = try await freshDatabase("replaced")
        _ = try await connection.run(
            """
            create schema "My Shop"; set search_path = "My Shop";
            create table orders (id int, note text);
            create view "Late" with (security_barrier = true) as select id, note as "The Note" from orders where id > 5;
            comment on view "Late" is 'kept';
            create function f() returns trigger language plpgsql as $$ begin return new; end $$;
            create trigger t instead of insert on "Late" for each row execute function f();
            create materialized view sums as select count(*) from orders;
            """, rowLimit: 1)
        let view = CatalogObject(kind: .view, schema: "My Shop", name: "Late")
        let before = try await connection.ddl(for: view)
        let definition = try await connection.viewDefinition(of: view)
        #expect(definition.query.hasPrefix("SELECT id") && definition.query.contains("> 5") && definition.tail.isEmpty)
        #expect(try QueryText.viewQuery(definition.query, dialect: driver.dialect) == definition.query)
        let sql = definition.statement(with: definition.query)
        _ = try await connection.run(sql, rowLimit: 1)
        #expect(try await connection.ddl(for: view) == before)
        let changed = definition.query.replacingOccurrences(of: "> 5", with: "> 6") + " -- why"
        _ = try await connection.run(definition.statement(with: changed), rowLimit: 1)
        let after = try await connection.ddl(for: view)
        #expect(after == before.replacingOccurrences(of: "> 5", with: "> 6"))
        #expect(after.contains("kept") && after.contains("CREATE TRIGGER") && after.contains("security_barrier"))
        await #expect(throws: DatabaseError.self) {
            try await connection.viewDefinition(of: CatalogObject(kind: .table, schema: "My Shop", name: "orders"))
        }
        await connection.close()
    }

    /// What Edit runs for a materialized view: the new one has all the old one had, and no more.
    @Test func aMaterializedViewIsMadeAgainWithAllItHad() async throws {
        let connection = try await freshDatabase("recreated")
        _ = try await connection.run(
            """
            drop role if exists "The Owner"; drop role if exists reader; drop role if exists later;
            create role "The Owner"; create role reader; create role later;
            create schema "My Shop"; set search_path = "My Shop";
            grant all on schema "My Shop" to "The Owner";
            create table orders (id int, note text, size int); insert into orders values (1, 'it''s', 2), (7, 'x', 3);
            grant select on orders to "The Owner";
            create materialized view "Sums" with (fillfactor = 70) as select id, note as "The Note", size from orders where id > 5;
            create unique index "By Id" on "Sums" (id); create index on "Sums" (lower("The Note")) where size > 1;
            alter materialized view "Sums" cluster on "By Id";
            alter materialized view "Sums" alter column "The Note" set statistics 500;
            alter materialized view "Sums" alter column "The Note" set storage external;
            alter materialized view "Sums" alter column size set (n_distinct = 5);
            create statistics "My Shop".sizes on id, size from "Sums";
            comment on materialized view "Sums" is 'it''s kept'; comment on column "Sums"."The Note" is 'noted';
            comment on index "By Id" is 'unique';
            grant select on "Sums" to reader with grant option; grant select (id) on "Sums" to public;
            alter materialized view "Sums" owner to "The Owner";
            revoke truncate on "Sums" from "The Owner";
            -- What a view made from now on would have, and this one has not.
            alter default privileges grant select on tables to later;
            """, rowLimit: 1)
        let view = CatalogObject(kind: .materializedView, schema: "My Shop", name: "Sums")
        func facts() async throws -> [[String?]] {
            try await connection.run(
                """
                select pg_get_userbyid(relowner), (select string_agg(a::text, ' ' order by a::text) from unnest(relacl) a),
                  (select string_agg(attname || coalesce(attstattarget, -1) || attstorage::text
                                     || (select coalesce(string_agg(o, ' '), '') from unnest(attoptions) o where o not like 'pg\\_attver=%')
                                     || coalesce(attacl::text, ''), ' ' order by attnum)
                   from pg_attribute where attrelid = c.oid and attnum > 0),
                  (select string_agg(indexrelid::regclass::text || indisclustered, ' ' order by indexrelid::regclass::text)
                   from pg_index where indrelid = c.oid),
                  (select string_agg(pg_get_statisticsobjdef(oid), ' ') from pg_statistic_ext where stxrelid = c.oid),
                  relispopulated::text
                from pg_class c where oid = '"My Shop"."Sums"'::regclass
                """, rowLimit: 5).first?.rows ?? []
        }
        let (before, ddl) = (try await facts(), try await connection.ddl(for: view))
        #expect(before.count == 1 && before[0].allSatisfy { $0 != nil })
        let definition = try await connection.viewDefinition(of: view)
        #expect(definition.recreation != nil && definition.tail.isEmpty)
        #expect(definition.recreation?.restore.contains { $0.contains("pg_attver") } == false)
        let changed = definition.query.replacingOccurrences(of: "> 5", with: "> 0") + " -- why"
        _ = try await connection.run(definition.statement(with: changed), rowLimit: 1)
        #expect(try await facts() == before)
        #expect(try await connection.ddl(for: view) == ddl.replacingOccurrences(of: "> 5", with: "> 0"))
        #expect(try await connection.run("select count(*) from \"My Shop\".\"Sums\"", rowLimit: 1).first?.rows.first?[0] == "2")
        #expect(try await connection.viewDefinition(of: view).recreation == definition.recreation)

        // A query that fails, or a view on it, leaves it as it was.
        await #expect(throws: DatabaseError.self) { try await connection.run(definition.statement(with: "select 1/0 as id"), rowLimit: 1) }
        _ = try await connection.run("rollback; create view \"My Shop\".on_it as select id from \"My Shop\".\"Sums\"", rowLimit: 1)
        let error = await #expect(throws: DatabaseError.self) {
            try await connection.run(definition.statement(with: changed), rowLimit: 1)
        }
        #expect(error?.detail?.contains("on_it") == true)
        _ = try await connection.run("rollback", rowLimit: 1)
        #expect(try await facts() == before)

        // Never filled, it is not filled by an edit.
        _ = try await connection.run("refresh materialized view \"My Shop\".\"Sums\" with no data", rowLimit: 1)
        let empty = try await connection.viewDefinition(of: view)
        #expect(empty.tail == "WITH NO DATA")
        _ = try await connection.run("drop view \"My Shop\".on_it", rowLimit: 1)
        _ = try await connection.run(empty.statement(with: changed), rowLimit: 1)
        #expect(try await facts().first?.last == "false")
        await connection.close()
    }

    /// Someone who does not own the server can edit what a role of theirs owns.
    @Test func aMemberOfItsOwnerMakesAMaterializedViewAgain() async throws {
        let connection = try await freshDatabase("recreated_by_member")
        _ = try await connection.run(
            """
            drop role if exists team; drop role if exists member; create role team; create role member in role team;
            create schema work authorization team; set role member;
            create materialized view work.m as select 1 as id; alter materialized view work.m owner to team;
            grant select on work.m to public;
            """, rowLimit: 1)
        let definition = try await connection.viewDefinition(of: CatalogObject(kind: .materializedView, schema: "work", name: "m"))
        _ = try await connection.run(definition.statement(with: "select 2 as id"), rowLimit: 1)
        let row = try await connection.run(
            "select pg_get_userbyid(relowner), relacl::text, (select id::text from work.m) from pg_class where oid = 'work.m'::regclass",
            rowLimit: 1).first?.rows.first
        #expect(row?[0] == "team" && row?[1]?.contains("=r/team") == true && row?[2] == "2")
        await connection.close()
    }

    /// What saving a new view runs, its query ending in a comment.
    @Test func aNewViewIsMadeOfItsQuery() async throws {
        let connection = try await freshDatabase("new_views")
        for (kind, name) in [(CatalogObject.Kind.view, "One View"), (.materializedView, "kept")] {
            let view = CatalogObject(kind: kind, schema: "public", name: name)
            let query = try QueryText.viewQuery("-- first\nselect ';' as a; -- done", dialect: driver.dialect)
            _ = try await connection.run(QueryText.createView(view, as: query + " -- end", dialect: driver.dialect), rowLimit: 1)
            #expect(try await connection.describe(view).columns.map(\.name) == ["a"])
        }
        await connection.close()
    }

    /// What the tab shows is still the same view to the server.
    @Test func aViewLaidOutIsTheSameView() async throws {
        let connection = try await freshDatabase("laid_out")
        _ = try await connection.run("create table orders (id int, note text, at timestamptz)", rowLimit: 1)
        let queries = [
            "with recent as (select * from orders where at > now() - interval '1 day'), n as (select 1 as one) select r.id, count(*) filter (where r.id > 5) as c, string_agg(r.note, ', ' order by r.id) from recent r join orders o using (id) left join n on n.one = o.id and o.id > 2 group by r.id having count(*) > 1 order by r.id limit 5",
            "select id, case when id between 1 and 5 then 'low' when id is distinct from 7 then left(note, 2) else 'x' end as size, row_number() over (partition by note order by id rows between 1 preceding and current row) from orders where (id = 1 or id = 2) and extract(year from at) = 2026 and id in (select id from orders where id > 5)",
            "select id from orders union all (select 5 order by 1 limit 1) except select 6",
            "select distinct on (o.note) o.note, l.n from orders o cross join lateral (select count(*) as n from orders i where i.id = o.id) l order by o.note, o.id desc",
        ]
        for (index, query) in queries.enumerated() {
            let view = CatalogObject(kind: .view, schema: "public", name: "v\(index)")
            _ = try await connection.run("create view v\(index) as \(query)", rowLimit: 1)
            let before = try await connection.ddl(for: view)
            let definition = try await connection.viewDefinition(of: view)
            let shown = SQLFormatter.format(definition.query, dialect: driver.dialect)
            #expect(SQLFormatter.format(shown, dialect: driver.dialect) == shown)
            #expect(shown.filter { !$0.isWhitespace } == definition.query.filter { !$0.isWhitespace })
            _ = try await connection.run(definition.statement(with: shown), rowLimit: 1)
            #expect(try await connection.ddl(for: view) == before)
        }
        await connection.close()
    }

    @Test func aMaterializedViewIsRefreshed() async throws {
        let connection = try await freshDatabase("refreshed")
        _ = try await connection.run(
            "create table orders (id int); create materialized view sums as select count(*)::int as n from orders; insert into orders values (1)",
            rowLimit: 1)
        let view = CatalogObject(kind: .materializedView, schema: "public", name: "sums")
        func refresh(_ options: Set<DriverCapabilities.Option> = []) async throws {
            _ = try await connection.run(TableChange.refresh.sql(view, options: options, driver: driver), rowLimit: 1)
        }
        func count() async throws -> String? { try await connection.run("select n from sums", rowLimit: 1).first?.rows.first?[0] }
        #expect(try await count() == "0")
        try await refresh()
        #expect(try await count() == "1")
        // The server says what CONCURRENTLY needs.
        let error = await #expect(throws: DatabaseError.self) { try await refresh([.concurrently]) }
        #expect(error?.hint?.contains("unique index") == true)
        _ = try await connection.run("create unique index on sums (n); insert into orders values (2)", rowLimit: 1)
        try await refresh([.concurrently])
        #expect(try await count() == "2")
        _ = try await connection.run(TableChange.drop.sql(view, options: [], driver: driver), rowLimit: 1)
        await connection.close()
    }

    /// Canceled, it keeps the rows it had.
    @Test func aRefreshCanBeCanceled() async throws {
        let connection = try await freshDatabase("refresh_canceled")
        _ = try await connection.run(
            "create table waits (s int); create materialized view slow as select pg_sleep(s)::text, s from waits; insert into waits values (30)",
            rowLimit: 1)
        let view = CatalogObject(kind: .materializedView, schema: "public", name: "slow")
        let sql = TableChange.refresh.sql(view, options: [], driver: driver)
        let refreshing = Task { try await connection.run(sql, rowLimit: 1) }
        // A cancel before the statement starts is lost, so it is sent until it takes.
        let canceling = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                connection.cancel()
            }
        }
        let error = await #expect(throws: DatabaseError.self) { try await refreshing.value }
        canceling.cancel()
        await canceling.value
        #expect(error?.kind == .canceled)
        #expect(try await connection.run("select count(*) from slow", rowLimit: 1).first?.rows == [["0"]])
        await connection.close()
    }

    @Test func aRoutineIsChangedInOneTransaction() async throws {
        let connection = try await freshDatabase("routine_edit")
        _ = try await connection.run(
            """
            create function add(a int, b int) returns int language sql as 'select a + b';
            create function add(a text) returns text language sql as 'select a';
            comment on function add(int, int) is 'adds'
            """, rowLimit: 1)
        let add = CatalogObject(kind: .function, schema: "public", name: "add", signature: "a integer, b integer")
        let before = try await connection.routine(add)
        #expect(before.warnings.isEmpty && before.sql.contains("'adds'"))
        #expect(driver.dialect.routineCreated(by: before.sql) == CatalogObject(kind: .function, schema: "public", name: "add"))
        let text = before.sql.replacingOccurrences(of: "a + b", with: "a - b").replacingOccurrences(of: "'adds'", with: "'takes'")
        _ = try await connection.run(driver.script(changing: add, to: text).sql, rowLimit: 1)
        #expect(try await connection.routine(add).sql == text)

        // The comment fails, and takes the change back with it.
        let bad = text.replacingOccurrences(of: "a - b", with: "a * b").replacingOccurrences(of: "COMMENT ON FUNCTION public.", with: "COMMENT ON FUNCTION gone.")
        await #expect(throws: DatabaseError.self) {
            try await connection.run(driver.script(changing: add, to: bad).sql, rowLimit: 1)
        }
        _ = try await connection.run("rollback", rowLimit: 1)
        #expect(try await connection.routine(add).sql == text)
        await connection.close()
    }

    @Test func aCallRunsAsItIs() async throws {
        let connection = try await freshDatabase("routine_calls")
        _ = try await connection.run(
            """
            create function pick(a int, "B c" timestamp default now()) returns int language sql as 'select a';
            create function pick(a text) returns text language sql as 'select a';
            create function sums(a int default 1 + 2, b text default 'it''s')
              returns int language sql as 'select a';
            create function many(int, variadic rest text[]) returns int language sql as 'select $1';
            create function touch() returns trigger language plpgsql as $$ begin return new; end $$;
            create procedure back(a int, inout b int) language plpgsql as $$ begin b := 7; end $$
            """, rowLimit: 1)
        let nodes = try #require(try await connection.catalog().first { $0.name == "public" }).children
        #expect(nodes.count == 6)
        for node in nodes {
            let sql = driver.call(node, named: "public.\(node.name)")
            guard node.name != "touch" else {
                #expect(sql == nil)
                continue
            }
            let results = try await connection.run(try #require(sql), rowLimit: 10)
            if node.name == "back" {
                #expect(sql == "CALL public.back(\n    NULL::integer, -- a\n    NULL::integer -- b INOUT\n);\n")
                #expect(results.last?.rows == [["7"]])
            }
            if node.name == "sums" {
                #expect(results.last?.rows == [["3"]] && sql?.contains("(1 + 2)::integer, -- a (optional)") == true, "\(sql ?? "")")
            }
            if node.name == "many" {
                #expect(sql == "SELECT public.many(\n    NULL::integer,\n    VARIADIC NULL::text[] -- rest\n);\n")
            }
        }
        await connection.close()
    }

    @Test func aTemplateRunsAsItIs() async throws {
        let connection = try await freshDatabase("templates")
        _ = try await connection.run(#"create schema "My Shop""#, rowLimit: 1)
        let kinds: [CatalogObject.Kind] = [.view, .materializedView, .function, .procedure]
        for (index, kind) in kinds.enumerated() {
            let sql = try #require(driver.template(creating: kind, named: "\"My Shop\".t\(index)"))
            _ = try await connection.run(sql, rowLimit: 1)
        }
        let made = try await connection.catalog().first { $0.name == "My Shop" }?.children ?? []
        #expect(made.map(\.name) == ["t0", "t1", "t2", "t3"])
        #expect(made.map(\.kind) == kinds.map(\.rawValue))
        #expect(driver.hasSchemas && driver.template(creating: .table, named: "t") == nil)

        // Every body one can start with is one the server takes and runs.
        let returns = [("integer", false), ("date", true), ("void", false)]
        for (index, (type, isSet)) in returns.enumerated() {
            for language in ["plpgsql", "sql"] {
                let header = RoutineHeader(
                    kind: .function, name: "\(language)\(index)", returns: type, returnsSet: isSet, language: language)
                _ = try await connection.run(
                    "create function \(header.name)() returns \(isSet ? "setof " : "")\(type) language \(language) "
                        + "as $$\n\(driver.startingBody(for: header))\n$$; select * from \(header.name)()", rowLimit: 5)
            }
        }
        let header = RoutineHeader(
            kind: .function, name: "f", arguments: [.init(mode: "OUT", name: "a", type: "int")], returns: "integer",
            language: "plpgsql")
        _ = try await connection.run(
            "create function f(out a int) returns integer language plpgsql as $$\(driver.startingBody(for: header))$$; select f()",
            rowLimit: 5)
        await connection.close()
    }

    /// Since version 17 a partition has its parent's identity column, and
    /// may not bring one of its own when it is attached.
    @Test func aPartitionLeavesTheIdentityToItsParent() async throws {
        let parent = "create table events (id bigint generated always as identity, at date) partition by range (at)"
        let connection = try await freshDatabase("ddl_identity")
        _ = try await connection.run(
            "\(parent); create table events_2026 partition of events for values from ('2026-01-01') to ('2027-01-01')",
            rowLimit: 1)
        let part = CatalogObject(kind: .table, schema: "public", name: "events_2026")
        let ddl = try await expectSame(part, on: connection, in: "ddl_identity_copy", needs: parent)
        #expect(!ddl.contains("IDENTITY"))
        let whole = CatalogObject(kind: .table, schema: "public", name: "events")
        #expect(try await connection.ddl(for: whole).contains("GENERATED ALWAYS AS IDENTITY"))
        await connection.close()
    }

    /// Run in another session, whose temporary schema has another name.
    @Test func aTemporaryTableIsMadeAgain() async throws {
        func table(on connection: any DatabaseConnection) async throws -> CatalogObject {
            let schema = try await connection.run(
                "select nspname from pg_namespace where oid = pg_my_temp_schema()", rowLimit: 1).first?.rows.first?.first
            return CatalogObject(kind: .table, schema: try #require(schema ?? nil), name: "scratch")
        }
        let connection = try await freshDatabase("ddl_temporary")
        _ = try await connection.run(
            """
            create temporary table scratch (id serial, note text);
            create index by_note on scratch (note); comment on index by_note is 'an index'
            """, rowLimit: 1)
        let ddl = try await connection.ddl(for: try await table(on: connection))
        let copy = try await connect()
        _ = try await copy.run(ddl, rowLimit: 1)
        let again = try await copy.ddl(for: try await table(on: copy))
        #expect(again == ddl, "\(again)\n\(ddl)")
        await copy.close()
        await connection.close()
    }

    /// Stopped while it waits to look a table up, reading a definition must
    /// not take the user's transaction with it.
    @Test func stoppingALookupKeepsTheTransaction() async throws {
        let connection = try await freshDatabase("ddl_stopped")
        var settings = try #require(TestServer.shared).settings
        settings["dbname"] = "ddl_stopped"
        let blocker = try await driver.connect(settings)
        _ = try await connection.run("create table kept (id int); begin; insert into kept values (1)", rowLimit: 1)
        _ = try await blocker.run("begin; lock table pg_catalog.pg_class in access exclusive mode", rowLimit: 1)
        let reading = try await waiting(on: connection) {
            try await connection.ddl(for: CatalogObject(kind: .table, schema: "public", name: "kept"))
        }
        connection.cancel()
        let error = await #expect(throws: DatabaseError.self) { try await reading.value }
        #expect(error?.kind == .canceled)
        _ = try await blocker.run("rollback", rowLimit: 1)
        #expect(try await connection.run("select id from kept", rowLimit: 1).first?.rows == [["1"]])
        _ = try await connection.run("commit", rowLimit: 1)
        await blocker.close()
        await connection.close()
    }

    /// The server's own thousands are not read each time the panel is.
    @Test func theCatalogLeavesOutTheServersOwnRoutines() async throws {
        let connection = try await connect()
        let system = try await connection.catalog().filter { driver.isSystemSchema($0.name) }
        #expect(system.contains { $0.name == "pg_catalog" && !$0.children.isEmpty })
        #expect(system.allSatisfy { $0.children.allSatisfy { $0.signature == nil } })
        await connection.close()
    }

    /// A temporary function is its session's alone, and goes when that ends.
    @Test func theCatalogLeavesOutTemporaryRoutines() async throws {
        let other = try await freshDatabase("temporary_routines")
        _ = try await other.run(
            """
            create function pg_temp.passing(x int) returns int language sql as 'select x';
            create function public.lasting(x int) returns int language sql as 'select x'
            """, rowLimit: 1)
        var settings = try #require(TestServer.shared).settings
        settings["dbname"] = "temporary_routines"
        let connection = try await driver.connect(settings)
        for reader in [connection, other] {
            let routines = try await reader.catalog().flatMap(\.children).filter { $0.signature != nil }
            #expect(routines.map(\.name) == ["lasting"])
            #expect(routines.first?.parameters?.map(\.name) == ["x"])
        }
        await connection.close()
        await other.close()
    }

    /// Reading leaves the session, and the transaction it is in, alone.
    @Test func readingADefinitionLeavesTheSessionAsItWas() async throws {
        let connection = try await freshDatabase("ddl_session")
        _ = try await connection.run(
            "create table kept (id int); create function f() returns int language sql as 'select 1'", rowLimit: 1)
        // No schema: the one unqualified names land in.
        let table = CatalogObject(kind: .table, name: "kept")
        let outside = try await connection.ddl(for: table)
        #expect(outside.hasPrefix("CREATE TABLE public.kept ("))
        #expect(try await connection.ddl(for: CatalogObject(kind: .function, name: "f")).contains("public.f()"))
        #expect(await connection.reasonToStayOpen() == nil)
        #expect(await connection.currentSchema() == "public")

        _ = try await connection.run("begin; insert into kept values (1)", rowLimit: 1)
        #expect(try await connection.ddl(for: table) == outside)
        _ = try await connection.catalog()
        #expect(await connection.reasonToStayOpen() == "in a transaction")
        #expect(await connection.currentSchema() == "public")
        _ = try await connection.run("commit", rowLimit: 1)
        #expect(try await connection.run("select id from kept", rowLimit: 1).first?.rows == [["1"]])

        let error = await #expect(throws: DatabaseError.self) {
            try await connection.describe(CatalogObject(kind: .table, schema: "public", name: "it's \\ gone"))
        }
        #expect(error?.message == "There is no table public.it's \\ gone.")
        #expect(await connection.reasonToStayOpen() == nil)
        await connection.close()
    }

    // MARK: Changing a table

    /// Runs what a draft makes of a table, and expects the table it asks
    /// for, with nothing left to change. Returns the statements.
    @discardableResult
    private func apply(
        to table: CatalogObject = PostgresDriverTests.orders, on connection: any DatabaseConnection,
        _ edit: (inout TableDraft) throws -> Void
    ) async throws -> String {
        var draft = TableDraft(editing: table, try await connection.describe(table))
        try edit(&draft)
        let script = try driver.script(for: draft)
        #expect(script.isAtomic)
        do {
            _ = try await connection.run(script.sql, rowLimit: 1)
        } catch {
            Issue.record("\(error)\n\(script.sql)")
            _ = try await connection.run("rollback", rowLimit: 1)
            return script.sql
        }
        let made = try await connection.describe(table)
        #expect(Shape(made) == Shape(draft), "\(script.sql)")
        #expect(try driver.script(for: TableDraft(editing: table, made)).statements.isEmpty)
        return script.sql
    }

    private static let orders = CatalogObject(kind: .table, schema: "shop", name: "Order Lines")

    /// The server's own list, so a version that reserves another word fails this.
    @Test func everyReservedWordCanBeAName() async throws {
        let connection = try await freshDatabase("reserved_words")
        let listed = try await connection.run(
            "select word from pg_get_keywords() where catcode in ('R', 'T') order by word", rowLimit: .max)
        let words = listed[0].rows.compactMap { $0[0] }
        #expect(words.count > 90)
        #expect(Set(words).subtracting(driver.dialect.reservedWords).sorted() == [])

        let table = CatalogObject(kind: .table, schema: "public", name: "user")
        var draft = TableDraft(creating: table)
        draft.columns = words.map { .init(.init(name: $0, type: "integer")) }
        draft.uniqueConstraints = [.init(.init(name: "both", columns: ["user", "verbose"]))]
        let sql = try driver.script(for: draft).sql
        _ = try await connection.run(sql, rowLimit: 1)
        let made = try await connection.describe(table)
        #expect(made.columns.map(\.name) == words)
        #expect(made.uniqueConstraints.map(\.name) == ["both"])
        #expect(made.uniqueConstraints.map(\.columns) == [["user", "verbose"]])
        await connection.close()
    }

    /// What the designer tab does: rows edited, and what rests on a dropped
    /// column dropped with it.
    @Test func aDesignIsApplied() async throws {
        let connection = try await freshDatabase("design_rows")
        let table = CatalogObject(kind: .table, schema: "public", name: "New One")
        var new = TableDesign(creating: table)
        let id = new.addColumn(.init(name: "id", type: "bigint", generation: .identity(always: true)))
        for name in ["a", "b", "c", "d"] { new.addColumn(.init(name: name, type: "integer", comment: "it's \(name)")) }
        new.setInKey(id, true)
        _ = try await connection.run(try driver.script(for: new.draft()).sql, rowLimit: 1)
        _ = try await connection.run(
            """
            alter table "New One" add unique (a) include (d), add check (c > 0), add foreign key (b) references "New One" (id);
            create index by_c on "New One" (c); create index lower_c on "New One" ((c + 1));
            insert into "New One" (a, b, c, d) values (1, 1, 1, 1)
            """, rowLimit: 1)
        let before = try await connection.describe(table)
        // The tab compares the two to see whether somebody changed the table.
        #expect(try await connection.describe(table) == before)

        var design = TableDesign(editing: table, before)
        #expect(!design.isEdited)
        design[1]?.name = "b"
        design[2]?.name = "a"
        design.drop(3)
        design.drop(4)
        design.addColumn(.init(name: "c", type: "text", isNullable: false, defaultValue: "'new'"))
        #expect(design.warnings.count == 4)
        _ = try await connection.run(try driver.script(for: design.draft()).sql, rowLimit: 1)
        let made = try await connection.describe(table)
        #expect(made.columns.map(\.name) == ["id", "b", "a", "c"])
        #expect(made.columns[1].comment == "it's a")
        #expect(made.primaryKey?.columns == ["id"] && made.uniqueConstraints.isEmpty && made.checks.isEmpty)
        #expect(made.foreignKeys.map(\.columns) == [["a"]])
        #expect(made.indexes.map(\.name) == ["New One_pkey"])
        #expect(try await connection.run("select * from \"New One\"", rowLimit: 5).first?.rows == [["1", "1", "1", "new"]])
        await connection.close()
    }

    /// The designer's foreign keys: each made, changed and dropped, then read back.
    @Test func foreignKeysAreDesigned() async throws {
        let connection = try await freshDatabase("design_foreign_keys")
        _ = try await connection.run(
            """
            create table customers (id int primary key);
            create table "Bills" (shop int, number int, primary key (shop, number))
            """, rowLimit: 1)
        func table(_ name: String) -> CatalogObject { CatalogObject(kind: .table, schema: "public", name: name) }
        func apply(_ design: TableDesign) async throws -> (TableDesign, [String: TableDescription.ForeignKey]) {
            let sql = try driver.script(for: design.draft()).sql
            // The first action offered is the one a key has already.
            if !sql.isEmpty { _ = try await connection.run(sql, rowLimit: 1) }
            let made = try await connection.describe(design.table)
            return (TableDesign(editing: design.table, made), Dictionary(uniqueKeysWithValues: made.foreignKeys.map { ($0.name, $0) }))
        }

        var new = TableDesign(creating: table("Orders"))
        let id = new.addColumn(.init(name: "id", type: "int"))
        new.setInKey(id, true)
        for name in ["parent", "customer", "shop", "number"] { new.addColumn(.init(name: name, type: "int")) }
        new.addForeignKey(.init(name: "to_self", columns: [1], reference: .itself([id]), onDelete: "SET NULL"))
        new.addForeignKey(
            .init(columns: [2], reference: .table(schema: "public", name: "customers", columns: ["id"])))
        var (design, keys) = try await apply(new)
        #expect(keys.count == 2)
        #expect(keys["to_self"]?.referencedColumns == ["id"] && keys["to_self"]?.onDelete == "SET NULL")
        let unnamed = try #require(design.foreignKeys.first { $0.value.name != "to_self" })
        #expect(unnamed.value.columns == [2])

        // Every action offered is taken and read back as it was picked.
        for action in driver.capabilities.foreignKeyActions {
            design[foreignKey: unnamed.id]?.onDelete = action
            design[foreignKey: unnamed.id]?.onUpdate = action
            (design, keys) = try await apply(design)
            let key = try #require(keys[unnamed.value.name])
            #expect(key.onDelete == action && key.onUpdate == action)
            #expect(design.foreignKeys.contains { $0.id == unnamed.id && $0.value.name == key.name })
        }

        // Renamed, moved to two columns of another table, beside renamed columns and a new key.
        design[1]?.name = "above"
        design[3]?.name = "store"
        let extra = design.addColumn(.init(name: "extra", type: "int"))
        design[foreignKey: unnamed.id] = .init(
            name: "To Bills", columns: [3, 4], reference: .table(schema: "public", name: "Bills", columns: ["shop", "number"]),
            onDelete: "CASCADE")
        design.addForeignKey(.init(name: "extra_up", columns: [extra], reference: .itself([id])))
        (design, keys) = try await apply(design)
        #expect(Set(keys.keys) == ["to_self", "To Bills", "extra_up"])
        #expect(keys["to_self"]?.columns == ["above"] && keys["to_self"]?.onDelete == "SET NULL")
        let bills = try #require(keys["To Bills"])
        #expect(bills.columns == ["store", "number"] && bills.referencedTable == "Bills")
        #expect(bills.referencedColumns == ["shop", "number"] && bills.onDelete == "CASCADE" && bills.onUpdate == "NO ACTION")

        for key in design.foreignKeys where key.value.name != "To Bills" { design.dropForeignKey(key.id) }
        (design, keys) = try await apply(design)
        #expect(Array(keys.keys) == ["To Bills"] && !design.isEdited)
        #expect(try driver.script(for: design.draft()).statements.isEmpty)
        await connection.close()
    }

    /// The designer's unique and check constraints: each made, changed and
    /// dropped, then read back.
    @Test func constraintsAreDesigned() async throws {
        let connection = try await freshDatabase("designed_constraints")
        func apply(_ design: TableDesign) async throws -> TableDesign {
            _ = try await connection.run(try driver.script(for: design.draft()).sql, rowLimit: 1)
            return TableDesign(editing: design.table, try await connection.describe(design.table))
        }
        func id(_ name: String, _ design: TableDesign) throws -> Int {
            try #require(design.constraints.first { $0.value.name == name }).id
        }

        var new = TableDesign(creating: CatalogObject(kind: .table, schema: "public", name: "Items"))
        for name in ["code", "Shop", "price", "size"] { new.addColumn(.init(name: name, type: "int")) }
        new.addConstraint(.init(name: "one_code", columns: [1, 0]))
        new.addConstraint(.init(columns: [3]))
        new.addConstraint(.init(name: "priced", kind: .check, expression: "price > 0"))
        new.addConstraint(.init(kind: .check, expression: "size < 100"))
        var design = try await apply(new)
        #expect(design.constraints.count == 4 && !design.constraints.contains { $0.value.name.isEmpty })
        #expect(design[constraint: try id("one_code", design)]?.columns == [1, 0])
        #expect(design[constraint: try id("priced", design)]?.expression == "(price > 0)")
        let unnamed = try #require(design.constraints.first { $0.value.kind == .check && $0.value.name != "priced" }).id

        // A new name alone, new columns, a new expression, and a column renamed beside them.
        design[0]?.name = "number"
        design[constraint: try id("one_code", design)] = .init(name: "One Number", columns: [0, 2])
        design[constraint: try id("priced", design)]?.expression = "price > 5 and 'it''s' <> ''"
        design[constraint: unnamed]?.name = "Small"
        design = try await apply(design)
        #expect(design.constraints.count == 4)
        #expect(design[constraint: try id("One Number", design)]?.columns == [0, 2])
        #expect(design[constraint: try id("Small", design)]?.expression == "(size < 100)")
        #expect(design[constraint: try id("priced", design)]?.expression.contains("> 5") == true)
        await #expect(throws: DatabaseError.self) {
            try await connection.run("insert into \"Items\" (price) values (3)", rowLimit: 1)
        }

        // One moved off a dropped column stays; the other on it goes.
        design[constraint: try id("One Number", design)]?.columns = [2]
        design.dropConstraint(try id("Small", design))
        design.drop(3)
        design.addConstraint(.init(name: "pair", columns: [0, 1]))
        design = try await apply(design)
        #expect(Set(design.constraints.map(\.value.name)) == ["One Number", "priced", "pair"])
        for constraint in design.constraints { design.dropConstraint(constraint.id) }
        design = try await apply(design)
        #expect(design.constraints.isEmpty && !design.isEdited)
        #expect(try driver.script(for: design.draft()).statements.isEmpty)
        await connection.close()
    }

    /// The designer's indexes: each made, changed and dropped, then read back.
    @Test func indexesAreDesigned() async throws {
        let connection = try await freshDatabase("designed_indexes")
        func apply(_ design: TableDesign) async throws -> TableDesign {
            _ = try await connection.run(try driver.script(for: design.draft()).sql, rowLimit: 1)
            return TableDesign(editing: design.table, try await connection.describe(design.table))
        }
        func id(_ name: String, _ design: TableDesign) throws -> Int {
            try #require(design.indexes.first { $0.value.name == name }).id
        }

        var new = TableDesign(creating: CatalogObject(kind: .table, schema: "public", name: "Items"))
        for name in ["code", "Shop", "price"] { new.addColumn(.init(name: name, type: "integer")) }
        new.addColumn(.init(name: "tags", type: "text[]"))
        new.addIndex(.init(name: "by_shop", parts: [.init(.column(1)), .init(.column(0), isDescending: true)]))
        new.addIndex(.init(parts: [.init(.column(2))]))
        new.addIndex(.init(name: "by_tag", parts: [.init(.column(3))], method: "gin"))
        var design = try await apply(new)
        #expect(design.indexes.count == 3 && !design.indexes.contains { $0.value.name.isEmpty })
        #expect(design[index: try id("by_shop", design)] == new[index: 0])
        #expect(design[index: try id("by_tag", design)] == new[index: 2])
        let unnamed = try #require(design.indexes.first { $0.value.parts == [.init(.column(2))] }).id

        // Another order, unique, another method, a new name alone, and a column renamed beside them.
        design[0]?.name = "number"
        let shop = TableDesign.Index.Value(
            name: "One Shop", parts: [.init(.column(0)), .init(.column(1), isDescending: true)], isUnique: true)
        design[index: try id("by_shop", design)] = shop
        design[index: unnamed]?.method = "brin"
        design[index: try id("by_tag", design)]?.name = "Tagged"
        #expect(try driver.script(for: design.draft()).sql.contains("ALTER INDEX public.by_tag RENAME TO \"Tagged\""))
        design = try await apply(design)
        #expect(try design.indexes.count == 3 && design[index: try id("One Shop", design)] == shop)
        #expect(design[index: try id("Tagged", design)]?.method == "gin")
        #expect(design.indexes.contains { $0.value.method == "brin" && $0.value.parts == [.init(.column(2))] })

        // What the designer does not change is kept when the index is made anew.
        _ = try await connection.run(
            "create index partly on \"Items\" (price, (number + 1)) include (\"Shop\") where price > 3", rowLimit: 1)
        design = TableDesign(editing: design.table, try await connection.describe(design.table))
        design[1]?.name = "store"
        design[index: try id("partly", design)]?.parts.reverse()
        design = try await apply(design)
        let some = try #require(design.indexes.first { $0.value.name == "partly" })
        #expect(some.included == [1] && some.original?.predicate == "(price > 3)" && some.value.parts.last == .init(.column(2)))
        #expect(some.value.parts.count == 2)

        // Every method on offer is one the server has.
        let methods = try await connection.run("select amname from pg_am where amtype = 'i'", rowLimit: 100)
        let known = Set(methods.flatMap(\.rows).compactMap { $0.first.flatMap { $0 } })
        #expect(known.isSuperset(of: driver.capabilities.indexMethods))

        // One moved off a dropped column stays; the other on it goes.
        design[index: try id("One Shop", design)]?.parts = [.init(.column(0))]
        design.drop(1)
        design.dropIndex(try id("Tagged", design))
        design = try await apply(design)
        #expect(try design.indexes.count == 2 && design[index: try id("One Shop", design)]?.parts == [.init(.column(0))])
        for index in design.indexes { design.dropIndex(index.id) }
        design = try await apply(design)
        #expect(design.indexes.isEmpty && !design.isEdited)
        await connection.close()
    }

    /// A collation picked from the list is read back as the one picked.
    @Test func aCollationIsPickedFromTheServers() async throws {
        let connection = try await freshDatabase("design_collations")
        _ = try await connection.run(
            "create schema \"Odd one\"; create collation \"Odd one\".\"My C\" from \"C\"; create table t (a int)", rowLimit: 1)
        let choices = try await connection.columnChoices()
        #expect(choices.collations.first { $0.name == "C" }?.sql == "pg_catalog.\"C\"")
        #expect(choices.collations.first { $0.name == "Odd one.My C" }?.sql == "\"Odd one\".\"My C\"")
        #expect(!choices.collations.contains { $0.name == "default" })
        #expect(Set(choices.collations.map(\.name)).count == choices.collations.count)
        let table = CatalogObject(kind: .table, schema: "public", name: "t")
        var design = TableDesign(editing: table, try await connection.describe(table))
        let picked = Array(choices.collations.prefix(40)) + choices.collations.suffix(5)
        for (index, collation) in picked.enumerated() {
            design.addColumn(.init(name: "c\(index)", type: "text", collation: collation.sql))
        }
        _ = try await connection.run(try driver.script(for: design.draft()).sql, rowLimit: 1)
        #expect(try await connection.describe(table).columns.dropFirst().map(\.collation) == picked.map(\.sql))
        // What is offered on this server works on it, and only that.
        let works = (try? await connection.run("create table v (a int, b int generated always as (a) virtual)", rowLimit: 1)) != nil
        #expect(choices.computesOnRead == works)
        await connection.close()
    }

    /// The designer's grid takes a type apart, and writes it from the parts.
    @Test func aTypeTakenApartIsStillItself() async throws {
        let connection = try await freshDatabase("design_type_parts")
        let types = [
            "varchar(20)", "varchar", "char(3)", "bpchar", "\"char\"", "numeric(10,2)", "numeric(5)", "numeric", "numeric(3,-2)",
            "timestamp(3)", "timestamptz(6)", "timestamptz", "timetz(2)", "time", "interval(3)", "interval day to second(3)",
            "interval year", "bit(4)", "varbit(9)", "varchar(7)[]", "timestamptz(2)[]", "int4[][]", "float8", "float4", "bool",
            "int2", "int8", "uuid", "jsonb", "name", "text",
        ]
        let made = { (name: String, types: [String]) in
            _ = try await connection.run(
                "create table \(name) (" + types.enumerated().map { "c\($0) \($1)" }.joined(separator: ", ") + ")", rowLimit: 1)
            return try await connection.describe(CatalogObject(kind: .table, schema: "public", name: name)).columns.map(\.type)
        }
        let first = try await made("first", types)
        let again = first.map { driver.capabilities.parts(of: $0).type }
        #expect(again == first)
        #expect(try await made("again", again) == first, "\(again)")
        // As the grid writes a name it completed.
        let offered = driver.capabilities.columnTypes + (driver.capabilities.otherColumnTypes + driver.capabilities.typeAliases.keys)
            .map { driver.capabilities.parts(ColumnTypeParts(name: ""), renamed: $0).type }
        #expect(try await made("offered", offered).count == offered.count)
        await connection.close()
    }

    /// Every way to drop a column of a key of several.
    @Test func aColumnOfAKeyOfSeveralIsDropped() async throws {
        let connection = try await freshDatabase("design_keys")
        let table = CatalogObject(kind: .table, schema: "public", name: "t")
        func remade() async throws -> TableDesign {
            _ = try await connection.run(
                """
                drop table if exists t;
                create table t (a int, b int, c int, d int, primary key (a, b), constraint c_d unique (c, d), constraint to_self foreign key (c, d) references t (a, b) not valid);
                insert into t (a, b, c, d) values (1, 2, 1, 2)
                """, rowLimit: 1)
            return TableDesign(editing: table, try await connection.describe(table))
        }
        func apply(_ design: TableDesign) async throws -> TableDescription {
            _ = try await connection.run(try driver.script(for: design.draft()).sql, rowLimit: 1)
            return try await connection.describe(table)
        }

        // Dropped, with nothing said of the key: that goes whole.
        var design = try await remade()
        #expect(design.key == [0, 1])
        design.drop(1)
        var made = try await apply(design)
        #expect(made.primaryKey == nil && made.columns.map(\.name) == ["a", "c", "d"])

        // Taken out of the key first, and the other way around.
        design = try await remade()
        design.setInKey(1, false)
        design.drop(1)
        made = try await apply(design)
        #expect(made.primaryKey?.columns == ["a"] && made.columns.count == 3)
        design = try await remade()
        design.drop(0)
        design.setInKey(1, true)
        design[1]?.name = "a"
        made = try await apply(design)
        #expect(made.primaryKey?.columns == ["a"] && made.columns.map(\.name) == ["a", "c", "d"])

        // The unique constraint and the foreign key of two columns go whole.
        design = try await remade()
        #expect(!design.isEdited)
        design.drop(3)
        #expect(design.warnings.contains("The unique constraint c_d is dropped with its column."))
        #expect(design.warnings.contains("The foreign key to_self is dropped with its column."))
        made = try await apply(design)
        #expect(made.uniqueConstraints.isEmpty && made.foreignKeys.isEmpty && made.primaryKey?.columns == ["a", "b"])

        // A column the key only includes.
        for picksAgain in [false, true] {
            _ = try await connection.run(
                "drop table t; create table t (a int, b int, c int, constraint k primary key (a, b) include (c))", rowLimit: 1)
            design = TableDesign(editing: table, try await connection.describe(table))
            design.drop(2)
            #expect(design.key.isEmpty)
            if picksAgain {
                design.setInKey(0, true)
                design.setInKey(1, true)
            }
            made = try await apply(design)
            #expect(made.primaryKey?.columns == (picksAgain ? ["a", "b"] : nil) && made.columns.count == 2)
        }
        await connection.close()
    }

    private func shop(_ name: String) async throws -> any DatabaseConnection {
        let connection = try await freshDatabase(name)
        _ = try await connection.run(Self.shopNeeds + Self.shopTable, rowLimit: 1)
        return connection
    }

    @Test func aDesignedTableIsMade() async throws {
        let connection = try await freshDatabase("design_new")
        _ = try await connection.run(
            Self.shopNeeds + "create function shop.touch() returns trigger language plpgsql as $$ begin return new; end $$",
            rowLimit: 1)
        var draft = TableDraft(creating: CatalogObject(kind: .table, schema: "shop", name: "New One"))
        draft.columns = [
            .init(.init(name: "id", type: "bigint", isNullable: false, generation: .identity(always: true))),
            .init(
                .init(
                    name: "select", type: "text", isNullable: false, defaultValue: "'x'::text", collation: "pg_catalog.\"C\"",
                    comment: "it's")),
            .init(.init(name: "region", type: "integer")), .init(.init(name: "customer", type: "integer")),
            .init(.init(name: "twice", type: "integer", generation: .expression("(region * 2)", isStored: true))),
        ]
        draft.primaryKey = .init(.init(name: "new_key", columns: ["id"], comment: "the key"))
        draft.uniqueConstraints = [.init(.init(name: "new_unique", columns: ["region", "select"]))]
        draft.checks = [.init(.init(name: "new_check", expression: "(region > 0)"))]
        draft.foreignKeys = [
            .init(
                .init(
                    name: "new_foreign", columns: ["region", "customer"], referencedSchema: "shop", referencedTable: "customers",
                    referencedColumns: ["region", "id"], onDelete: "CASCADE", onUpdate: "RESTRICT"))
        ]
        draft.indexes = [
            .init(
                .init(
                    name: "New Index",
                    parts: [.init(.expression("lower(\"select\")")), .init(.column("region"), isDescending: true)],
                    includedColumns: ["customer"], isUnique: true, method: "btree", predicate: "(region > 5)",
                    comment: "an index"))
        ]
        draft.triggers = [
            .init(
                .init(
                    name: "touched",
                    definition: "CREATE TRIGGER touched BEFORE INSERT ON shop.\"New One\" FOR EACH ROW EXECUTE FUNCTION shop.touch()",
                    isEnabled: false,
                    function: CatalogObject(kind: .function, schema: "shop", name: "touch", signature: ""), comment: "a trigger"))
        ]
        draft.comment = #"what's \ new"#
        draft.options = [.init(id: "tablespace", label: "Tablespace", value: "pg_default")]
        let script = try driver.script(for: draft)
        _ = try await connection.run(script.sql, rowLimit: 1)
        let made = try await connection.describe(draft.table)
        #expect(Shape(made) == Shape(draft), "\(script.sql)")
        await connection.close()
    }

    @Test func columnsAreAddedDroppedAndRenamed() async throws {
        let connection = try await shop("design_columns")
        _ = try await connection.run("insert into shop.\"Order Lines\" (\"select\", price) values ('a', 2)", rowLimit: 1)
        let sql = try await apply(on: connection) { draft in
            draft.columns.removeAll { ["later", "total"].contains($0.value.name) }
            draft.checks.removeAll { $0.value.name == "unchecked" }
            draft.columns.append(.init(.init(name: "Added", type: "integer", isNullable: false, defaultValue: "4", comment: "new")))
            // Two names that trade places, in the foreign key and out of it.
            let region = try #require(draft.columns.firstIndex { $0.value.name == "region" })
            let customer = try #require(draft.columns.firstIndex { $0.value.name == "customer" })
            draft.renameColumn(at: region, to: "between")
            draft.renameColumn(at: customer, to: "region")
            draft.renameColumn(at: region, to: "customer")
        }
        #expect(!sql.contains("DROP CONSTRAINT to_customer"))
        #expect(try await connection.run("select \"Added\" from shop.\"Order Lines\"", rowLimit: 1).first?.rows == [["4"]])
        await connection.close()
    }

    @Test func columnsAreChanged() async throws {
        let connection = try await freshDatabase("design_types")
        _ = try await connection.run(
            """
            create type mood as enum ('ok', 'bad'); create type feeling as enum ('ok', 'bad');
            create table things (
              id int not null, code text default '7' not null, flag int default 1, mood mood default 'ok', size int default 3,
              name varchar(40) default 'x', tags text[], half int, twice int generated always as (half * 2) stored,
              plain int generated always as (half + 1) stored, number int not null generated always as identity, note text);
            comment on column things.note is 'old';
            insert into things (id, code, half, name, tags) values (41, '12', 4, 'long name', '{1,2}')
            """, rowLimit: 1)
        let table = CatalogObject(kind: .table, schema: "public", name: "things")
        let sql = try await apply(to: table, on: connection) { draft in
            func change(_ name: String, _ edit: (inout TableDescription.Column) -> Void) {
                for place in draft.columns.indices where draft.columns[place].original?.name == name {
                    edit(&draft.columns[place].value)
                }
            }
            change("id") { $0.generation = .identity(always: false); $0.type = "bigint" }
            change("code") { $0.type = "integer"; $0.defaultValue = "8"; $0.isNullable = true }
            change("flag") { $0.type = "boolean"; $0.defaultValue = "true" }
            change("mood") { $0.type = "public.feeling"; $0.defaultValue = nil }
            change("size") { $0.type = "bigint"; $0.isNullable = false; $0.defaultValue = "5"; $0.comment = "how big" }
            change("name") { $0.collation = "pg_catalog.\"C\"" ; $0.defaultValue = nil }
            change("tags") { $0.type = "integer[]" }
            change("twice") { $0.generation = .expression("(half * 3)", isStored: true) }
            change("plain") { $0.generation = nil }
            change("number") { $0.generation = nil }
            change("note") { $0.comment = nil }
        }
        // Only where it must be told: a cast that is written out cuts short what does not fit.
        #expect(sql.contains("ALTER COLUMN code TYPE integer USING code::integer"))
        #expect(sql.contains("USING mood::text::public.feeling"))
        #expect(sql.contains("ALTER COLUMN size TYPE bigint,") || sql.contains("ALTER COLUMN size TYPE bigint;"))
        let rows = try await connection.run("select id, code, flag, mood, tags, twice, plain from things", rowLimit: 2)
        #expect(rows.first?.rows == [["41", "12", "t", "ok", "{1,2}", "12", "5"]])
        // The identity counts on from the rows there are.
        let next = try await connection.run("insert into things (number, size) values (1, 1) returning id", rowLimit: 1)
        #expect(next.first?.rows == [["42"]])

        var draft = TableDraft(editing: table, try await connection.describe(table))
        let name = try #require(draft.columns.firstIndex { $0.value.name == "name" })
        draft.columns[name].value.type = "character varying(3)"
        await #expect(throws: DatabaseError.self) { try await connection.run(try driver.script(for: draft).sql, rowLimit: 1) }
        _ = try await connection.run("rollback", rowLimit: 1)
        #expect(try await connection.run("select name from things where id = 41", rowLimit: 1).first?.rows == [["long name"]])
        await connection.close()
    }

    /// What a definition says and the description does not is kept.
    @Test func constraintsAreAddedDroppedAndChanged() async throws {
        let connection = try await shop("design_constraints")
        var sql = try await apply(on: connection) { draft in
            draft.primaryKey?.value.columns = ["id", "serial_no"]
            draft.uniqueConstraints[0].value.columns = ["region", "note", "customer"]
            draft.uniqueConstraints[0].value.comment = "one of each"
            draft.checks[0].value.expression = "(price > (1)::numeric)"
            draft.checks[1].value.name = "Later"
            draft.foreignKeys[0].value.onDelete = "RESTRICT"
        }
        #expect(sql.contains("PRIMARY KEY (id, serial_no) INCLUDE (price)"))
        #expect(sql.contains("UNIQUE NULLS NOT DISTINCT (region, note, customer) DEFERRABLE INITIALLY DEFERRED"))
        #expect(sql.contains("RENAME CONSTRAINT unchecked TO \"Later\""))
        // The key made anew says again what was said of it.
        #expect(sql.contains("COMMENT ON CONSTRAINT to_customer ON shop.\"Order Lines\" IS 'a key'"))

        sql = try await apply(on: connection) { draft in
            draft.checks[0].value.expression = "(later < 5)"
            draft.foreignKeys = [
                .init(
                    .init(
                        name: "to_self", columns: ["parent"], referencedSchema: "shop", referencedTable: "Order Lines",
                        referencedColumns: ["later"], onDelete: "SET NULL"))
            ]
            draft.columns.append(.init(.init(name: "parent", type: "integer")))
            draft.primaryKey = nil
            draft.uniqueConstraints = [.init(.init(name: "by_later", columns: ["later"]))]
            draft.indexes.removeAll { $0.value.name == "no_overlap" }
        }
        #expect(sql.contains("CHECK ((later < 5)) NOT VALID"))
        #expect(sql.contains("DROP CONSTRAINT no_overlap"))

        // Without a name the server gives one.
        var draft = TableDraft(editing: Self.orders, try await connection.describe(Self.orders))
        draft.primaryKey = .init(.init(name: "", columns: ["id"]))
        _ = try await connection.run(try driver.script(for: draft).sql, rowLimit: 1)
        #expect(try await connection.describe(Self.orders).primaryKey?.name == "Order Lines_pkey")
        await connection.close()
    }

    @Test func foreignKeysKeepWhatIsNotSaidOfThem() async throws {
        let connection = try await freshDatabase("design_foreign")
        _ = try await connection.run(
            """
            create table goals (a int, "B" int, primary key (a, "B"));
            create table sources (x int, "Y" int);
            alter table sources add constraint k foreign key (x, "Y") references goals match full
              on update cascade on delete set null ("Y") deferrable initially deferred not valid
            """, rowLimit: 1)
        let sql = try await apply(to: CatalogObject(kind: .table, schema: "public", name: "sources"), on: connection) { draft in
            draft.renameColumn(at: 1, to: "z")
            draft.foreignKeys[0].value.onUpdate = "RESTRICT"
        }
        #expect(
            sql.contains(
                "FOREIGN KEY (x, z) REFERENCES public.goals(a, \"B\") MATCH FULL ON UPDATE RESTRICT ON DELETE SET NULL (z) DEFERRABLE INITIALLY DEFERRED NOT VALID"
            ), "\(sql)")
        await connection.close()
    }

    @Test func indexesAreAddedDroppedAndChanged() async throws {
        let connection = try await shop("design_indexes")
        _ = try await connection.run(
            """
            create unique index special on shop."Order Lines"
              ("select" collate "POSIX" text_pattern_ops desc nulls last, customer nulls first) nulls not distinct
              with (fillfactor = 60) where "select" <> 'a, (b'
            """, rowLimit: 1)
        let sql = try await apply(on: connection) { draft in
            let special = try #require(draft.indexes.firstIndex { $0.value.name == "special" })
            draft.renameColumn(at: 2, to: "Chosen")
            draft.indexes[special].value.parts.append(.init(.column("later"), isDescending: true))
            draft.indexes[special].value.predicate = "(\"Chosen\" <> 'c'::text)"
            draft.indexes[special].value.includedColumns = ["price"]
            let mood = try #require(draft.indexes.firstIndex { $0.value.name == "by_mood" })
            draft.indexes[mood].value.parts[0].isDescending = true
            draft.indexes[mood].value.name = "By Mood"
            draft.indexes.removeAll { $0.value.name == "Order Lines_region_idx" }
            draft.indexes.append(.init(.init(name: "by_during", parts: [.init(.column("during"))], method: "gist")))
        }
        #expect(
            sql.contains(
                "(\"Chosen\" COLLATE \"POSIX\" text_pattern_ops DESC NULLS LAST, customer NULLS FIRST, later DESC) INCLUDE (price) NULLS NOT DISTINCT WITH (fillfactor='60') WHERE"
            ), "\(sql)")
        #expect(sql.contains("COMMENT ON INDEX shop.\"By Mood\" IS 'an index'"))

        let renamed = try await apply(on: connection) { draft in
            let place = try #require(draft.indexes.firstIndex { $0.value.name == "by_during" })
            draft.indexes[place].value.name = "when"
            draft.indexes[place].value.comment = "said"
        }
        #expect(renamed.contains("ALTER INDEX shop.by_during RENAME TO \"when\"") && !renamed.contains("DROP INDEX"))
        await connection.close()
    }

    /// The designer's triggers, comment and options: each made, changed and
    /// dropped, then read back.
    @Test func triggersTheCommentAndOptionsAreDesigned() async throws {
        let connection = try await freshDatabase("designed_triggers")
        func apply(_ design: TableDesign) async throws -> TableDesign {
            _ = try await connection.run(try driver.script(for: design.draft()).sql, rowLimit: 1)
            return TableDesign(editing: design.table, try await connection.describe(design.table))
        }
        func notes() async throws -> [String?] {
            _ = try await connection.run(#"insert into "Items" (code) values (1)"#, rowLimit: 1)
            let rows = try await connection.run(#"select note from "Items" order by ctid"#, rowLimit: 100).first?.rows ?? []
            return rows.map { $0[0] }
        }

        var new = TableDesign(creating: CatalogObject(kind: .table, schema: "public", name: "Items"))
        new.addColumn(.init(name: "code", type: "int"))
        new.addColumn(.init(name: "note", type: "text"))
        new.comment = "what's sold"
        new.addTrigger(
            .init(
                name: "Touch It",
                definition: #"CREATE TRIGGER "Touch It" BEFORE INSERT ON public."Items" FOR EACH ROW EXECUTE FUNCTION public.touch();"#,
                function: "CREATE OR REPLACE FUNCTION public.touch() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN NEW.note := 'a;b'; RETURN NEW; END; $$;",
                isEnabled: false, comment: "a trigger"))
        var design = try await apply(new)
        #expect(design.comment == "what's sold" && !design.isEdited)
        #expect(try driver.script(for: design.draft()).statements.isEmpty)
        let made = try #require(design[trigger: 0])
        #expect(made.name == "Touch It" && !made.isEnabled && made.comment == "a trigger")
        #expect(made.function.hasPrefix("CREATE OR REPLACE FUNCTION public.touch()") && made.function.contains("'a;b'"))
        #expect(driver.dialect.triggerName(in: made.definition) == "Touch It")
        #expect(try await notes() == [nil])

        // The function alone: the trigger stays as it is, and is only switched on.
        design[trigger: 0]?.function = made.function.replacingOccurrences(of: "'a;b'", with: "'c'")
        design[trigger: 0]?.isEnabled = true
        let script = try driver.script(for: design.draft())
        #expect(script.statements.count == 2 && script.statements[0].hasPrefix("CREATE OR REPLACE FUNCTION public.touch()"))
        #expect(script.statements[1] == #"ALTER TABLE public."Items" ENABLE TRIGGER "Touch It""#)
        design = try await apply(design)
        #expect(!design.isEdited && design[trigger: 0]?.isEnabled == true)
        #expect(try await notes() == [nil, "c"])

        // Another table's trigger runs the function too: editing it here says so first.
        #expect(design.warnings.isEmpty && design.original?.triggers[0].functionUsers == [])
        _ = try await connection.run(
            """
            create table "Other One" (code int);
            create trigger also before insert on "Other One" for each row execute function public.touch()
            """, rowLimit: 1)
        design = TableDesign(editing: design.table, try await connection.describe(design.table))
        #expect(design.original?.triggers[0].functionUsers == [#"also on public."Other One""#])
        #expect(design.warnings.isEmpty)
        design[trigger: 0]?.function += "\n-- edited"
        #expect(
            design.warnings == [
                #"The function public.touch() also runs another trigger, which changes with it: also on public."Other One"."#
            ])
        design = TableDesign(editing: design.table, try #require(design.original))

        // A new name in its statement makes it anew, with the comment it had.
        design[trigger: 0]?.name = "later"
        let before = try #require(design[trigger: 0]).definition
        design[trigger: 0]?.definition = driver.dialect.triggerStatement(before, named: "later")
        design.comment = ""
        let renamed = try driver.script(for: design.draft()).sql
        #expect(renamed.contains(#"DROP TRIGGER "Touch It" ON public."Items""#) && !renamed.contains("FUNCTION public.touch() RETURNS"))
        #expect(renamed.contains("COMMENT ON TRIGGER later ON public.\"Items\" IS 'a trigger'"))
        design = try await apply(design)
        #expect(design.triggers.map(\.value.name) == ["later"] && design[trigger: 0]?.comment == "a trigger")
        #expect(design.comment.isEmpty && !design.isEdited)

        // What the server has for a table's options, and what this one has of them.
        let options = try await connection.columnChoices().tableOptions
        #expect(options.map(\.id) == ["tablespace"] && options[0].values.map(\.name) == ["pg_default"])
        #expect(design.options == [.init(id: "tablespace", label: "Tablespace", value: "pg_default")])

        design.dropTrigger(0)
        design = try await apply(design)
        #expect(design.triggers.isEmpty && !design.isEdited)
        #expect(try driver.script(for: design.draft()).statements.isEmpty)
        await connection.close()
    }

    @Test func triggersCommentsAndTheTablespaceAreChanged() async throws {
        let connection = try await shop("design_triggers")
        let sql = try await apply(on: connection) { draft in
            draft.triggers[0].value.definition = draft.triggers[0].value.definition.replacingOccurrences(
                of: "INSERT OR UPDATE OF note", with: "INSERT")
            draft.triggers[0].value.isEnabled = false
            draft.triggers[1].value.isEnabled = true
            draft.triggers[1].value.comment = "last"
            draft.comment = nil
        }
        #expect(sql.contains("COMMENT ON TRIGGER \"Touch It\" ON shop.\"Order Lines\" IS 'a trigger'"))
        #expect(sql.contains("COMMENT ON TABLE shop.\"Order Lines\" IS NULL"))
        try await apply(on: connection) { $0.triggers.removeFirst() }

        // Its definition then says the new name, which the draft's does not.
        var renamed = TableDraft(editing: Self.orders, try await connection.describe(Self.orders))
        renamed.triggers[0].value.name = "touch_later"
        let script = try driver.script(for: renamed)
        #expect(script.statements == ["ALTER TRIGGER touch_again ON shop.\"Order Lines\" RENAME TO touch_later"])
        _ = try await connection.run(script.sql, rowLimit: 1)
        #expect(try await connection.describe(Self.orders).triggers.map(\.name) == ["touch_later"])

        // A tablespace needs a directory of its own, so this one is only read.
        var draft = TableDraft(editing: Self.orders, try await connection.describe(Self.orders))
        draft.options[0].value = "Fast Disk"
        #expect(try driver.script(for: draft).statements == ["ALTER TABLE shop.\"Order Lines\" SET TABLESPACE \"Fast Disk\""])
        await connection.close()
    }

    /// One that fails leaves nothing done.
    @Test func aScriptThatFailsChangesNothing() async throws {
        let connection = try await shop("design_failure")
        let before = try await connection.describe(Self.orders)
        var draft = TableDraft(editing: Self.orders, before)
        draft.comment = "changed"
        draft.columns.append(.init(.init(name: "fine", type: "integer")))
        draft.columns.append(.init(.init(name: "wrong", type: "no_such_type")))
        await #expect(throws: DatabaseError.self) { try await connection.run(try driver.script(for: draft).sql, rowLimit: 1) }
        _ = try await connection.run("rollback", rowLimit: 1)
        #expect(try await connection.describe(Self.orders) == before)
        await connection.close()
    }

    @Test func whatPostgresCannotDoIsRefused() async throws {
        let table = CatalogObject(kind: .table, name: "t")
        func refused(_ change: (inout TableDraft) -> Void) {
            var draft = TableDraft(editing: table, TableDescription(columns: [.init(name: "a", type: "integer")]))
            change(&draft)
            #expect(throws: DatabaseError.self) { try driver.script(for: draft) }
        }
        refused { $0.columns[0].value.generation = .autoIncrement }
        refused { $0.columns[0].value.onUpdate = "now()" }
        refused { $0.columns[0].value.generation = .expression("1", isStored: true) }
        refused { $0.indexes = [.init(.init(name: "i", parts: [.init(.column("a"), prefixLength: 3)], method: "btree"))] }
        refused { $0.options = [.init(id: "engine", label: "Engine", value: "InnoDB")] }
        #expect(throws: DatabaseError.self) {
            try driver.script(for: TableDraft(creating: CatalogObject(kind: .view, name: "v")))
        }
    }

    @Test func aLongNewNameIsRefusedAndNotCutShort() throws {
        let table = CatalogObject(kind: .foreignTable, schema: "shop", name: "Far")
        #expect(try driver.statement(renaming: table, to: "near by") == #"ALTER FOREIGN TABLE shop."Far" RENAME TO "near by""#)
        _ = try driver.statement(renaming: table, to: String(repeating: "a", count: 63))
        #expect(throws: DatabaseError.self) { try driver.statement(renaming: table, to: String(repeating: "é", count: 32)) }
    }

    @Test func itSaysWhatItsStatementsCanDo() {
        #expect(driver.capabilities.truncateOptions == [.restartIdentity, .cascade])
        #expect(driver.capabilities.dropOptions == [.cascade])
        #expect(driver.capabilities.hasTransactionalDDL)
    }
}

/// What a query tab may write to disk. Needs no server.
struct PostgresSavableSettingsTests {
    private func saved(_ values: [String: String]) -> [String: String] {
        PostgresDriver().savable(ConnectionSettings(values)).values
    }

    @Test func dropsThePasswordField() {
        #expect(saved(["host": "db", "password": "secret"]) == ["host": "db"])
        #expect(saved(["ssh-host": "jump", "ssh-password": "a", "ssh-passphrase": "b"]) == ["ssh-host": "jump"])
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
/// What a description says apart from the database's own words, in an order
/// that does not depend on how it came to be.
private struct Shape: Equatable {
    var description: TableDescription

    init(_ table: TableDescription) {
        description = table
        description.primaryKey?.definition = nil
        for place in table.uniqueConstraints.indices { description.uniqueConstraints[place].definition = nil }
        for place in table.checks.indices { description.checks[place].definition = nil }
        for place in table.foreignKeys.indices { description.foreignKeys[place].definition = nil }
        // A key's index is told by the key.
        description.indexes = table.indexes.filter { $0.constraint == nil }.map { index in
            var index = index
            index.definition = nil
            return index
        }
        // A trigger's function is read with it, whether or not the draft wrote it.
        for place in table.triggers.indices {
            description.triggers[place].functionDefinition = nil
            description.triggers[place].functionUsers = []
        }
        description.uniqueConstraints.sort { $0.name < $1.name }
        description.checks.sort { $0.name < $1.name }
        description.foreignKeys.sort { $0.name < $1.name }
        description.indexes.sort { $0.name < $1.name }
    }

    /// What a draft asks for.
    init(_ draft: TableDraft) {
        self.init(
            TableDescription(
                columns: draft.columns.map(\.value), primaryKey: draft.primaryKey?.value,
                uniqueConstraints: draft.uniqueConstraints.map(\.value), checks: draft.checks.map(\.value),
                foreignKeys: draft.foreignKeys.map(\.value), indexes: draft.indexes.map(\.value),
                triggers: draft.triggers.map(\.value), comment: draft.comment, options: draft.options))
    }
}

/// When a catalog read is tried again.
@Suite struct ReadingAgainTests {
    private func read(failing times: Int, code: String?, canRead: Bool = true) -> (result: Result<Int, any Error>, reads: Int) {
        var reads = 0
        let result = Result {
            try PostgresConnection.readingAgain(tries: 5, if: { canRead }) {
                reads += 1
                if reads <= times { throw DatabaseError(kind: .query, message: "no", code: code) }
                return reads
            }
        }
        return (result, reads)
    }

    @Test(arguments: ["XX000", "22P03"]) func whatWasDroppedMeanwhileIsReadAgain(code: String) throws {
        #expect(try read(failing: 2, code: code).result.get() == 3)
        let stays = read(failing: .max, code: code)
        #expect(stays.reads == 5)
        #expect(throws: DatabaseError.self) { try stays.result.get() }
    }

    @Test(arguments: ["57014", "42501", nil]) func otherErrorsAreThrownAtOnce(code: String?) {
        #expect(read(failing: 1, code: code).reads == 1)
    }

    @Test func aFailedTransactionIsNotReadInAgain() {
        #expect(read(failing: 1, code: "XX000", canRead: false).reads == 1)
    }
}

/// Renaming a table on a server.
@Suite(.enabled(if: TestServer.shared != nil))
struct PostgresRenameTests {
    @Test func aTableIsRenamedWhereItIsOrKeepsItsName() async throws {
        let driver = PostgresDriver()
        let connection = try await driver.connect(try #require(TestServer.shared).settings)
        let schema: String? = "rename_here"
        func run(_ sql: String) async throws { _ = try await connection.run(sql, rowLimit: 1) }
        for sql in [
            "drop schema if exists rename_here cascade", "create schema rename_here",
            #"create table rename_here."Old Name" (a int)"#, "create table rename_here.taken (a int)",
        ] { try await run(sql) }
        func isThere(_ name: String) async throws -> Bool {
            try await !connection.describe(CatalogObject(kind: .table, schema: schema, name: name)).columns.isEmpty
        }
        let old = CatalogObject(kind: .table, schema: schema, name: "Old Name")
        try await run(try driver.statement(renaming: old, to: "New \"Name"))
        #expect(try await isThere("New \"Name"))
        let renamed = CatalogObject(kind: .table, schema: schema, name: "New \"Name")
        let taken = try driver.statement(renaming: renamed, to: "taken")
        await #expect(throws: DatabaseError.self) { try await run(taken) }
        #expect(try await isThere("New \"Name"))
        for sql in ["drop schema rename_here cascade"] { try await run(sql) }
        await connection.close()
    }

    /// Functions that share a name are told apart, and what was granted stays.
    @Test func viewsAndRoutinesAreRenamed() async throws {
        let driver = PostgresDriver()
        let connection = try await driver.connect(try #require(TestServer.shared).settings)
        func run(_ sql: String) async throws { _ = try await connection.run(sql, rowLimit: 1) }
        for sql in [
            "drop schema if exists rename_others cascade", "create schema rename_others",
            "create view rename_others.v as select 1 a", "create materialized view rename_others.m as select 1 a",
            #"create function rename_others."Sum"(a int, variadic b text[] default '{}', out c int) language sql as 'select 1'"#,
            #"create function rename_others."Sum"(a text) returns int language sql as 'select 2'"#,
            "create procedure rename_others.p(a int, inout b int) language sql as 'select 1'",
            "grant select on rename_others.v, rename_others.m to public",
            "revoke execute on all routines in schema rename_others from public",
            "grant execute on all routines in schema rename_others to pg_monitor",
        ] { try await run(sql) }
        func nodes() async throws -> [CatalogNode] { try await connection.catalog().first { $0.name == "rename_others" }?.children ?? [] }
        func granted() async throws -> [[String?]] {
            try await connection.run(
                """
                select oid::text, relacl::text from pg_class where relnamespace = 'rename_others'::regnamespace
                union all select oid::text, proacl::text from pg_proc where pronamespace = 'rename_others'::regnamespace order by 1
                """, rowLimit: 10).first?.rows ?? []
        }
        let (before, grants) = (try await nodes(), try await granted())
        #expect(before.count == 5 && grants.count == 5)
        for node in before where node.signature != "a text" {
            let object = try #require(CatalogObject(node, schema: "rename_others"))
            #expect(driver.capabilities.renamableKinds.contains(object.kind))
            #expect(try await connection.script(renaming: object, to: "New \(node.name)") == nil)
            try await run(try driver.statement(renaming: object, to: "New \(node.name)"))
        }
        try await run(
            """
            create type rename_others.mood as enum ('good');
            create function rename_others.walk(n int, m rename_others.mood) returns int language plpgsql as
            $$ begin return case when n > 0 then rename_others.walk(n - 1, m) else 0 end; end $$
            """)
        // The tree has the type with its schema, also where the session would not need it.
        let node = try #require(try await nodes().first { $0.name == "walk" })
        let walk = try #require(CatalogObject(node, schema: "rename_others"))
        #expect(walk.signature == "n integer, m rename_others.mood")
        try await run("set search_path = rename_others")
        await #expect { try await connection.script(renaming: walk, to: "other") } throws: {
            ($0 as? DatabaseError)?.message.contains("its own name") == true
        }
        try await run("reset search_path")
        let gone = CatalogObject(kind: .function, schema: "rename_others", name: "walk", signature: "n integer")
        await #expect { try await connection.script(renaming: gone, to: "other") } throws: {
            ($0 as? DatabaseError)?.message.contains("There is no function") == true
        }
        try await run("drop function rename_others.walk; drop type rename_others.mood")
        let after = Set(try await nodes().map { "\($0.kind) \($0.name)(\($0.signature ?? ""))" })
        #expect(after == Set(before.map { "\($0.kind) \($0.signature == "a text" ? "" : "New ")\($0.name)(\($0.signature ?? ""))" }))
        #expect(try await granted() == grants)
        try await run("drop schema rename_others cascade")
        await connection.close()
    }
}

@Suite struct PostgresOwnNameTests {
    @Test(arguments: [
        ("select walk(n - 1)", true), ("SELECT Walk (1)", true), (#"select "walk"(1)"#, true), ("select here.walk(1)", true),
        (#"select "here" . walk(1)"#, true), ("select walk.n + 1", true), ("select walk /* n */ (1)", true),
        ("select there.walk(1)", false), ("select sidewalk(1), walk_on(1)", false), (#"select "Walk"(1)"#, false), ("select 'walk(1)'", false),
        ("select 1 -- walk(1)", false), ("select id from walk where walk.id = 1", false), ("select walk from t", false),
        ("insert into walk (n) values (1)", false), ("INSERT INTO here.walk (n) select 1", false), ("with walk (n) as (select 1) select n from walk", false),
        ("with a as (select 1), walk (n) as materialized ((select 1)) select 1", false), ("create temp table walk (n int)", false),
        ("create index on walk (n)", false), ("select * from t as walk (n)", false),
        ("insert into walk (n) select walk(1)", true), ("select * from walk(1) as (n int)", true), ("select * from t join walk(1) on true", true),
        ("select walk(1) as n", true), ("with walk (n) as (select walk(1)) select 1", true), ("select into_walk, walk(1)", true),
    ]) func aCallOfItselfIsFound(_ code: String, _ isUsed: Bool) {
        #expect(PostgresConnection.uses(code, routine: "walk", schema: "here", arguments: ["n"]) == isUsed)
    }

    @Test func aNameWithCapitalsNeedsItsQuotes() {
        #expect(PostgresConnection.uses(#"select "My ""Sum"(1)"#, routine: "My \"Sum", schema: "s", arguments: []))
        #expect(!PostgresConnection.uses("select sum(1)", routine: "Sum", schema: "s", arguments: []))
    }
}

/// Making and dropping databases on a server.
@Suite(.enabled(if: TestServer.shared != nil))
struct PostgresDatabaseTests {
    @Test func aDatabaseIsMadeUnderItsExactNameAndDropped() async throws {
        let driver = PostgresDriver()
        let settings = try #require(TestServer.shared).settings
        #expect(throws: DatabaseError.self) { try driver.statement(creatingDatabase: String(repeating: "é", count: 32), options: [:]) }
        let connection = try await driver.connect(settings)
        for name in ["made_here", "Made \"Here`; x", "select"] {
            _ = try await connection.run(try driver.statement(creatingDatabase: name, options: [:]), rowLimit: 1)
            #expect(try await connection.databases().contains(name))
            // Taken.
            await #expect(throws: DatabaseError.self) {
                try await connection.run(try driver.statement(creatingDatabase: name, options: [:]), rowLimit: 1)
            }
            _ = try await connection.run(driver.statement(droppingDatabase: name), rowLimit: 1)
            #expect(try await !connection.databases().contains(name))
        }
        await connection.close()
    }
    @Test func aDatabaseTakesItsOptions() async throws {
        let driver = PostgresDriver()
        let connection = try await driver.connect(try #require(TestServer.shared).settings)
        let choices = try await connection.databaseChoices()
        #expect(Set(choices.keys) == Set(try #require(driver.capabilities.databaseOptions).map(\.id)))
        func names(_ id: String) -> [String] { choices[id, default: []].map(\.name) }
        #expect(names("template").prefix(2) == ["template0", "template1"])
        #expect(names("encoding").contains("UTF8") && names("encoding").contains("LATIN1"))
        #expect(names("locale").contains("C"))
        #expect(!names("owner").isEmpty && !names("owner").contains { $0.hasPrefix("pg_") })
        // A locale brings the encoding the server wants with it.
        let latin = choices["locale"]?.first { $0.sets["encoding"] == "LATIN1" }

        func run(_ sql: String) async throws -> [[String?]] { try await connection.run(sql, rowLimit: 9).first?.rows ?? [] }
        _ = try await run("drop database if exists with_options")
        _ = try? await run(#"create role "Odd Owner""#)
        let options = ["owner": "Odd Owner", "encoding": "LATIN1", "locale": latin?.name ?? "C"]
        _ = try await run(try driver.statement(creatingDatabase: "with_options", options: options))
        let made = try await run(
            """
            select pg_get_userbyid(datdba), pg_encoding_to_char(encoding), datcollate, datctype
            from pg_database where datname = 'with_options'
            """)
        #expect(made == [["Odd Owner", "LATIN1", options["locale"], options["locale"]]])
        _ = try await run(driver.statement(droppingDatabase: "with_options"))
        _ = try await run(#"drop role "Odd Owner""#)
        #expect(
            try driver.statement(creatingDatabase: "a", options: ["template": "app", "owner": "me"])
                == "CREATE DATABASE a OWNER me TEMPLATE app")
        await connection.close()
    }
    /// What tells whether another database is worth trying.
    @Test func aMissingDatabaseIsToldFromOtherFailures() async throws {
        let driver = PostgresDriver()
        let good = try #require(TestServer.shared).settings
        func refusal(_ changes: [String: String]) async -> DatabaseError? {
            var settings = good
            for (field, value) in changes { settings[field] = value }
            return await #expect(throws: DatabaseError.self) { _ = try await driver.connect(settings) }
        }
        #expect(await refusal(["dbname": "not_here"])?.refusesOnlyDatabase == true)
        // Named like the database, which the server's answer then quotes too.
        #expect(await refusal(["dbname": "postgres", "user": "not_here"])?.refusesOnlyDatabase == false)
        #expect(await refusal(["dbname": "not_here", "user": "not_here"])?.refusesOnlyDatabase == false)
        #expect(await refusal(["host": "127.0.0.1", "port": "1"])?.refusesOnlyDatabase == false)
    }
}

/// Table sizes and plans, on a connection held to looking. Each test has a
/// schema of its own.
@Suite(.enabled(if: TestServer.shared != nil, "no PostgreSQL server: it is not installed, or aPostgresServerStarts says why"))
struct PostgresPlanTests {
    private let driver = PostgresDriver()
    private let secret = "ann@example.com"

    /// The server gives the inner side of a loop, and what is inside that,
    /// the cost of one run.
    @Test func theInnerSideOfALoopSaysHowOftenItRuns() throws {
        func plan(inner: String) throws -> QueryPlan.Step {
            let json = """
                [{"Plan": {"Node Type": "Nested Loop", "Total Cost": 10500, "Plan Rows": 1200, "Plans": [
                  {"Node Type": "Seq Scan", "Parent Relationship": "Outer", "Total Cost": 22, "Plan Rows": 1200},
                  {"Node Type": "\(inner)", "Parent Relationship": "Inner", "Total Cost": 8.44, "Plan Rows": 1, "Plans": [
                    {"Node Type": "Index Scan", "Parent Relationship": "Outer", "Total Cost": 4, "Plan Rows": 3},
                    {"Node Type": "Index Scan", "Parent Relationship": "Inner", "Total Cost": 1, "Plan Rows": 1}]}]}}]
                """
            return try #require(PostgresPlan.steps(fromJSON: json).first)
        }
        let loop = try plan(inner: "Nested Loop")
        #expect(loop.timesRun == nil)
        #expect(loop.steps[0].timesRun == nil)
        #expect(loop.steps[1].timesRun == 1200)
        #expect(loop.steps[1].steps.map(\.timesRun) == [1200, 3600])
        // One that keeps its rows runs once, however often it is read.
        let kept = try plan(inner: "Materialize")
        #expect(kept.steps[1].timesRun == nil)
        #expect(kept.steps[1].steps.map(\.timesRun) == [nil, nil])
        // Inside a loop's inner side, a hash and an uncorrelated subquery are made once.
        let lateral = try #require(PostgresPlan.steps(fromJSON: """
            [{"Plan": {"Node Type": "Nested Loop", "Plans": [
              {"Node Type": "Seq Scan", "Parent Relationship": "Outer", "Plan Rows": 400},
              {"Node Type": "Hash Join", "Parent Relationship": "Inner", "Plans": [
                {"Node Type": "Result", "Parent Relationship": "InitPlan", "Plan Rows": 1},
                {"Node Type": "Index Scan", "Parent Relationship": "Outer", "Plan Rows": 5},
                {"Node Type": "Hash", "Parent Relationship": "Inner", "Plan Rows": 9, "Plans": [
                  {"Node Type": "Seq Scan", "Parent Relationship": "Outer", "Plan Rows": 9}]}]}]}}]
            """).first)
        #expect(lateral.steps[1].timesRun == 400)
        #expect(lateral.steps[1].steps.map(\.timesRun) == [nil, 400, nil])
        #expect(lateral.steps[1].steps[2].steps[0].timesRun == nil)
        // Only a loop runs its inner side again.
        let hash = try #require(PostgresPlan.steps(fromJSON: """
            [{"Plan": {"Node Type": "Hash Join", "Plans": [
              {"Node Type": "Seq Scan", "Parent Relationship": "Outer", "Plan Rows": 500},
              {"Node Type": "Hash", "Parent Relationship": "Inner", "Plan Rows": 9}]}}]
            """).first)
        #expect(hash.steps.map(\.timesRun) == [nil, nil])
    }

    private func steps(_ json: String) throws -> [QueryPlan.Step] { all(try PostgresPlan.steps(fromJSON: "[{\"Plan\": \(json)}]")) }

    /// Steps inside a limit say what they would cost if run to their end.
    @Test func ownCostsAddUpToThePlansUnderALimit() throws {
        let steps = try steps("""
            {"Node Type": "Limit", "Total Cost": 10, "Plan Rows": 3, "Plans": [
              {"Node Type": "Hash Join", "Parent Relationship": "Outer", "Total Cost": 1000, "Plan Rows": 5000, "Plans": [
                {"Node Type": "Seq Scan", "Parent Relationship": "Outer", "Total Cost": 600, "Plan Rows": 5000},
                {"Node Type": "Hash", "Parent Relationship": "Inner", "Total Cost": 100, "Plan Rows": 10}]}]}
            """)
        #expect(steps.map { (($0.ownCost ?? -1) * 1000).rounded() / 1000 } == [0, 3, 6, 1])
    }

    /// A loop's later runs cost less than its first: the outer side keeps its cost.
    @Test func aLoopsInnerSideGivesWayFirst() throws {
        let steps = try steps("""
            {"Node Type": "Nested Loop", "Total Cost": 1000, "Plan Rows": 100, "Plans": [
              {"Node Type": "Seq Scan", "Parent Relationship": "Outer", "Total Cost": 400, "Plan Rows": 100},
              {"Node Type": "Index Scan", "Parent Relationship": "Inner", "Total Cost": 8, "Plan Rows": 2}]}
            """)
        #expect(steps.map(\.ownCost) == [0, 400, 600])
        #expect(steps.map(\.totalRows) == [100, 100, 200])
    }

    @Test func aSubqueryCountsForEachRowItIsRunFor() throws {
        func plan(_ more: String, name: String = "SubPlan 1", cost: Double = 5010) throws -> [QueryPlan.Step] {
            try steps("""
                {"Node Type": "Seq Scan", "Total Cost": \(cost), "Plan Rows": 30, \(more), "Plans": [
                  {"Node Type": "Aggregate", "Parent Relationship": "SubPlan", "Subplan Name": "\(name)", "Total Cost": 50, "Plan Rows": 1}]}
                """)
        }
        // For each row given.
        let output = try plan(#""Output": ["id", "(SubPlan 1)"]"#, cost: 1510)
        #expect(output[1].timesRun == 30 && output.map(\.ownCost) == [10, 1500])
        // A filter also runs it for the rows it turns down.
        let filter = try plan(#""Filter": "((SubPlan 1) > 5)""#)
        #expect(filter[1].timesRun == 100 && filter.map(\.ownCost) == [10, 5000])
        // One kept in a hash is run once.
        let hashed = try plan(#""Filter": "(NOT (ANY (id = (hashed SubPlan 1).col1)))""#, cost: 60)
        #expect(hashed[1].timesRun == nil && hashed.map(\.ownCost) == [10, 50])
        #expect(try plan(#""Filter": "(hashed SubPlan 10)""#, cost: 1510)[1].timesRun == 30)
    }

    /// A hash that takes a value from the loop's row is filled for each of them.
    @Test func aHashIsFilledAgainForTheLoopItTakesAValueFrom() throws {
        func times(_ filter: String) throws -> [Double?] {
            try steps("""
                {"Node Type": "Nested Loop", "Plan Rows": 40, "Plans": [
                  {"Node Type": "Seq Scan", "Alias": "Far", "Parent Relationship": "Outer", "Plan Rows": 40},
                  {"Node Type": "Nested Loop", "Parent Relationship": "Inner", "Plan Rows": 5, "Plans": [
                    {"Node Type": "Seq Scan", "Alias": "near", "Parent Relationship": "Outer", "Plan Rows": 5},
                    {"Node Type": "Hash Join", "Parent Relationship": "Inner", "Plan Rows": 1, "Plans": [
                      {"Node Type": "Seq Scan", "Alias": "x", "Parent Relationship": "Outer", "Plan Rows": 1},
                      {"Node Type": "Hash", "Parent Relationship": "Inner", "Plan Rows": 9, "Plans": [
                        {"Node Type": "Seq Scan", "Alias": "own", "Parent Relationship": "Outer", "Plan Rows": 9, "Filter": "\(filter)"}]}]}]}]}
                """).suffix(2).map(\.timesRun)
        }
        #expect(try times("(own.a = near.a)") == [200, 200])
        #expect(try times(#"(own.a = \"Far\".a)"#) == [40, 40])
        #expect(try times("(own.a > 5)") == [nil, nil])
        #expect(try times("(own.a = 'near.a')") == [nil, nil])
    }

    /// As PostgreSQL 19 names them.
    @Test func aSubqueryCanHaveAName() throws {
        let steps = try steps("""
            {"Node Type": "Seq Scan", "Alias": "a", "Plan Rows": 30, "Output": ["(SubPlan expr_2)", "(SubPlan expr_20)"], "Plans": [
              {"Node Type": "Hash Join", "Parent Relationship": "SubPlan", "Subplan Name": "SubPlan expr_2", "Plan Rows": 1, "Plans": [
                {"Node Type": "Index Scan", "Alias": "b", "Parent Relationship": "InitPlan", "Subplan Name": "InitPlan expr_1", "Plan Rows": 1,
                 "Index Cond": "(b.c = a.c)"},
                {"Node Type": "Seq Scan", "Alias": "d", "Parent Relationship": "Outer", "Plan Rows": 1},
                {"Node Type": "Hash", "Parent Relationship": "Inner", "Plan Rows": 1, "Plans": [
                  {"Node Type": "Seq Scan", "Alias": "e", "Parent Relationship": "Outer", "Plan Rows": 1, "Filter": "(e.k = (InitPlan expr_1).col1)"}]}]}]}
            """)
        #expect(steps.map(\.timesRun) == [nil, 30, 30, 30, 30, 30])
    }

    @Test func aSubquerysOwnResultIsMadeForEachRowItReads() throws {
        let steps = try steps("""
            {"Node Type": "Seq Scan", "Alias": "a", "Plan Rows": 30, "Output": ["(SubPlan 2)"], "Plans": [
              {"Node Type": "Result", "Parent Relationship": "SubPlan", "Subplan Name": "SubPlan 2", "Plan Rows": 1, "Plans": [
                {"Node Type": "Index Scan", "Alias": "b", "Parent Relationship": "InitPlan", "Plan Rows": 1, "Index Cond": "(b.c = a.c)"},
                {"Node Type": "Index Scan", "Alias": "d", "Parent Relationship": "InitPlan", "Plan Rows": 1, "Index Cond": "(d.c = 1)"}]}]}
            """)
        #expect(steps.map(\.timesRun) == [nil, 30, 30, nil])
    }

    /// The rows below a gather are those of one process, and its own are those of all.
    @Test func rowsBelowAGatherArePerProcess() throws {
        func plan(_ singleCopy: Bool) throws -> [Bool] {
            try steps("""
                {"Node Type": "Sort", "Plans": [{"Node Type": "Gather Merge", "Single Copy": \(singleCopy), "Parent Relationship": "Outer", "Plans": [
                  {"Node Type": "Hash Join", "Parent Relationship": "Outer", "Plans": [
                    {"Node Type": "Seq Scan", "Parent Relationship": "Outer"},
                    {"Node Type": "Result", "Parent Relationship": "InitPlan"}]}]}]}
                """).map(\.isPerProcess)
        }
        #expect(try plan(false) == [false, false, true, true, false])
        #expect(try plan(true) == [false, false, false, false, false])
    }

    @Test func aConditionOnOneColumnIsUnderstood() {
        func column(_ filter: String) -> String? { PostgresPlan.column(in: filter).map { "\($0.name) \($0.as)" } }
        #expect(column("(o.customer_id = 31380)") == "customer_id itself")
        #expect(column(#"("Order"."customer ""Id""" = $1)"#) == #"customer "Id" itself"#)
        #expect(column("((o.status)::text = 'it''s) AND (x'::text)") == "status text")
        #expect(column("((o.at >= '2026-01-01 00:00:00-06'::timestamp with time zone) AND (o.at < '2026-02-01'::date))") == "at itself")
        #expect(column(#"(o.size = 'big'::shop."Size")"#) == "size itself" && column("(o.at > '2026-01-01 00:00:00'::timestamp(3) without time zone)") == "at itself")
        for other in [
            "(o.a = o.b)", "(lower(o.a) = 'x'::text)", "((o.a = 1) AND (o.b = 2))", "((o.a = 1) OR (o.a = 2))", "(o.a <> 1)",
            "((o.a)::numeric = 1.5)", "(o.a ~~ 'x%'::text)", "(o.a = (InitPlan 1).col1)", "((o.a = 1) AND (o.a = o.b))", "(o.a IS NULL)",
            #"(o.a > 't9'::text COLLATE "C")"#, #"((o.a)::text = 'x'::text COLLATE "de_DE")"#, "(o.a > $1)", "((o.a >= $1) AND (o.a < $2))",
        ] { #expect(column(other) == nil, "\(other)") }
    }

    /// The planner divides the rows of a parallel scan by 2.4 for two workers, and not those of a scan that each process makes whole.
    @Test func aScansRowsAreCountedForAllProcesses() throws {
        func kept(workers: Int, isParallel: Bool) throws -> Double? {
            try steps("""
                {"Node Type": "Gather", "Workers Planned": \(workers), "Plans": [
                  {"Node Type": "Seq Scan", "Parent Relationship": "Outer", "Parallel Aware": \(isParallel), "Relation Name": "big",
                   "Plan Rows": 3870, "Filter": "(big.low = 7)"}]}
                """)[1].conditions.first?.rowsKept
        }
        #expect(abs(try #require(try kept(workers: 2, isParallel: true)) - 9288) < 0.01)
        #expect(try kept(workers: 4, isParallel: true) == 15480)
        #expect(try kept(workers: 2, isParallel: false) == 3870)
    }

    @Test func onlyNumbersAndDatesHaveNoCollation() {
        for filter in ["(o.a = 5)", "((o.at >= '2026-01-01 00:00:00-06'::timestamp with time zone) AND (o.at < '2026-02-01'::date))"] {
            #expect(PostgresPlan.comparesNoText(filter), "\(filter)")
        }
        for filter in ["((o.a)::text = 'x'::text)", "(o.a = 'x'::bpchar)", "(o.a = $1)", "((o.a > 'a'::text) AND (o.a < 'b'::text))"] {
            #expect(!PostgresPlan.comparesNoText(filter), "\(filter)")
        }
        #expect(PostgresPlan.names(in: #"select Big."Na""me", 'orders' from Shop.Big -- users"#) == ["select", "big", "Na\"me", "from", "shop"])
    }

    @Test func aScanThatStopsEarlyGetsNoAdvice() async throws {
        try await looking(in: "plan_stops", ofDatabase: "plan_stops", """
            create table big (id int, kind int); create table small (id int);
            insert into big select n, n % 25 from generate_series(1, 100000) n;
            insert into small select generate_series(1, 10);
            create table archive as select * from big;
            analyze big; analyze small; analyze archive;
            """) { (_, looker) async throws in
            func count(_ sql: String) async throws -> Int { await looker.advice(on: try await looker.plan(sql, values: [])).count }
            #expect(try await count("select * from big where kind = 3") == 1)
            #expect(try await count("select * from big where kind = 3 order by id limit 10") == 1)
            #expect(try await count("select count(*) from big where kind = 3 limit 10") == 1)
            let both = "select * from big where kind = 3 union all select * from archive where kind = 3"
            #expect(try await count(both) == 2)
            #expect(try await count("with x as materialized (select id, count(*) n from big where kind = 3 group by id) select * from x limit 10") == 1)
            for sql in [
                both + " limit 10", "with x as materialized (select * from big where kind = 3) select * from x limit 10",
                "with x as materialized (select * from big where kind = 3) select exists (select 1 from x)",
                "select * from big where kind = 3 limit 10", "select * from small where exists (select 1 from big where kind = 3)",
                "select * from small s where exists (select 1 from big b where b.kind = 3 and b.id > s.id)",
            ] { #expect(try await count(sql) == 0, "\(sql)") }
        }
    }

    /// What reads it may be read by something else in turn, and one of its readers is enough.
    @Test func aScanInAWithQueryGetsAdviceWhereItRunsToItsEnd() async throws {
        try await looking(in: "plan_with", ofDatabase: "plan_with", """
            create table big (id int, kind int); create table small (id int);
            insert into big select n, n % 25 from generate_series(1, 100000) n;
            insert into small select generate_series(1, 1000);
            create table mid as select generate_series(1, 20000) id;
            analyze big; analyze small; analyze mid;
            """) { (writer, looker) async throws in
            func count(_ sql: String) async throws -> Int { await looker.advice(on: try await looker.plan(sql, values: [])).count }
            let x = "with x as materialized (select * from big where kind = 3)"
            let hashed = "select m.id from mid m join big b on b.id = m.id where b.kind = 3"
            for sql in [
                "\(x) select count(*) from x a join x b using (id)", "\(x) select * from x", "\(x) select * from x order by id limit 10",
                "\(x) select (select count(*) from x), exists (select 1 from x)",
                "\(x), y as materialized (select * from x where id > 5) select count(*) from y",
                "with x as materialized (select from big where kind = 3) select count(*) from x",
                "with x as materialized (select id, count(*) from big where kind = 3 group by id) select exists (select 1 from x)",
                "with x as materialized (select id from small union all \(hashed)) select count(*) from x",
                // Worked out where a step uses it, which is not where the plan lists it.
                "with x as materialized (select (select count(*) from big where kind = 3) as n union all select 5::bigint) select * from x limit 1",
                "\(x) select (select count(*) from x), (select max(id) from x), 1",
                "with x as materialized (select id from small where id > (select avg(id) from big where kind = 3)) select count(*) from x",
                "select id from small where id > (select avg(id) from big where kind = 3) limit 10",
                "select id from small limit (select count(*) from big where kind = 3)",
                "with x as materialized (select id from small where (select count(*) from big where kind = 3) > 5) select * from x",
                "with gone as (delete from big where kind = 3) select 1",
                "with gone as (delete from big where kind = 3 returning id) select * from gone limit 1",
                "with moved as (update big set id = 0 where kind = 3 returning id) select exists (select 1 from moved)",
                "with x as materialized (select s.id from small s join big b on b.id = s.id where b.kind = 3) select count(*) from x",
            ] {
                #expect(try await count(sql) == 1, "\(sql)")
                // And the server does read the table then.
                let ran = try await writer.run("begin; explain (analyze, costs off, timing off) \(sql); rollback", rowLimit: 200)
                let lines = ran.flatMap(\.rows).compactMap { $0.first ?? nil }
                let scan = try #require(lines.first { $0.contains("Seq Scan on big") }, "\(sql)")
                #expect(!scan.contains("never executed"), "\(sql)")
            }
            for sql in [
                "\(x), y as materialized (select * from x where id > 5) select * from y limit 1",
                "\(x) select * from (select * from x limit 1) a, (select * from x limit 2) b",
                // The name is another query's where it is read to its end.
                "\(x) select (select id from x limit 1), (with x as materialized (select * from small) select count(*) from x)",
                // The join's hash or the sort would take all of it, but never starts.
                "with x as materialized (\(hashed)) select id from small union all select id from x limit 1",
                "with x as materialized (select id from small union all \(hashed)) select * from x limit 1",
                "\(x), y as materialized (select id from small union all (select id from x order by kind, id limit 5)) select * from y limit 1",
                "with recursive r as (select id from small union all select r.id from r join big b on b.id = r.id where b.kind = 3) select * from r limit 1",
                // What uses the subquery may never do so, as the scan of `big` is never run in most of these.
                "\(x) select id from small where id > 0 or id = (select max(id) from x)",
                "\(x) select id from small where id > 0 or id in (select id from x)",
                "\(x) select id from small where id < 0 and id > (select avg(id) from x)",
                "\(x) select (select max(id) from x) from small where id < 0",
                "\(x) select coalesce(1, (select max(id) from x))",
                "\(x) select (select max(id) from x) where now() < '2000-01-01'",
                // A condition that is checked once, before anything is read.
                "\(x) select * from x where now() < '2000-01-01'",
                "\(x) select * from (select (select max(id) from x) m offset 0) a where now() < '2000-01-01'",
                "with x as materialized (select * from big where kind = 3 and now() < '2000-01-01') select * from x",
                "with gone as (delete from big where kind = 3 and now() < '2000-01-01') select 1",
                "\(x) select id from small union all select (select max(id) from x) limit 1",
                "\(x) select case when s.id = -1 then (select max(id) from x) end from small s",
                "\(x) select case when s.id = -1 then (select max(x.id) from x where x.id > s.id) end from small s",
                "\(x) select coalesce(s.id, (select max(id) from x)) from small s",
                "with x as materialized (select id::bigint from small union all select (select count(*) from big where kind = 3)) select * from x limit 1",
            ] { #expect(try await count(sql) == 0, "\(sql)") }
        }
    }

    /// Version 19 numbers the second `WITH` query of a name, and its scans still have the name as it was written.
    @Test func aWithQuerysReadersAreFoundByTheNamesOfVersion19() throws {
        let cost = #""Startup Cost": 0, "Total Cost": 100, "Plan Rows": 100, "Plan Width": 4"#
        func query(_ name: String, _ table: String) -> String {
            #"{"Node Type": "Seq Scan", "Parent Relationship": "InitPlan", "Subplan Name": "CTE \#(name)", "Relation Name": "\#(table)", \#(cost), "Filter": "(\#(table).kind = 3)"}"#
        }
        func read(_ name: String) -> String { #"{"Node Type": "CTE Scan", "Parent Relationship": "Outer", "CTE Name": "\#(name)", "Alias": "\#(name)", \#(cost)}"# }
        func sort(_ relationship: String, _ inside: String...) -> String {
            #"{"Node Type": "Sort", "Parent Relationship": "\#(relationship)", "Startup Cost": 100, "Total Cost": 100, "Plan Rows": 100, "Plan Width": 4, "Plans": [\#(inside.joined(separator: ", "))]}"#
        }
        func advised(_ plan: String) throws -> Set<String> { Set(try steps(plan).filter { !$0.conditions.isEmpty }.compactMap(\.table)) }
        // Each nested in the other's query, the inner one read to its end: it is not known which of the two that is.
        for inner in ["x", "x_1"] {
            let plan = sort("", query("x", "outer"), sort("Outer", query(inner, "inner"), read("x")))
            #expect(try advised(plan) == (inner == "x" ? ["inner"] : []), "\(inner)")
        }
        // Beside each other, each is only seen where it is.
        let beside = #"{"Node Type": "Append", "Startup Cost": 0, "Total Cost": 200, "Plan Rows": 200, "Plan Width": 4, "Plans": [\#(sort("Member", query("x", "first"), read("x"))), \#(sort("Member", query("x_1", "second"), read("x")))]}"#
        #expect(try advised(beside) == ["first", "second"])
        // Two that are named so in the statement, and one that is read before another of its name is there.
        #expect(try advised(sort("", query("x", "one"), query("x_1", "two"), read("x"))) == ["one"])
        // A name that has a number itself: these are an `x` and an `x_1`, with another `x` elsewhere.
        let both = sort("", query("x", "first"), sort("Outer", query("x_1", "x"), query("x_1_1", "x_1"), read("x_1")))
        #expect(try advised(both) == [])
        #expect(try advised(sort("", query("x_1", "one"), read("x_1"))) == ["one"])
        let z = sort("InitPlan", read("y")).replacingOccurrences(of: #""InitPlan""#, with: #""InitPlan", "Subplan Name": "CTE z""#)
        #expect(try advised(sort("", query("y", "one"), sort("Outer", z, query("y", "two"), read("z")))) == ["one"])
    }

    /// Before version 17 a subquery's value is written as a parameter of the statement is, so it is not clear which one a step has.
    @Test(arguments: [("InitPlan 2", "(InitPlan 2).col1", true), ("InitPlan 2", "((InitPlan 2).col1 + 1)", false), ("InitPlan 2 (returns $1)", "$1", false)])
    func aSubqueryThatReadsAWithQueryRunsWhereItsValueIsAllThatIsAskedFor(name: String, output: String, isAdvised: Bool) throws {
        let cost = #""Startup Cost": 0, "Total Cost": 100, "Plan Rows": 100, "Plan Width": 4"#
        let all = try steps(#"""
            {"Node Type": "Result", "Startup Cost": 200, "Total Cost": 200, "Plan Rows": 1, "Plan Width": 4, "Output": ["\#(output)"], "Plans": [
              {"Node Type": "Seq Scan", "Parent Relationship": "InitPlan", "Subplan Name": "CTE x", "Relation Name": "big", \#(cost), "Filter": "(big.kind = 3)"},
              {"Node Type": "Aggregate", "Strategy": "Plain", "Parent Relationship": "InitPlan", "Subplan Name": "\#(name)", "Startup Cost": 100,
               "Total Cost": 100, "Plan Rows": 1, "Plan Width": 4, "Output": ["max(x.id)"], "Plans": [
                {"Node Type": "CTE Scan", "Parent Relationship": "Outer", "CTE Name": "x", "Alias": "x", \#(cost)}]}]}
            """#)
        #expect((try #require(all.first { $0.table == "big" }).conditions.isEmpty) != isAdvised)
    }

    /// A hash takes all rows of its side before the join gives one; the other side stops with the join.
    @Test func theHashedSideOfAJoinInAWithQueryIsReadToItsEnd() throws {
        func scan(under side: String) throws -> QueryPlan.Step.Condition? {
            let scan = """
                {"Node Type": "Seq Scan", "Parent Relationship": "Outer", "Relation Name": "big", "Startup Cost": 0, "Total Cost": 100,
                 "Plan Rows": 100, "Plan Width": 4, "Filter": "(big.kind = 3)"}
                """
            let other = scan.replacingOccurrences(of: "big", with: "small").replacingOccurrences(of: #""Filter": "(small.kind = 3)""#, with: #""Alias": "s""#)
            let (outer, hashed) = side == "hash" ? (other, scan) : (scan, other)
            let all = try steps("""
                {"Node Type": "Limit", "Startup Cost": 210, "Total Cost": 211, "Plan Rows": 1, "Plan Width": 4, "Plans": [
                  {"Node Type": "Hash Join", "Parent Relationship": "InitPlan", "Subplan Name": "CTE x", "Startup Cost": 100, "Total Cost": 210,
                   "Plan Rows": 100, "Plan Width": 4, "Plans": [\(outer),
                    {"Node Type": "Hash", "Parent Relationship": "Inner", "Startup Cost": 100, "Total Cost": 100, "Plan Rows": 100, "Plan Width": 4,
                     "Plans": [\(hashed)]}]},
                  {"Node Type": "CTE Scan", "Parent Relationship": "Outer", "CTE Name": "x", "Alias": "x", "Startup Cost": 0, "Total Cost": 100,
                   "Plan Rows": 100, "Plan Width": 4}]}
                """)
            return try #require(all.first { $0.table == "big" }).conditions.first
        }
        #expect(try scan(under: "hash") != nil)
        #expect(try scan(under: "join") == nil)
    }

    @Test func anIndexIsOnlyForValuesThatFit() async throws {
        try await looking(in: "plan_fits", ofDatabase: "plan_fits", """
            create table big (id int, doc jsonb, body text, name text, code varchar(20), wide varchar(2000));
            insert into big select n, '{}', repeat(md5(n::text), 10), 'n' || n, 'c' || n, 'w' || n from generate_series(1, 20000) n;
            analyze big;
            """) { (writer, looker) async throws in
            func advice(_ sql: String) async throws -> PlanAdvice? {
                await looker.advice(on: try await looker.plan("select * from big where \(sql)", values: [])).values.first
            }
            #expect(try await advice("doc = '{\"a\": 1}'") == nil)
            #expect(try await advice("body = 'x'") == nil)
            #expect(try await advice("code = 'c7'")?.reason.contains("2,700") == false)
            #expect(try await advice("wide = 'w7'")?.reason.contains("2,700") == true)
            let name = try #require(try await advice("name = 'n7'"))
            #expect(name.reason.contains("2,700"))
            // As the note says.
            _ = try await writer.run(try #require(name.sql), rowLimit: 1)
            await #expect(throws: DatabaseError.self) {
                try await writer.run("insert into big (name) select string_agg(md5(n::text), '') from generate_series(1, 1000) n", rowLimit: 1)
            }
        }
    }

    @Test func aComparedCountIsUnderstood() {
        func tests(_ text: String) -> [QueryPlan.Step.CountTest?] { PostgresPlan.countTests(of: "SubPlan 1", in: text) }
        #expect(tests("((c.n > 5) AND ((SubPlan 1) > 0))") == [.isAny])
        #expect(tests("(((SubPlan 1) <= 0) OR ('1'::bigint <= (SubPlan 1)))") == [.isNone, .isAny])
        #expect(tests("((SubPlan 10) > 0)").isEmpty)
        for other in ["((SubPlan 1) > 10)", "((SubPlan 1) > c.n)", "(((SubPlan 1) + 1) > 0)", "(SubPlan 1)", "((SubPlan 1) = 1)"] {
            #expect(tests(other) == [nil], "\(other)")
        }
    }

    /// What the advice says of a count is held against what the server does.
    @Test func adviceOnACountDoesNotSayItRunsMoreThanItDoes() async throws {
        try await looking(in: "plan_loops", ofDatabase: "plan_loops", """
            create table customers (id int primary key, grp int, n int, email text); create table grps (id int primary key, name text);
            create table members (id int primary key, g int, customer int); create table items (id int primary key, customer int);
            insert into customers select n, n % 2, n % 10, 'u' || n from generate_series(1, 2000) n;
            insert into grps select n, 'g' || n from generate_series(0, 9) n;
            insert into members select n, n % 10, n from generate_series(1, 2000) n;
            insert into items select n, n % 1500 from generate_series(1, 20000) n;
            create index on customers (grp, email); create index on members (g); create index on items (customer);
            create table orders (id int primary key, customer int, status text); create index on orders (customer);
            insert into orders select n, n % 2000, case when n % 5000 = 0 then 'failed' else 'done' end from generate_series(1, 20000) n;
            create table parts (id int, email text) partition by hash (id);
            do $$ begin for n in 0..199 loop execute format('create table parts_%s partition of parts for values with (modulus 200, remainder %s)', n, n); end loop; end $$;
            insert into parts select id, email from customers;
            analyze;
            """) { (writer, looker) async throws in
            func count(_ of: String) -> String { "(select count(*) from items i where i.customer = \(of)) > 0" }
            /// With the values that its parameters have when it is run.
            func check(_ sql: String, isAdvised: Bool?, parameter: String = "") async throws {
                let plan = try await looker.plan(sql, values: [])
                let said = PlanAdvice.onCounts(in: plan).keys.compactMap { all(plan.steps)[$0].testedCount }.map { ($0.leastRuns, $0.runs) }.max { $0.0 < $1.0 }
                let text = try await writer.run("explain analyze \(sql.replacingOccurrences(of: "$1", with: parameter))", rowLimit: 2000).first?.rows.compactMap { $0.first ?? nil }.joined(separator: "\n") ?? ""
                // The step below the name of a subquery.
                let made = text.matches(of: /SubPlan.*\n.*Aggregate.*loops=([0-9]+)/).compactMap { Double($0.output.1) }.max() ?? 0
                #expect((said?.0 ?? 0) <= made * 1.5 + 50, "\(sql), said \(String(describing: said))\n\(text)")
                if let isAdvised { #expect((said != nil) == isAdvised, "\(sql), made \(made) times\n\(text)") }
            }
            for sql in [
                "select id from customers c where \(count("c.id"))", "select id, \(count("c.id")) has from customers c",
                "select id from customers c where grp = 1 and \(count("c.id"))", "select o.id from grps g join members o on o.g = g.id where \(count("o.customer"))",
                "select id from customers c where \(count("c.id")) order by n limit 10",
            ] { try await check(sql, isAdvised: true) }
            for sql in [
                "select * from customers c where grp = 1 and email = 'u1007' and \(count("c.id"))", "select id, \(count("c.id")) has from customers c where email = 'u7'",
                "select c.id from customers c join members o on o.id = c.id where c.email = 'u7' and \(count("o.id"))",
                "select * from (select * from customers where email = 'u7' limit 1000) c where \(count("c.id"))",
                "select id from customers c where \(count("c.id")) limit 10", "select id, case when email = 'u7' then \(count("c.id")) end from customers c",
                // Never less than 1 row, for each run or partition.
                """
                select c.id, (select max(o.id) from orders o where o.customer = c.id and o.status = 'failed' and \(count("o.id"))) from customers c
                """,
                "select id from parts c where email = 'u7' and \(count("c.id"))",
                "select c.id from parts c join members o on o.id = c.id where c.email = 'u7' and \(count("o.customer"))",
                // Stopped by a row's number.
                "select * from (select id, row_number() over (order by id) rn from customers c where \(count("c.id"))) s where rn <= 10",
                "select * from (select id, \(count("c.id")) has, row_number() over (order by id) rn from customers c) s where rn <= 10",
                // Left at the first match.
                "select id, g.id in (select o.g from members o where o.g = g.id and \(count("o.customer"))) from grps g",
                "select id from grps g where g.id not in (select o.g from members o where o.g >= g.id and \(count("o.customer")))",
                "select g.id from grps g where exists (select 1 from members o where \(count("o.customer + g.id")))",
                "select g.id from grps g where not exists (select 1 from members o where \(count("o.customer + g.id")))",
                // Nothing the server knows.
                "select id from generate_series(1, 5) c(id) where \(count("c.id"))",
                "select id from customers c where \(count("c.id")) and exists (select 1 from grps where id > 50)",
                "with recursive c(id) as (select 1 union all select m.id from c join members m on m.g = c.id + 20 where \(count("m.id"))) select * from c",
            ] { try await check(sql, isAdvised: false) }
            for (sql, parameter) in [
                ("select id from orders c where \(count("c.id")) limit $1", "10"), ("select id from orders c where id > $1 and \(count("c.id"))", "19995"),
                ("select id from orders c where id = any($1) and \(count("c.id"))", "'{1}'::int[]"),
                ("select c.id from orders c join members o on o.id = c.customer where c.id > $1 and \(count("o.id"))", "19995"),
                ("select c.id from (select * from orders limit $1) c where \(count("c.id"))", "5"),
            ] { try await check(sql, isAdvised: false, parameter: parameter) }
            try await check("select id from customers c where grp = $1 and \(count("c.id"))", isAdvised: true, parameter: "1")
            for sql in [
                "select distinct g.name from grps g join members o on o.g = g.id where \(count("o.customer"))",
                "select g.name from grps g where g.id in (select o.g from members o where \(count("o.customer")))",
                "select g.name from grps g where exists (select 1 from members o where o.g = g.id and \(count("o.customer")))",
                "select id from customers c where id in (select customer from members) and \(count("c.id"))",
                "select c.id from customers c left join members o on o.g = c.id where o.id is null and \(count("c.id"))",
                "select * from (select id, n, \(count("c.id")) has from customers c limit 10) s order by n",
                "select id from customers c order by \(count("c.id")) limit 5", "select n, count(*) from customers c group by n having \(count("c.n"))",
                "select c.id, o.id from customers c join members o on o.customer = c.id where \(count("o.id")) order by c.id limit 10",
                "select id from customers c where \(count("c.id")) union select id from members",
            ] { try await check(sql, isAdvised: nil) }
        }
    }

    @Test func aCountOnlyToSeeWhetherThereAreAnyGetsAdvice() async throws {
        try await looking(in: "plan_counts", ofDatabase: "plan_counts", """
            create table customers (id int primary key, n int); create table items (id int primary key, customer int, size int);
            insert into customers select n, n from generate_series(1, 2000) n;
            insert into items select n, n % 1500, n from generate_series(1, 40000) n;
            create index on items (customer);
            analyze customers; analyze items;
            """) { (_, looker) async throws in
            func advice(_ sql: String) async throws -> [PlanAdvice] {
                let plan = try await looker.plan(sql, values: []), found = await looker.advice(on: plan)
                let steps = all(plan.steps)
                #expect(found.keys.allSatisfy { steps[$0].name == "Aggregate" })
                return Array(found.values)
            }
            func count(_ what: String = "count(*)", _ rest: String = "") -> String { "(select \(what) from items i where i.customer = c.id \(rest))" }
            func customers(_ test: String) -> String { "select id from customers c where \(test)" }
            for test in ["\(count()) > 0", "\(count()) >= 1", "\(count()) <> 0", "0 < \(count())", "\(count("count(1)")) > 0", "n > 5 and \(count()) > 0"] {
                let found = try await advice(customers(test))
                #expect(found.count == 1 && found.first?.sql == nil, "\(test)")
                #expect(found.first?.reason.contains("rows of items \(test.hasPrefix("n >") ? "up to" : "about") 2,000 times") == true, "\(test)")
                #expect(found.first?.reason.contains("Use exists (") == true, "\(test)")
            }
            for test in ["\(count()) = 0", "\(count()) < 1", "not \(count()) > 0"] {
                #expect(try await advice(customers(test)).first?.reason.contains("Use not exists (") == true, "\(test)")
            }
            for sql in [
                customers("\(count("count(size)")) > 0"), customers("\(count("count(distinct size)")) > 0"), customers("\(count()) > 5"),
                customers("\(count("count(*) filter (where size > 3)")) > 0"), customers("\(count()) = n"),
                customers("\(count("count(*)", "group by customer")) = 0"), customers("\(count("count(*)", "having count(*) > 2")) > 0"),
                customers("\(count("count(*)", "limit 1")) > 0"), customers("\(count("count(*)", "offset 1")) > 0"),
                customers("(select count(*) from items) > 0"), customers("exists \(count("1"))"), customers("id < 50 and \(count()) > 0"),
                "select id, \(count()) from customers c",
            ] { #expect(try await advice(sql).isEmpty, "\(sql)") }
            // What is cheaper is tested first, and here leaves few rows to count for. With an `or`, that is not known.
            for test in ["n = 7 and \(count()) > 0", "\(count()) > 0 and n = 7", "n > 5 or \(count()) > 0"] {
                #expect(try await advice(customers(test)).isEmpty, "\(test)")
            }
            // How often it runs under a limit, and not how often it could.
            for sql in [customers("\(count()) > 0 limit 10"), "select exists (\(customers("\(count()) > 0")))"] {
                #expect(try await advice(sql).isEmpty, "\(sql)")
            }
            #expect(try await advice(customers("\(count()) > 0 order by n limit 10")).count == 1)
            // A count that is shown as well, which the server copies, and one in a view of it.
            let shown = "select c.id, c.n, \(count()) k from customers c"
            for sql in [
                "select id, k from (\(shown)) s where k > 0", "with s as (\(shown)) select id, k from s where k > 0",
                "select id from (\(shown)) s where k > 0 order by k", "select id, \(count()) from customers c where \(count()) > 0",
            ] {
                let found = try await advice(sql)
                #expect(found.count == 1 && found.first?.reason.contains("Keep the count where it is used") == true, "\(sql)")
            }
            // Here it is not, or is another one.
            for sql in [
                "select id from (\(shown)) s where k > 0", "select id, (select count(*) from items i where i.size = c.id) from customers c where \(count()) > 0",
            ] { #expect(try await advice(sql).contains { $0.reason.hasPrefix("This subquery counts") }, "\(sql)") }
        }
    }

    @Test func anExpressionOnOneColumnIsUnderstood() {
        func wrapped(_ filter: String) -> String? { PostgresPlan.wrappedColumn(in: filter).map { "\($0.name) \($0.wrapper)" } }
        #expect(wrapped("(lower((o.name)::text) = 'x'::text)") == "name lower")
        #expect(wrapped(#"(upper(o."a""B") = 'it''s = (x)'::text)"#) == #"a"B upper"#)
        #expect(wrapped("(lower(name) = $1)") == "name lower")
        #expect(wrapped("(TRIM(BOTH FROM o.name) = 'x'::text)") == "name trim" && wrapped("(btrim((name)::text) = 'x'::text)") == "name trim")
        #expect(wrapped("((o.at)::date = '2026-01-01'::date)") == "at day" && wrapped("(date(o.at) = '2026-01-01'::date)") == "at day")
        #expect(wrapped("((o.n)::numeric = 5.0)") == "n cast" && wrapped("((o.n)::double precision = '5'::double precision)") == "n cast")
        #expect(wrapped("(COALESCE(o.n, 0) = 5)") == "n fallback" && wrapped("(COALESCE(o.name, ''::text) = 'x'::text)") == "name fallback")
        #expect(wrapped("((COALESCE(o.name, ''::character varying))::text = 'x'::text)") == "name fallback")
        #expect(wrapped("(COALESCE(o.n, '0'::bigint) = 5)") == "n fallback" && wrapped("(COALESCE(o.n, '-1'::integer) = 5)") == "n fallback")
        #expect(PostgresPlan.wrappedColumn(in: "(COALESCE((o.n)::text, ''::text) = '05'::text)")?.as == .text)
        func types(_ value: String, as type: String = "text") -> [String] { PostgresPlan.typesOfValue(in: "((o.n)::\(type) = \(value))") }
        #expect(types("'5'::text") == ["int2", "int4", "int8", "bpchar"] && types("'-70000'::text") == ["int4", "int8", "bpchar"])
        #expect(types("'05'::text") == ["bpchar"] && types("'c5 '::text").isEmpty && types("$1").count == 5)
        #expect(types("5.0", as: "numeric") == ["int2", "int4", "int8"] && types("'3000000000'::double precision", as: "double precision") == ["int8"])
        #expect(types("'0a000000-0000-0000-0000-000000000005'::text") == ["uuid", "bpchar"] && types("'0A000000-0000-0000-0000-000000000005'::text") == ["bpchar"])
        for other in [
            "((o.at)::date = 'infinity'::date)", "((o.at)::date = '2020-02-01 05:00:00'::timestamp without time zone)", "(date(o.at) = '-infinity'::date)", "((COALESCE(o.code, ''::bpchar))::text = 'x'::text)", "(COALESCE(o.price, 'NaN'::numeric) = 'NaN'::numeric)", "((o.n)::numeric = 5.5)", "((o.n)::numeric = $1)", "(COALESCE(o.n, 0) = 0)", "(COALESCE(o.name, 'X'::text) = 'x'::text)", "(COALESCE(o.n, 0) = $1)",
            "(COALESCE(o.a, o.b) = 5)", "(lower(o.name) = o.other)", "(lower(o.name) <> 'x'::text)", "(lower(o.name) ~~ 'x%'::text)",
            "((lower(o.name) = 'x'::text) AND (o.n = 5))", "((lower(o.name) = 'x'::text) OR (lower(o.name) = 'y'::text))", "(lower((o.a || o.b)) = 'x'::text)",
            "(btrim(o.name, 'x'::text) = 'y'::text)", "(length(o.name) = 5)", "((o.n + 1) = 5)", "((o.price)::integer = 5)", "(my.lower(o.name) = 'x'::text)",
            "(lower((SubPlan 1)) = 'x'::text)", "(lower(o.name) = 'x'::text COLLATE \"C\")",
        ] { #expect(wrapped(other) == nil, "\(other)") }
    }

    /// What the advice says to do is done, and the server uses an index then.
    @Test func anIndexThatIsNotUsedIsExplained() async throws {
        try await looking(in: "plan_unused", ofDatabase: "plan_unused", """
            create table big (id int, email varchar(40), name text, kind text, code char(8), n int, at timestamp, tz timestamptz, late timestamp, body text, part text, big bigint, sorted text, u uuid);
            insert into big select n, 'E' || n, 'N' || n, 'K' || n % 3, 'c' || n, n, timestamp '2020-01-01' + n * interval '1 hour',
                timestamptz '2020-01-01' + n * interval '1 hour', timestamp '2020-01-01' + n * interval '1 second', repeat(md5(n::text), 10), 'p' || n, n, 's' || n, lpad(to_hex(n), 32, 'a')::uuid
            from generate_series(1, 20000) n;
            create index on big (big); create index on big (u); create index on big (sorted collate "POSIX"); create index on big (email); create index on big (name); create index on big (kind); create index on big (code); create index on big (n);
            create index on big (at); create index on big (tz); create index on big (late); create index on big (body); create index on big (part) where n > 5;
            create view some_big as select * from big;
            analyze big;
            """) { (writer, looker) async throws in
            func advice(_ test: String, from table: String = "big") async throws -> PlanAdvice? {
                await looker.advice(on: try await looker.plan("select * from \(table) where \(test)", values: [])).values.first
            }
            func usesIndex(_ test: String) async throws -> Bool {
                func all(_ steps: [QueryPlan.Step]) -> [QueryPlan.Step] { steps.flatMap { [$0] + all($0.steps) } }
                return all(try await looker.plan("select * from big where \(test)", values: []).steps).contains { $0.index != nil }
            }
            // The user's own statement is what to change.
            for (test, better) in [
                ("at::date = '2020-02-01'", "at >= '2020-02-01' and at < '2020-02-02'"), ("date(at) = '2020-02-01'", "at >= '2020-02-01' and at < '2020-02-02'"),
                ("tz::date = '2020-02-01'", "tz >= '2020-02-01' and tz < '2020-02-02'"), ("n = 5.0", "n = 5"), ("n::text = '5'", "n = 5"),
                ("code = 'c5'::text", "code = 'c5'::bpchar"), ("coalesce(big, 0) = 5", "big = 5"),
                ("u::text = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa5'", "u = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa5'"), ("coalesce(n, -1) = 5", "n = 5"), ("coalesce(name, '') = 'N5'", "name = 'N5'"), ("coalesce(n, 0) = 5", "n = 5"),
                ("coalesce(email, '') = 'E5'", "email = 'E5'"),
            ] {
                let found = try await advice(test)
                #expect(found != nil && found?.sql == nil, "\(test)")
                #expect(found?.reason.contains("itself") == true && found?.reason.contains("guess") == false, "\(test)")
                #expect(try await usesIndex(better), "\(better)")
                let rows = { (sql: String) in try await writer.run("select id from big where \(sql) order by id", rowLimit: 100).first?.rows }
                #expect(try await rows(test) == rows(better), "\(test)")
            }
            for test in [
                // Few kinds, few days, a partial index, no index, a value that is the fallback, and what is not understood.
                "lower(kind) = 'k1'", "late::date = '2020-01-01'", "n::text = '05'", "n::text = 'x'", "code::text = 'c5 '", "u::text = 'AAAAAAAA-aaaa-aaaa-aaaa-aaaaaaaaaaa5'",
                "coalesce(n::text, '') = '05'", "coalesce(u::text, '') = 'x'", "coalesce(code::text, '') = 'c5'", "n = 3000000000.0", "lower(part) = 'p5'", "coalesce(sorted, '') = 's5'", "coalesce(code, '') = 'c5'::text", "id::text = '5'", "coalesce(name, 'x') = 'X'", "length(name) = 3",
                "at::date > '2020-02-01'", "lower(name) in ('n5', 'n6')", "lower(body) = 'x'", "lower(name) = 'n5' and n > 5", "lower(name) = 'n5' collate \"C\"",
            ] { #expect(try await advice(test) == nil, "\(test)") }
            #expect(try await advice("lower(name) = 'n5'", from: "some_big") == nil)
            #expect(try await advice("code = 'c5'::text")?.reason.contains("its own type, bpchar,") == true)
            #expect(try await advice("n::text = '5'")?.reason.contains("Each value passed") == false)
            #expect(try await advice("n::text = $1")?.reason.contains("Each value passed then has to be a valid integer") == true)
            // And what an index on the expression serves.
            for (test, expression) in [("lower(email) = 'e5'", "lower(email)"), ("upper(name) = $1", "upper(name)"), ("trim(name) = 'N5'", "btrim(name)")] {
                let found = try #require(try await advice(test))
                #expect(found.sql == "CREATE INDEX CONCURRENTLY ON plan_unused.big (\(expression));", "\(test)")
                #expect(found.reason.contains("The condition is on \(expression), which the index on"), "\(test)")
                _ = try await writer.run(try #require(found.sql), rowLimit: 1)
                #expect(try await usesIndex(test), "\(test)")
                _ = try await writer.run("drop index plan_unused.big_\(expression.prefix { $0 != "(" })_idx", rowLimit: 1)
            }
        }
    }

    /// Goes by the value, or by the most common one for a parameter.
    @Test func adviceOnAnExpressionIsForFewRows() async throws {
        try await looking(in: "plan_few", ofDatabase: "plan_few", """
            create table big (id int, skewed text, rare text, low text, kind text, at timestamp, busy timestamp);
            alter table big alter low set statistics 10, alter at set statistics 10;
            insert into big select n, case when n % 12 = 0 then '' else 'S' || n end, case when n = 7 then 'R7' end, 'L' || n, 'K' || n % 10,
                timestamp '2000-01-01' + n * interval '6 hours', case when n % 5 = 0 then timestamp '2020-02-01' + n * interval '1 second' else timestamp '2000-01-01' + n * interval '6 hours' end
            from generate_series(1, 20000) n;
            create index on big (skewed); create index on big (rare); create index on big (low); create index on big (kind); create index on big (at); create index on big (busy);
            analyze big;
            """) { (_, looker) async throws in
            func advice(_ test: String) async throws -> PlanAdvice? {
                await looker.advice(on: try await looker.plan("select * from big where \(test)", values: [])).values.first
            }
            for test in [
                "lower(skewed) = 's5'", "coalesce(skewed, 'x') = 'S5'", "lower(rare) = 'r7'", "lower(rare) = $1", "lower(low) = 'l5'", "lower(low) = $1",
                "at::date = '2005-02-01'", "at::date = $1", "busy::date = '2005-02-01'",
            ] { #expect(try await advice(test) != nil, "\(test)") }
            for test in ["lower(skewed) = ''", "lower(skewed) = $1", "coalesce(skewed, 'x') = ''", "lower(kind) = 'k1'", "lower(kind) = $1", "busy::date = '2020-02-01'", "busy::date = $1"] {
                #expect(try await advice(test) == nil, "\(test)")
            }
            #expect(try await advice("at::date = $1")?.reason.contains("at >= $1::date and at < $1::date + 1.") == true)
            #expect(try await advice("id::text = $1") == nil)
        }
    }

    /// What an expression keeps is not known either, where the server has looked at nothing.
    @Test func statisticsComeBeforeAdviceOnAnExpression() async throws {
        try await looking(in: "plan_analyze_first", ofDatabase: "plan_analyze_first", """
            create table big (id int, name text) with (autovacuum_enabled = false);
            insert into big select n, 'N' || n from generate_series(1, 20000) n; create index on big (name);
            """) { (writer, looker) async throws in
            func advice() async throws -> [String?] {
                await looker.advice(on: try await looker.plan("select * from big where lower(name) = 'n5'", values: [])).values.map(\.sql)
            }
            #expect(try await advice() == ["ANALYZE plan_analyze_first.big;"])
            _ = try await writer.run("analyze big", rowLimit: 1)
            #expect(try await advice() == ["CREATE INDEX CONCURRENTLY ON plan_analyze_first.big (lower(name));"])
        }
    }

    /// What the server knows of a column is gone through once, not once for each value.
    @Test func adviceOnAnExpressionComesInTimeWithManyStatistics() async throws {
        try await looking(in: "plan_known", ofDatabase: "plan_known", """
            create table big (url text, at timestamp); alter table big alter url set statistics 3000, alter at set statistics 3000;
            insert into big select 'https://example.com/' || repeat('a', 80) || n, timestamp '2000-01-01' + n * interval '6 hours' from generate_series(1, 30000) n;
            create index on big (url); create index on big (at); analyze big;
            """) { (_, looker) async throws in
            for test in ["lower(url) = $1", "at::date = $1"] {
                let plan = try await looker.plan("select * from big where \(test)", values: [])
                let start = ContinuousClock.now
                #expect(await looker.advice(on: plan).count == 1, "\(test)")
                #expect(ContinuousClock.now - start < .seconds(2), "\(test)")
            }
        }
    }

    @Test func theColumnsThatAnIndexIsSearchedForAreRead() {
        let read = PostgresPlan.columnsLookedUp
        #expect(read("(o.id = 5)") == ["id"] && read("(id = ANY ('{1,2}'::integer[]))") == ["id"])
        #expect(read(#"((o."My ""Id" = c.id) AND ((o.code)::text = '(x = '::text) AND (o.at > $1))"#) == [#"My "Id"#, "code"])
        #expect(read("(lower((o.name)::text) = 'x'::text)").isEmpty && read("(o.id IS NULL)").isEmpty)
    }

    @Test func aTableThatWasNeverAnalyzedGetsAdviceToDoThat() async throws {
        // The server must not analyze any by itself meanwhile, and a role is for all databases.
        try await looking(in: "plan_unknown", ofDatabase: "plan_unknown", """
            alter database plan_unknown set max_parallel_workers_per_gather = 0;
            create table "Never" (id int primary key, kind int, name text) with (autovacuum_enabled = off);
            insert into "Never" select n, n % 5000, 'n' || n from generate_series(1, 60000) n; create index on "Never" (name);
            create table known with (autovacuum_enabled = off) as select * from "Never"; analyze known;
            create table emptied with (autovacuum_enabled = off) as select * from "Never"; delete from emptied; analyze emptied;
            create table filled (id int, kind int) with (autovacuum_enabled = off); analyze filled; insert into filled select id, kind from "Never";
            create table empty (id int, kind int) with (autovacuum_enabled = off);
            create table small with (autovacuum_enabled = off) as select n id, n kind from generate_series(1, 5) n;
            create materialized view seen with (autovacuum_enabled = off) as select * from "Never";
            create table parts (id int, kind int) partition by range (id);
            create table parts_1 partition of parts for values from (0) to (30000) with (autovacuum_enabled = off);
            create table parts_2 partition of parts for values from (30000) to (100000) with (autovacuum_enabled = off);
            insert into parts select id, kind from "Never";
            create table many (id int, kind int) partition by hash (id);
            do $$ begin for n in 0..9 loop execute format('create table many_%s partition of many for values with (modulus 10, remainder %s) with (autovacuum_enabled = off)', n, n); end loop; end $$;
            insert into many select id, kind from "Never";
            create table ahead (id int, kind int) partition by range (id);
            create table ahead_1 partition of ahead for values from (0) to (100000); create table ahead_2 partition of ahead for values from (100000) to (200000);
            insert into ahead select id, kind from known; analyze ahead;
            create table guessed (id int, a int, b int, c int, d int, unique (c, d) include (id)) with (autovacuum_enabled = off);
            insert into guessed select n, n % 2, n % 3, n, n from generate_series(1, 100000) n; create index on guessed (a);
            create table parent (id int, kind int) with (autovacuum_enabled = off);
            create table child () inherits (parent); insert into child select id, kind from known; analyze child;
            create table months (id int, kind int) partition by range (id);
            create table months_1 partition of months for values from (0) to (100000); insert into months select id, kind from known; analyze months;
            create table months_2 partition of months for values from (100000) to (200000) with (autovacuum_enabled = off);
            create role plan_unknown_reader; grant usage on schema plan_unknown to plan_unknown_reader;
            create view through as select * from "Never"; grant select on through, filled to plan_unknown_reader;
            """) { (writer, looker) async throws in
            func advice(_ sql: String) async throws -> [PlanAdvice] {
                Array(await looker.advice(on: try await looker.plan(sql, values: [])).values)
            }
            func statements(_ sql: String) async throws -> [String] { try await advice(sql).compactMap(\.sql).sorted() }
            let analyze = #"ANALYZE plan_unknown."Never";"#
            let found = try await advice(#"select * from "Never" where kind = 7"#)
            #expect(found.map(\.sql) == [analyze] && found.first?.reason.contains("no statistics on Never,") == true)
            #expect(try await statements(#"select * from "Never" where lower(name) = 'n7' or kind + 1 = 8"#) == [analyze])
            #expect(try await statements(#"select * from "Never" n join known k on k.id = n.kind"#) == [analyze])
            #expect(try await statements("select * from filled where kind = 7") == ["ANALYZE plan_unknown.filled;"])
            #expect(try await statements("select * from seen where kind = 7") == ["ANALYZE plan_unknown.seen;"])
            #expect(try await statements("select * from parts where kind = 7") == ["ANALYZE plan_unknown.parts;"])
            #expect(try await statements("select * from many where kind = 7") == ["ANALYZE plan_unknown.many;"])
            // Not a row of a unique index, however few the server guesses.
            let few = try await looker.plan("select * from guessed where a = 1 and b = 2 and id = 5", values: [])
            #expect(all(few.steps).contains { $0.table == "guessed" && $0.role == .indexLookup && $0.rowCount == 1 })
            #expect(await looker.advice(on: few).values.map(\.sql) == ["ANALYZE plan_unknown.guessed;"])
            #expect(try await advice("select * from guessed where c = 7 and d = 7").isEmpty)
            #expect(try await statements(#"select * from known k join "Never" n on n.id = k.kind where k.id = 7"#)
                == ["CREATE INDEX CONCURRENTLY ON plan_unknown.known (id);"])
            let several = try await looker.plan("select * from guessed where (c, d) in ((5, 5), (6, 6))", values: [])
            #expect(all(several.steps).contains { $0.name == "BitmapOr" })
            #expect(await looker.advice(on: several).isEmpty)
            #expect(try await statements("select * from guessed where c = 7") == ["ANALYZE plan_unknown.guessed;"])
            // What is known still gets its own.
            #expect(try await statements(#"select id from known where kind = 7 union all select id from "Never" where kind = 7"#)
                == [analyze, "CREATE INDEX CONCURRENTLY ON plan_unknown.known (kind);"])
            for sql in [
                #"select * from "Never""#, #"select * from "Never" where id = 7"#, "select * from emptied where kind = 7",
                "select * from empty where kind = 7", "select * from small where kind = 7", "insert into \"Never\" select id + 100000, kind, '' from small",
            ] { #expect(try await advice(sql).isEmpty, "\(sql)") }
            // The server takes a table of 5 rows that it never looked at to have thousands.
            let counting = "select id from small s where (select count(*) from known k where k.kind = s.id) > 0"
            #expect(try await statements(counting) == ["ANALYZE plan_unknown.small;"])
            // Advice on a count is never left out without a word, also where the table is read whole or is empty.
            func counted(for table: String) -> String { "select id, (select count(*) from known k where k.kind = t.id) > 0 has from \(table) t" }
            #expect(try await statements(counted(for: #""Never""#)) == [analyze])
            #expect(try await statements(counted(for: "months")) == ["ANALYZE plan_unknown.months;"])
            // One that was analyzed while it was empty, as a partition made ahead of time, is known to be.
            let ahead = "select id, (select count(*) from known k where k.kind = a.id) > 0 has from ahead a"
            #expect(try await advice(ahead).contains { $0.reason.contains("Use exists (") })
            // So is an empty one that others inherit from, and what a primary key finds takes no statistics to tell.
            for counting in [
                "select id, (select count(*) from known k where k.kind = p.id) > 0 has from parent p",
                #"select id, (select count(*) from "Never" n where n.id = a.kind) > 0 has from known a"#,
            ] { #expect(try await advice(counting).contains { $0.reason.contains("Use exists (") }, "\(counting)") }
            // Who may not read a table is not shown whether it has statistics.
            _ = try await writer.run("alter role plan_unknown_reader login", rowLimit: 1)
            var settings = try #require(TestServer.shared).settings
            settings["dbname"] = "plan_unknown"
            settings["user"] = "plan_unknown_reader"
            let reader = try await driver.connect(settings)
            try await reader.restrict(to: ReadLimits())
            func seenByReader(_ table: String) async throws -> [PlanAdvice] {
                await reader.advice(on: try await reader.plan("select * from plan_unknown.\(table) where kind = 7", values: []))
                    .map(\.value)
            }
            #expect(try await seenByReader("through").isEmpty)
            #expect(try await seenByReader("filled").count == 1)
            await reader.close()
            // What it says works, and then there can be other advice.
            _ = try await writer.run(analyze + "analyze parts; analyze plan_unknown.months", rowLimit: 1)
            for table in [#""Never""#, "months"] {
                let found = try await advice(counted(for: table))
                #expect(found.count == 1 && found.first?.reason.contains("Use exists (") == true, "\(table)")
            }
            #expect(try await statements(#"select * from "Never" where kind = 7"#) == [#"CREATE INDEX CONCURRENTLY ON plan_unknown."Never" (kind);"#])
            #expect(try await advice("select * from parts where kind = 7").isEmpty)
        }
    }

    @Test func anAliasThatRenamesColumnsIsFound() {
        func renaming(_ sql: String) -> Set<String> { PostgresPlan.namesAndAliases(in: sql).renaming }
        #expect(renaming(#"select * from big B (a), shop."Big" as "My o" /* x */ (a, b)"#) == ["b", "My o"])
        #expect(renaming("insert into big (a) select a from big").isEmpty)
        #expect(renaming(#"INSERT INTO shop."Big" (a) select a from "Big" "Big"(b)"#) == ["Big"])
        #expect(renaming(#"select 1 from "into" b(a)"#) == ["b"])
        #expect(renaming("select 'from b (a)' -- b (a)").isEmpty)
    }

    @Test func aSortKeyIsOneColumnInAnIndexsOrder() {
        #expect(PostgresPlan.sortedColumn(in: "o.created_at") == "created_at")
        #expect(PostgresPlan.sortedColumn(in: #""My o"."Made ""at""" DESC"#) == #"Made "at""#)
        for key in [
            "o.at NULLS FIRST", "o.at DESC NULLS LAST", #"o.name COLLATE "C""#, "o.at USING ~<~", "((o.at + 1))", "lower(o.name)", "(o.place).x",
            "created_at", "(count(*)) DESC",
        ] { #expect(PostgresPlan.sortedColumn(in: key) == nil, "\(key)") }
    }

    @Test func anIndexIsAdvisedForTheFirstRowsInAnOrder() async throws {
        try await looking(in: "plan_first", ofDatabase: "plan_first", """
            create table big (id int primary key, made int, name text, own text collate "C", place point, body text);
            insert into big select n, (n * 7919) % 100003, 'n' || n, n, point(n, n), repeat(md5(n::text), 10) from generate_series(1, 60000) n;
            create table small as select id, made from big limit 5000;
            create table parts (id int, made int) partition by range (id);
            create table parts_1 partition of parts for values from (0) to (100000);
            insert into parts select id, made from big;
            create view collated as select id, name collate "C" as name from big;
            create view renamed as select * from big b(id, name, made);
            create view plain as select * from big;
            create view short as select * from big b;
            create view own_name as select * from big as big(id, name, made);
            create view nested as select * from own_name;
            create function renaming() returns setof int stable language sql as 'select b.name from big b(id, name, made) order by b.made limit 20';
            create function atomic() returns setof int stable language sql begin atomic select b.name from big b(id, name, made) order by b.made limit 20; end;
            analyze big; analyze small; analyze parts;
            alter database plan_first set max_parallel_workers_per_gather = 0;
            """) { (writer, looker) async throws in
            func advice(_ sql: String) async throws -> [PlanAdvice] {
                Array(await looker.advice(on: try await looker.plan(sql, values: [])).values)
            }
            let first = "select * from big order by made desc limit 20"
            let plan = try await looker.plan(first, values: [])
            let found = await looker.advice(on: plan)
            #expect(found.values.map(\.sql) == ["CREATE INDEX CONCURRENTLY ON plan_first.big (made);"])
            #expect(found.keys.map { all(plan.steps)[$0].name } == ["Sort"])
            #expect(found.values.first?.reason.contains("60,000") == true)
            for sql in [
                "select * from big order by made limit 20 offset 100", "select * from big order by made fetch first 5 rows with ties",
                "select b.made as m from big b order by m limit 20", "select * from big order by name limit 20",
                "select *, (select s.made from small s where s.id = b.id) as other from big b order by made limit 3",
                "select * from big order by made limit 20 for update",
                "select * from small s, lateral (select * from big order by made limit 3) b",
                // The limit has the cost of what runs once.
                "select *, (select count(*) from small) from big order by made limit 20",
                "with x as materialized (select * from small) select *, (select count(*) from x) from big order by made limit 20",
                "select *, exists (select 1 from small where made > 7) from big order by made limit 20",
                "select * from plain order by made limit 20", "select * from short order by made limit 20",
                "insert into big (id, made) select id + 100000, made from big order by made limit 20",
            ] { #expect(try await advice(sql).count == 1, "\(sql)") }
            for sql in [
                // Not the order that an index has.
                "select * from big order by made nulls first limit 20", "select * from big order by made desc nulls last limit 20",
                "select * from big order by made + 1 limit 20", "select * from big order by made, name limit 20",
                // Another collation than the column's, shown in the plan or not.
                #"select * from big order by name collate "C" limit 20"#, "select * from collated order by name limit 20",
                #"select * from big order by own collate "default" limit 20"#,
                // Too much of the table, or not known how much.
                "select * from big order by made", "select * from big order by made limit 3000",
                "select * from big order by made limit 20 offset 3000", "select * from big order by made limit $1",
                // The same, with a subquery that costs more than those rows, or that is charged for one row only.
                "select *, (select count(*) from small) from big order by made limit 20 offset 3000",
                "select *, exists (select 1 from small where made > 7) from big order by made limit 3000",
                "select *, exists (select 1 from small where made > 7) from big order by made limit 20 offset 3000",
                "select * from big order by made limit (select count(*) from small)",
                // `made` is another column of the table here.
                "select * from big b(id, name, made) order by b.made limit 20", #"select * from big as "B" /* x */ (id, name, made) order by made limit 20"#,
                "select * from renamed order by made limit 20", "select * from big b(id, name, made) where name = 7",
                "select * from own_name order by made limit 20", "select * from nested order by made limit 20",
                "select * from own_name where name = 7", "select * from nested where name = 7", "select * from renaming()", "select * from atomic()",
                // Rows that are left out, or more than one table.
                "select * from big where id % 2 = 0 order by made limit 20", "select distinct made from big order by made limit 20",
                "select made, count(*) from big group by made order by made limit 20",
                "select b.* from big b join small s on s.id = b.id order by b.made limit 20",
                "select * from big order by id limit 20", "select * from small order by made limit 20",
                "select * from big order by body limit 20", "select * from parts order by made limit 20",
            ] { #expect(try await advice(sql).isEmpty, "\(sql)") }
            // What it says works, from either end.
            _ = try await writer.run(try #require(found.values.first?.sql), rowLimit: 1)
            for sql in [first, "select * from big order by made limit 20"] {
                let plan = try await looker.plan(sql, values: [])
                #expect(all(plan.steps).contains { $0.index == "big_made_idx" } && !all(plan.steps).contains { $0.role == .sort })
                #expect(await looker.advice(on: plan).isEmpty)
            }
            // An index that starts with the column is for the user to look at.
            #expect(try await advice("select * from big order by made nulls first limit 20").isEmpty)
        }
    }

    @Test func aParallelSortGetsTheAdviceOfAPlainOne() async throws {
        try await looking(in: "plan_sorts", ofDatabase: "plan_sorts", """
            create table big (id int, made int);
            insert into big select n, (n * 7919) % 100003 from generate_series(1, 200000) n;
            analyze big;
            alter database plan_sorts set min_parallel_table_scan_size = 0;
            alter database plan_sorts set parallel_setup_cost = 0;
            """) { (_, looker) async throws in
            let plan = try await looker.plan("select * from big order by made limit 20", values: [])
            let steps = all(plan.steps)
            #expect(steps.contains { $0.name == "Gather Merge" } && steps.contains { $0.name == "Seq Scan" && $0.isPerProcess })
            #expect(try #require(steps.first { $0.role == .sort }?.firstRows).share < 0.001)
            #expect(await looker.advice(on: plan).count == 1)
        }
        // The other way: one process sorts what the others read.
        let gathered = try steps("""
            {"Node Type": "Limit", "Startup Cost": 300, "Total Cost": 300.5, "Plan Rows": 20, "Plan Width": 8, "Plans": [
              {"Node Type": "Sort", "Parent Relationship": "Outer", "Startup Cost": 300, "Total Cost": 800, "Plan Rows": 20000, "Plan Width": 8,
               "Sort Key": ["big.made DESC"], "Plans": [
                {"Node Type": "Gather", "Parent Relationship": "Outer", "Startup Cost": 0, "Total Cost": 200, "Plan Rows": 20000, "Plan Width": 8,
                 "Workers Planned": 2, "Plans": [
                  {"Node Type": "Seq Scan", "Parent Relationship": "Outer", "Parallel Aware": true, "Relation Name": "big", "Schema": "public",
                   "Alias": "big", "Startup Cost": 0, "Total Cost": 200, "Plan Rows": 8333, "Plan Width": 8}]}]}]}
            """)
        #expect(gathered.first { $0.role == .sort }?.firstRows == .init(column: "made", share: 0.001))
    }

    @Test func aParallelScanGetsTheAdviceOfAPlainOne() async throws {
        try await looking(in: "plan_parallel", ofDatabase: "plan_parallel", """
            create table big (id int, low int);
            insert into big select n, n % 22 from generate_series(1, 200000) n;
            analyze big;
            alter database plan_parallel set min_parallel_table_scan_size = 0;
            alter database plan_parallel set parallel_setup_cost = 0;
            """) { (_, looker) async throws in
            let plan = try await looker.plan("select count(*) from big where low = 7", values: [])
            let scan = try #require(all(plan.steps).first { $0.table == "big" })
            #expect(scan.isPerProcess && abs((scan.conditions.first?.rowsKept ?? 0) - 9091) < 1000)
            #expect(await looker.advice(on: plan).count == 1)
        }
    }

    @Test func anIndexIsAdvisedWhereOneIsMissing() async throws {
        // In a database of its own: an index made concurrently waits for what other tests do in theirs, and that can wait for it.
        try await looking(in: "plan_advice", ofDatabase: "plan_advice", """
            create table "Big" (id int primary key, customer int, kind int, name varchar(20), place point);
            insert into "Big" select n, n % 5000, n % 3, 'n' || n from generate_series(1, 60000) n;
            create table parts (id int, customer int) partition by range (id);
            create table parts_1 partition of parts for values from (0) to (100000);
            insert into parts select n, n % 5000 from generate_series(1, 60000) n;
            analyze "Big"; analyze parts;
            """) { (writer, looker) async throws in
            func advice(_ sql: String) async throws -> [PlanAdvice] {
                Array(await looker.advice(on: try await looker.plan(sql, values: [])).values)
            }
            let found = try await advice(#"select * from "Big" b where b.customer = 7 order by id"#)
            #expect(found.map(\.sql) == [#"CREATE INDEX CONCURRENTLY ON plan_advice."Big" (customer);"#])
            #expect(found.first?.reason.contains("60,000") == true)
            #expect(found.first?.reason.contains("does not block writes") == true)
            #expect(try await advice(#"select * from "Big" where name = 'n7'"#).map(\.sql) == [#"CREATE INDEX CONCURRENTLY ON plan_advice."Big" (name);"#])
            for sql in [
                #"select * from "Big" where kind = 1"#, #"select * from "Big" where customer + 0 = 7"#, "select * from parts where customer = 7",
                #"select * from "Big" where id = 7"#, #"select * from "Big" where customer::text = '7'"#,
            ] { #expect(try await advice(sql).isEmpty, "\(sql)") }
            // The columns of an `INSERT` are no alias's.
            for target in [#""Big""#, #"plan_advice . "Big""#] {
                #expect(try await advice(#"insert into \#(target) (id, customer) select id + 100000, kind from "Big" where customer = 7"#).count == 1)
            }
            // What a parameter's range covers, and what is in a column not looked at yet, are guesses.
            #expect(try await advice(#"select * from "Big" where customer = $1"#).count == 1)
            #expect(try await advice(#"select * from "Big" where customer >= $1 and customer < $2"#).isEmpty)
            #expect(try await advice(#"select * from "Big" where name = 'n7' collate "C""#).isEmpty)
            // The plan does not show a collation that is on the column.
            _ = try await writer.run(#"create view "Big_view" as select id, customer, name collate "C" as name from "Big""#, rowLimit: 1)
            for sql in [
                #"select * from "Big" where name collate "C" = 'n7'"#, #"select * from "Big_view" where name = 'n7'"#,
                #"select * from "Big_view" v where name = 'n7' and exists (select 1 from "Big")"#,
            ] { #expect(try await advice(sql).isEmpty, "\(sql)") }
            // A number has none.
            #expect(try await advice(#"select * from "Big_view" where customer = 7"#).count == 1)
            _ = try await writer.run(#"alter table "Big" add fresh int default 1"#, rowLimit: 1)
            #expect(try await advice(#"select * from "Big" where fresh = 1"#).isEmpty)
            // What it says works, and then there is nothing left to say.
            _ = try await writer.run(try #require(found.first?.sql), rowLimit: 1)
            let plan = try await looker.plan(#"select * from "Big" b where b.customer = 7"#, values: [])
            #expect(all(plan.steps).contains { $0.index == "Big_customer_idx" })
            #expect(await looker.advice(on: plan).isEmpty)
        }
    }

    @Test func eachOfSeveralConditionsIsUnderstood() {
        func columns(_ filter: String) -> [String]? { PostgresPlan.comparisons(in: filter)?.map { "\($0.column) \($0.as)\($0.isRange ? " range" : "")" } }
        #expect(columns("((o.customer_id = 7) AND ((o.status)::text = 'a) AND (b'::text) AND (o.at >= '2026-01-01'::date))")
            == ["customer_id itself", "status text", "at itself range"])
        #expect(columns("((o.a = $1) AND (o.b = $2))") == ["a itself", "b itself"])
        for other in [
            "((o.a = 1) OR (o.b = 2))", "((o.a = 1) AND ((o.b = 2) OR (o.c = 3)))", "((o.a = 1) AND (o.b > $1))", "((o.a = 1) AND o.flag)",
            "((o.a = 1) AND (o.b = o.c))", "((o.a = 1) AND (o.b <> 2))",
        ] { #expect(columns(other) == nil, "\(other)") }
    }

    @Test func ofSeveralColumnsTheOneWithFewRowsForAnyValueGetsAdvice() async throws {
        try await looking(in: "plan_several", ofDatabase: "plan_several", """
            create table big (id int, customer int, shop int, kind int, skewed int, status varchar(10), code varchar(10), at date, doc jsonb, fresh int, flag boolean);
            insert into big select n, n % 5000, n % 100, n % 3, case when n % 2 = 0 then 0 else n end, 's' || n % 4, 'c' || n,
                '2026-01-01'::date + n % 300, '{}', null, n % 2 = 0 from generate_series(1, 60000) n;
            analyze big;
            create view big_view as select id, customer, kind, code collate "C" as code, status from big;
            create extension citext;
            """) { (writer, looker) async throws in
            func advice(_ condition: String, from table: String = "big") async throws -> [PlanAdvice] {
                Array(await looker.advice(on: try await looker.plan("select * from \(table) where \(condition)", values: [])).values)
            }
            func column(_ condition: String, from table: String = "big") async throws -> String? {
                try await advice(condition, from: table).first?.sql?.firstMatch(of: /\((\w+)\);$/).map { String($0.1) }
            }
            let found = try await advice("customer = 7 and status = 's3'")
            #expect(found.map(\.sql) == ["CREATE INDEX CONCURRENTLY ON plan_several.big (customer);"])
            #expect(found.first?.reason.contains("no value of customer is in more than about") == true)
            for (condition, expected) in [
                ("status = 's3' and customer = 7", "customer"), ("shop = 7 and customer = 7", "customer"), ("shop = 7 and kind = 1", "shop"),
                ("customer = $1 and status = $2", "customer"), ("code = 'c7' and kind = 1", "code"), ("kind = 1 and at = '2026-02-01'", "at"),
                ("customer = 7 and at >= '2026-02-01'", "customer"), ("customer = 7 and customer > 5 and kind = 1", "customer"),
                ("id = 7 and kind = 1", "id"),
                // Here the other column is the worse one, by what the plan keeps.
                ("skewed = 0 and shop = 7", "shop"), ("shop = 7 and at >= '2026-02-01'", "shop"), ("shop = 7 and kind = 1 and at >= '2026-02-01'", "shop"),
            ] { #expect(try await column(condition) == expected, "\(condition)") }
            for condition in [
                "status = 's3' and kind = 1", "skewed = 7 and kind = 1", "customer = 7 or kind = 1", "customer = 7 and (kind = 1 or shop = 7)",
                "customer > 4990 and kind = 1", "customer = 7 and id > $1", "customer = 7 and kind <> 1", "customer = 7 and kind = 1 limit 1",
                "code = 'c7' collate \"C\" and kind = 1", "customer = 7 and flag", "fresh = 1 and kind = 1",
                // The other one is better for this value, and an index on it is not advised.
                "skewed = 7 and shop = 7", "skewed = $1 and shop = $2", "shop = 7 and at >= '2026-10-27'", "shop = 7 and id > 59990",
                "doc = '[]' and shop = 7",
            ] { #expect(try await column(condition) == nil, "\(condition)") }
            // A collation that the plan may not show rules out a text, and what is worse than it.
            #expect(try await column("code = 'c7' and kind = 1", from: "big_view") == nil)
            #expect(try await column("code = 'c7' and customer = 7", from: "big_view") == nil)
            #expect(try await column("status = 's3' and customer = 7", from: "big_view") == "customer")
            #expect(try await column("code = 'c7' and customer = 7") == "code")

            // One that cannot be judged may be the better one, so a lesser one is not advised in its place.
            _ = try await writer.run("""
                create domain word as varchar(20);
                create table odd (email citext, tags int[], word word, long text, shop int, customer int);
                insert into odd select 'u' || n, array[n], 'w' || n, repeat(md5(n::text), 10), n % 50, n % 5000 from generate_series(1, 60000) n;
                analyze odd;
                """, rowLimit: 1)
            for condition in ["email = 'u7'", "tags = '{7}'", "word = 'w7'", "long = 'x'"] {
                #expect(try await column("\(condition) and shop = 7", from: "odd") == nil, "\(condition)")
            }
            // An index on the column does not serve this.
            #expect(try await column("customer::text = '7' and shop = 7", from: "odd") == "shop")

            // Not looked at yet.
            _ = try await writer.run("alter table big add later int default 1", rowLimit: 1)
            #expect(try await column("later = 1 and kind = 1") == nil)
            #expect(try await column("later = 1 and customer = 7") == nil)
            #expect(try await column("later >= 1 and customer = 7") == nil)
            _ = try await writer.run(try #require(found.first?.sql), rowLimit: 1)
            let plan = try await looker.plan("select * from big where customer = 7 and status = 's3'", values: [])
            #expect(all(plan.steps).contains { $0.index == "big_customer_idx" })
            // A lesser column gets none beside it, even where the server passes the index over.
            _ = try await writer.run("update pg_index set indisvalid = false where indexrelid = 'big_customer_idx'::regclass", rowLimit: 1)
            #expect(try await column("customer = 7 and shop = 7") == nil)
        }
    }

    @Test func theServersOwnCostsAddUp() async throws {
        try await looking(in: "plan_own", orders) { (_, looker) async throws in
            for sql in [
                "select * from orders a join orders b on a.customer = b.id order by a.email limit 5",
                "select id, (select max(b.id) from orders b where b.customer = a.customer) from orders a",
                "select customer, count(*) from orders group by 1 order by 2",
                "with w as materialized (select customer c, count(*) n from orders group by 1) select * from w a join w b using (c)",
            ] {
                let plan = try await looker.plan(sql, values: [])
                let sum = all(plan.steps).reduce(0) { $0 + ($1.ownCost ?? 0) }, whole = plan.steps.first?.cost ?? 0
                #expect(whole > 0 && abs(sum - whole) < whole * 0.001, "\(sql): \(sum) of \(whole)")
            }
        }
    }

    /// How often a step runs, and what part of the plan's cost is its own, as
    /// `EXPLAIN ANALYZE` has them for these queries.
    @Test func aStepIsChargedForTheRunsItHas() async throws {
        let tables = """
            create table c (id int primary key, a int, b int);
            insert into c select g, g % 7, g % 10 from generate_series(1, 1000) g;
            create table o (id int primary key, customer int, product int, total int);
            insert into o select g, g % 1000 + 1, g % 500 + 1, g % 100 from generate_series(1, 50000) g;
            create index o_customer on o (customer);
            create table p (id int primary key, k int);
            insert into p select g, g % 10 from generate_series(1, 500) g;
            create index p_k on p (k);
            create table tree (id int primary key, parent int);
            insert into tree select g, g / 2 from generate_series(1, 2000) g;
            create index tree_parent on tree (parent);
            analyze c; analyze o; analyze p; analyze tree; set max_parallel_workers_per_gather = 0;
            """
        try await looking(in: "plan_runs", tables) { (_, looker) async throws in
            func steps(_ sql: String) async throws -> [QueryPlan.Step] {
                let steps = all(try await looker.plan(sql, values: []).steps)
                let whole = steps.reduce(0) { $0 + ($1.ownCost ?? 0) }
                return steps.map { step in
                    var step = step
                    step.ownCost = step.ownCost.map { $0 / whole }
                    return step
                }
            }
            func isRun(_ step: QueryPlan.Step?, _ times: ClosedRange<Double>) -> Bool { step.map { times.contains($0.timesRun ?? 1) } ?? false }

            // What is made once stays once inside what runs again.
            var plan = try await steps("select c.id, (select count(*) from o where o.customer = c.id and o.total > (select avg(total) from o o2)) from c")
            let average = plan.first { $0.table == "o" && $0.role == .scan }
            #expect(isRun(average, 1...1))
            #expect(plan.filter { $0.role == .aggregate }.allSatisfy { ($0.ownCost ?? 1) < 0.1 })

            // Each subquery of a filter has its own cost.
            plan = try await steps("select * from c where (select count(*) from o where o.customer = c.id) > 5 and (select max(p.k) from p where p.k = c.a) > 3")
            #expect(plan.filter { $0.table == "p" }.allSatisfy { isRun($0, 900...1100) && ($0.ownCost ?? 1) < 0.1 })
            #expect(plan.contains { $0.table == "o" && isRun($0, 900...1100) })

            // EXISTS reads one row. One that compares like this is not hashed.
            plan = try await steps("select id from c where a = 3 or exists (select 1 from o where o.customer = c.id and o.id > c.a)")
            #expect(isRun(plan.first { $0.table == "o" }, 800...1100))

            // An aggregate's subquery runs for the rows that go in.
            for sql in [
                "select sum((select count(*) from o where o.customer = c.id)) from c",
                "select count(*) filter (where (select count(*) from o where o.customer = c.id) > 4) from c",
            ] {
                plan = try await steps(sql)
                #expect(isRun(plan.first { $0.table == "o" }, 900...1000), "\(sql)")
                #expect((plan.first?.ownCost ?? 1) < 0.1, "\(sql)")
            }

            // The planner has the second side of a recursive query run 10 times.
            plan = try await steps(
                "with recursive t as (select id, parent from tree where id = 1 union all select x.id, x.parent from tree x join t on x.parent = t.id) select * from t")
            #expect((plan.first { $0.name == "Recursive Union" }?.ownCost ?? 1) < 0.2)
            #expect(isRun(plan.first { $0.name == "WorkTable Scan" }, 10...10))

            // A hash is filled anew for what it reads, also through an InitPlan or a WITH query.
            for sql in [
                "select c.id, (select count(*) from o join p on p.id = o.product where o.customer = c.id and p.k = (select max(t.id) % 10 from tree t where t.parent = c.id)) from c",
                "select c.id, (with w as materialized (select * from p where p.k = c.b) select count(*) from o join w on w.id = o.product where o.customer = c.id) from c",
            ] {
                plan = try await steps(sql)
                #expect(isRun(plan.first { $0.table == "p" }, 900...1000), "\(sql)")
            }
        }
    }

    /// `EXPLAIN ANALYZE` says how often each step did run. A step that costs
    /// something is to be near that, as far as the server's estimates are.
    @Test func aCostlyStepRunsAsOftenAsTheServerSays() async throws {
        let tables = """
            create table c (id int primary key, a int, b int);
            insert into c select g, g % 7, g % 10 from generate_series(1, 1000) g;
            create table o (id int primary key, customer int, product int, total int);
            insert into o select g, g % 1000 + 1, g % 500 + 1, g % 100 from generate_series(1, 50000) g;
            create index o_customer on o (customer);
            create table p (id int primary key, k int);
            insert into p select g, g % 10 from generate_series(1, 500) g;
            create index p_k on p (k);
            create table p2 as select g id from generate_series(1, 20000) g;
            create table tree (id int primary key, parent int);
            insert into tree select g, g / 2 from generate_series(1, 2000) g;
            create index tree_parent on tree (parent);
            create table big (id int primary key, c int, v int, t text);
            insert into big select g, g % 1000, g % 977, case when g % 2000 = 0 then 'abc' || g else 'x' || g end from generate_series(1, 200000) g;
            create index big_c on big (c);
            -- So that its sample is the whole table, and not another part of it in each run.
            alter table big alter c set statistics 1000;
            create table ev (id int, v int) partition by hash (id);
            create table ev0 partition of ev for values with (modulus 3, remainder 0);
            create table ev1 partition of ev for values with (modulus 3, remainder 1);
            create table ev2 partition of ev for values with (modulus 3, remainder 2);
            insert into ev select g, g from generate_series(1, 6000) g;
            create table dept (id int primary key, budget int);
            insert into dept select g, g from generate_series(1, 100) g;
            create table st (id int primary key, active boolean);
            insert into st select g, g % 2 = 0 from generate_series(1, 20) g;
            create table wide (id int, s int, t text);
            alter table wide alter t set storage plain;
            insert into wide select g, g % 20 + 1, repeat('x', 1500) from generate_series(1, 20000) g;
            analyze; set max_parallel_workers_per_gather = 0; set jit = off;
            """
        try await looking(in: "plan_loops", tables) { (writer, looker) async throws in
            let server = try #require(looker as? PostgresConnection).whatPlansLeaveOut
            for (name, setting, sql) in [
                ("grouped", "", "select c, sum(v), avg(v), min(v), max(v), count(*), (select count(*) from tree t where t.parent = big.c) from big group by c"),
                ("grouped2", "", "select c, count(*) filter (where (select count(*) from p where p.k = big.v % 10) > 4), (select count(*) from tree t where t.parent = big.c) from big group by c"),
                ("having", "", "select c from big group by c having (select count(*) from tree t where t.parent = big.c) > 1"),
                ("indexcond", "set enable_memoize = off", "select * from big, c where c.a = 3 and big.c = (select sum(total) from o where o.customer = c.id)"),
                ("hashed side", "", "select * from c join o on o.customer = c.id where o.total = (select max(o2.total) from o o2 where o2.customer = c.id)"),
                ("hashed side", "", "select * from c left join o on o.customer = c.id and o.total = (select max(o2.total) from o o2 where o2.customer = c.id)"),
                ("materialized side", "", "select count(*) from c join big on big.t like 'abc%' and (select count(*) from tree t where t.parent = c.id and t.id > big.v) > 0"),
                ("not in", "set work_mem = '64kB'", "select * from c where id + 10000000 not in (select id from p2)"),
                ("memoize lateral", "", "select o.id, x.n from o, lateral (select count(*) n from big where big.c = o.customer) x"),
                ("memoize join", "", "select * from o join big on big.id = o.product where o.total < 50"),
                ("partitions", "", "select id, (select count(*) from o where o.customer = ev.id) from ev"),
                ("partitions filter", "", "select id from ev where (select count(*) from o where o.customer = ev.id) > 3"),
                ("sorted output", "", "select id, (select count(*) from o where o.customer = c.id) n from c order by n"),
                ("initplan hash", "", "select c.id, (select count(*) from o join p on p.id = o.product where o.customer = c.id and p.k = (select max(t.id) % 10 from tree t where t.parent = c.id)) from c"),
                ("hashed in a subquery", "", "select c.id, (select count(*) from o where o.customer = c.id and o.product not in (select id from p2 where id % 7 = 1)) from c"),
                ("hashed in a lateral", "", "select c.id, l.n from c, lateral (select count(*) n from o where o.customer = c.id and o.product not in (select id from p2 where id % 7 = 1)) l where c.a = 3"),
                ("partitions sorted", "", "select id, (select count(*) from o where o.customer = ev.id) n from ev order by n"),
                ("partitions hashed", "", "select * from ev where v not in (select id from p2)"),
                ("union sorted", "", "select * from (select id, (select count(*) from o where o.customer = c.id) n from c union all select id, (select count(*) from o where o.customer = p.id) from p) x order by n"),
                ("memoize beside others", "", "with w as materialized (select c, count(*) n from big group by c) select o.id, big.v, (select max(n) from w) from o join big on big.id = o.product where o.total < 50"),
                ("sorted not in", "set work_mem = '64kB'", "select * from c where id + 10000000 not in (select id from p2 order by id)"),
                ("sorted again", "set enable_hashjoin = off; set enable_nestloop = off", "select c.id, (select count(*) from p2 join p on p2.id = p.id + c.b) from c where c.id < 50"),
                ("kept by a merge", "set enable_hashjoin = off; set enable_nestloop = off", "select c.id, (select count(*) from p join p2 on p2.id = p.id where p.k > c.b) from c where c.id < 50"),
                ("kept groups", "", "select c.id, (select count(*) from (select product, count(*) n from o group by product) g join p on p.id = g.product where p.k = c.b and g.n > c.a) from c where c.id < 50"),
                ("kept difference", "", "select c.id, (select count(*) from (select id from p2 except select id from p) x where x.id > c.b) from c where c.id < 20"),
                ("beside an aggregate", "", "select total, sum(product), round(avg(product) / (select budget + 1 from dept where dept.id = o.total), 2) from o group by total"),
                ("after an aggregate", "", "select total, sum(product) + (select budget from dept where dept.id = o.total) from o group by total"),
                ("in an aggregate", "", "select product, sum((select budget from dept where dept.id = o.total)) from o group by product"),
                ("wide rows", "", "select id from wide where (select active from st where st.id = wide.s)"),
                ("bitmap filter", "", "select id from big where c between 5 and 8 and (select active from st where st.id = big.c)"),
                ("a count from a loop", "", "select x.id, l.n from (select id, count(*) k from c where id <= 300 group by id) x, lateral (select count(*) n from p where p.k > (select avg(big.v) from big where big.c < x.k)) l"),
                ("a count in a hash", "", "select x.id, l.n from (select id, count(*) k from c where id <= 300 group by id) x, lateral (select count(*) n from o join p on p.id = o.product where o.customer = x.id and p.k > x.k) l"),
                ("function", "", "select c.id, g from c, lateral generate_series(1, (select count(*) from o where o.customer = c.id)) g"),
                ("table function", "", "select c.id, x.* from c, lateral xmltable('/a/b' passing (select xmlelement(name a, xmlagg(xmlelement(name b, id))) from tree where parent = c.id) columns v int path '.') x"),
                ("set in the output", "", "select c.id, generate_series(1, (select count(*) from o where o.customer = c.id)) from c"),
                ("array", "", "select c.id, u from c, lateral unnest(array(select o.id from o where o.customer = c.id)) u"),
            ] {
                if !setting.isEmpty { _ = try await writer.run(setting, rowLimit: 1) }
                let text = try #require(try await value("explain (analyze, verbose, format json) " + sql, writer))
                let steps = all(try PostgresPlan.steps(fromJSON: text, asking: server))
                _ = try await writer.run(
                    "reset enable_memoize; reset work_mem; reset enable_hashjoin; reset enable_nestloop", rowLimit: 1)
                func loops(_ node: [String: Any]) -> [Double] {
                    [(node["Actual Loops"] as? NSNumber)?.doubleValue ?? -1] + (node["Plans"] as? [[String: Any]] ?? []).flatMap(loops)
                }
                let json = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [[String: Any]])
                let real = loops(try #require(json.first?["Plan"] as? [String: Any]))
                let whole = steps.reduce(0) { $0 + ($1.ownCost ?? 0) }
                #expect(real.count == steps.count && whole > 0 && whole <= (steps[0].cost ?? 0) * 1.001, "\(name)")
                for (step, loops) in zip(steps, real) where (step.ownCost ?? 0) > whole * 0.05 {
                    let runs = step.timesRun ?? 1
                    // One that keeps its rows is made once, and the server counts each reading.
                    if name.hasPrefix("kept"), step.table == nil { continue }
                    // For these two the server itself expects fewer: it does not know how many rows match.
                    if name == "hashed side" || name == "materialized side" {
                        #expect(loops == 1 || runs >= 1000, "\(name): \(step.name) \(runs) of \(loops)")
                    } else {
                        // Here the server knows how many rows there are.
                        let isExact = ["partitions sorted", "partitions hashed", "union sorted", "beside an aggregate", "wide rows", "bitmap filter"].contains(name)
                        let slack = isExact ? 1.15 : 3.3
                        #expect((loops / slack...loops * slack).contains(runs), "\(name): \(step.name) \(runs) of \(loops)")
                    }
                }
                // Each of these spends its time in what a loop or a subquery runs again.
                if ["hashed side", "materialized side", "not in", "memoize lateral", "partitions"].contains(name) {
                    // Comparing with the rows of `not in` is work of the scan.
                    let least = name == "not in" ? 0.7 : 0.9
                    #expect(steps.filter { ($0.timesRun ?? 1) > 1 }.reduce(0) { $0 + ($1.ownCost ?? 0) } > whole * least, "\(name)")
                }
            }
        }
    }

    /// What is done before the first row is paid whole, and only the rest is less.
    @Test func aLimitCutsOnlyWhatComesAfterTheFirstRow() async throws {
        let tables = """
            create table o (id int primary key, customer int, product int, total int);
            insert into o select g, g % 1000 + 1, g % 500 + 1, g % 100 from generate_series(1, 50000) g;
            create index o_customer on o (customer);
            create table big (id int primary key, c int, v int);
            insert into big select g, g % 1000, g % 977 from generate_series(1, 200000) g;
            create index big_c on big (c);
            alter table o set (parallel_workers = 0); alter table big set (parallel_workers = 0);
            analyze o; analyze big;
            """
        try await looking(in: "plan_limit", tables) { (_, looker) async throws in
            for (sql, read, aggregates) in [
                ("with w as materialized (select c, count(*) n from big group by c) select * from o join w on w.c = o.customer join big b on b.id = o.id limit 5", "big", 1),
                ("select * from big where v > (select avg(v) from big) limit 10", "big", 1),
                ("select * from big join (select product, avg(total) av from o group by product) x on x.product = big.c limit 10", "o", 1),
                ("select * from big order by v limit 10", "big", 0),
            ] {
                let plan = try await looker.plan(sql, values: [])
                let steps = all(plan.steps), whole = try #require(plan.steps.first?.cost)
                let sum = steps.reduce(0) { $0 + ($1.ownCost ?? 0) }
                #expect(abs(sum - whole) < whole * 0.01, "\(sql): \(sum) of \(whole)")
                let paid = steps.filter { $0.role == .aggregate || $0.role == .sort || ($0.table == read && $0.role == .scan) }
                #expect(paid.filter { $0.role == .aggregate }.count == aggregates)
                #expect(paid.reduce(0) { $0 + ($1.ownCost ?? 0) } > whole * 0.99, "\(sql)")
            }
        }
    }

    /// The step's cost then has the subquery in it for each row, which the
    /// server found dearer than a hash and does not run. It does not say how much that is.
    @Test func aStepWithTheCostOfAPlanNotTakenShowsNone() async throws {
        let tables = """
            create table c (id int primary key, a int);
            insert into c select g, g % 7 from generate_series(1, 1000) g;
            create table o (id int primary key, customer int, total int);
            insert into o select g, g % 1000 + 1, g % 100 from generate_series(1, 50000) g;
            create index o_customer on o (customer);
            analyze c; analyze o;
            """
        try await looking(in: "plan_not_taken", tables) { (_, looker) async throws in
            var steps = all(try await looker.plan(
                "select id from c where a = 3 or exists (select 1 from o where o.customer = c.id and o.total = 5)", values: []).steps)
            #expect(steps.map(\.table) == ["c", "o"] && steps[0].ownCost == nil && steps[1].timesRun == nil)
            #expect(steps[1].ownCost == steps[1].cost)
            // One that is always hashed is in the cost as it is.
            steps = all(try await looker.plan("select id from c where id not in (select customer from o)", values: []).steps)
            #expect(steps.allSatisfy { $0.ownCost != nil })
        }
    }

    /// Versions 12 and 13 list two plans, and run the cheaper one. These are
    /// the costs that 12 gives.
    @Test func onlyOneOfTwoPlansForASubqueryIsCharged() throws {
        func plan(rows: Int, cost: Double) throws -> [QueryPlan.Step] {
            try steps("""
                {"Node Type": "Seq Scan", "Alias": "c", "Startup Cost": 0, "Total Cost": \(cost), "Plan Rows": \(rows),
                 "Output": ["c.id", "(alternatives: SubPlan 1 or hashed SubPlan 2)"], "Plans": [
                  {"Node Type": "Index Only Scan", "Parent Relationship": "SubPlan", "Subplan Name": "SubPlan 1", "Alias": "o",
                   "Startup Cost": 0.29, "Total Cost": 189.10, "Plan Rows": 50, "Index Cond": "(o.customer = c.id)"},
                  {"Node Type": "Seq Scan", "Parent Relationship": "SubPlan", "Subplan Name": "SubPlan 2", "Alias": "o_1",
                   "Startup Cost": 0, "Total Cost": 771, "Plan Rows": 50000}]}
                """)
        }
        let hashed = try plan(rows: 1000, cost: 4082.20)
        #expect(hashed.map(\.timesRun) == [nil, nil, nil])
        #expect(hashed[1].ownCost == nil && hashed[1].totalRows == nil && hashed[2].ownCost == 771)
        #expect((hashed[0].ownCost ?? 100) < 20)
        let each = try plan(rows: 10, cost: 57)
        #expect(each[1].timesRun == 10 && (each[1].ownCost ?? 0) > 40 && each[2].ownCost == nil)
    }

    /// Version 12 writes a count from the loop's outer side as `$0`, as it does a parameter.
    @Test func aValueWithoutANameIsTakenFromTheLoop() throws {
        func runs(_ output: String, parameters: Int = 0) throws -> Double? {
            try all(PostgresPlan.steps(fromJSON: """
                [{"Plan": {"Node Type": "Nested Loop", "Plan Rows": 30, "Plans": [
                  {"Node Type": "Aggregate", "Parent Relationship": "Outer", "Plan Rows": 30, "Output": ["c.id", "\(output)"]},
                  {"Node Type": "Aggregate", "Parent Relationship": "Inner", "Plan Rows": 1, "Plans": [
                    {"Node Type": "Index Scan", "Parent Relationship": "InitPlan", "Subplan Name": "InitPlan 1 (returns $2)", "Plan Rows": 1,
                     "Index Cond": "(big.c < $1)"},
                    {"Node Type": "Seq Scan", "Parent Relationship": "Outer", "Plan Rows": 1, "Filter": "(p.k > $2)"}]}]}}]
                """, asking: .init(parameters: parameters)))[3].timesRun
        }
        #expect(try runs("count(*)") == 30)
        #expect(try runs("count(*)", parameters: 1) == nil)
        #expect(try runs("c.a") == nil)
    }

    /// However many partitions there are. One lookup for each took minutes on a slow network.
    @Test func theRowsOfAllTablesAreAskedForAtOnce() throws {
        func scan(_ name: String, _ more: String = "") -> String {
            """
            {"Node Type": "Seq Scan", "Parent Relationship": "Member", "Schema": "s", "Relation Name": "\(name)", "Alias": "\(name)",
             "Total Cost": 5000, "Plan Rows": 30, "Filter": "((SubPlan 1) AND (SubPlan 2))"\(more)}
            """
        }
        func subquery(_ number: Int) -> String {
            """
            {"Node Type": "Result", "Parent Relationship": "SubPlan", "Subplan Name": "SubPlan \(number)", "Total Cost": 1, "Plan Rows": 1}
            """
        }
        let json = """
            [{"Plan": {"Node Type": "Append", "Total Cost": 10000, "Plan Rows": 60, "Plans": [
              \(scan("a", ", \"Plans\": [\(subquery(1)), \(subquery(2))]")), \(scan("b"))]}}]
            """
        var asked: [Set<PostgresPlan.Table>] = []
        let server = PostgresPlan.Server(
            aggregates: {
                Issue.record("This plan needs no aggregates.")
                return nil
            },
            rows: { tables in
                asked.append(tables)
                return [.init(schema: "s", name: "a"): 100, .init(schema: "s", name: "b"): 200]
            })
        let steps = all(try PostgresPlan.steps(fromJSON: json, asking: server))
        #expect(asked == [[.init(schema: "s", name: "a"), .init(schema: "s", name: "b")]])
        #expect(steps.filter { $0.name == "Result" }.map(\.timesRun) == [300, 300])
        // Stopped by the user, it asks for no more and gives no plan.
        let stopped = PostgresPlan.Server(rows: { _ in throw DatabaseError(kind: .canceled, message: "") })
        #expect(throws: DatabaseError.self) { try PostgresPlan.steps(fromJSON: json, asking: stopped) }
    }

    @Test func aSubqueryRunsNoMoreOftenThanAnyKindOfTableHasRows() async throws {
        let file = NSTemporaryDirectory() + "ttyrant-plan-\(UUID().uuidString).csv"
        defer { try? FileManager.default.removeItem(atPath: file) }
        let parts = (0..<100).map { #"create table "Part \#($0)" partition of parts for values with (modulus 100, remainder \#($0));"# }.joined()
        let tables = """
            create table st (id int primary key, active boolean);
            insert into st select g, g % 2 = 0 from generate_series(1, 20) g;
            create table wide (id int, s int, t text);
            alter table wide alter t set storage plain;
            insert into wide select g, g % 20 + 1, repeat('x', 1500) from generate_series(1, 5000) g;
            create materialized view kept as select * from wide;
            alter materialized view kept alter t set storage plain;
            refresh materialized view kept;
            copy wide to '\(file)' with (format csv);
            create extension file_fdw;
            create server plan_files foreign data wrapper file_fdw;
            create foreign table away (id int, s int, t text) server plan_files options (filename '\(file)', format 'csv');
            create table parts (id int, s int, t text) partition by hash (id);
            \(parts)
            insert into parts select * from wide;
            analyze; analyze away;
            """
        try await looking(in: "plan_kinds", tables) { (_, looker) async throws in
            for table in ["wide", "kept", "away", "parts"] {
                let steps = all(try await looker.plan("select id from \(table) where (select active from st where st.id = \(table).s)", values: []).steps)
                let runs = steps.first { $0.table == "st" }?.timesRun ?? 1
                #expect((4990...5010).contains(runs), "\(table): \(runs)")
            }
        }
    }

    /// The server is asked what is an aggregate. Without an answer, any function counts as one.
    @Test func aSubqueryBesideAnAggregateIsNotInIt() throws {
        func runs(_ output: String, _ server: PostgresPlan.Server) throws -> Double? {
            try all(PostgresPlan.steps(fromJSON: """
                [{"Plan": {"Node Type": "Aggregate", "Strategy": "Hashed", "Plan Rows": 10, "Output": ["\(output)"], "Plans": [
                  {"Node Type": "Seq Scan", "Parent Relationship": "Outer", "Plan Rows": 500},
                  {"Node Type": "Result", "Parent Relationship": "SubPlan", "Subplan Name": "SubPlan 1", "Plan Rows": 1}]}}]
                """, asking: server)).last?.timesRun
        }
        let server = PostgresPlan.Server(aggregates: { ["sum", "My agg"] })
        for output in ["round((sum(o.v) / (SubPlan 1)), 2)", "(sum(o.v) + (SubPlan 1))", "concat('sum(', (SubPlan 1))", "(SubPlan 1)"] {
            #expect(try runs(output, server) == 10, "\(output)")
        }
        for output in [
            "sum((SubPlan 1))", "sum(round((SubPlan 1)))", #"x.\"My agg\"((SubPlan 1))"#, "sum(o.v) FILTER (WHERE ((SubPlan 1) > 4))",
            "mode() WITHIN GROUP (ORDER BY ((SubPlan 1)))",
        ] { #expect(try runs(output, server) == 500, "\(output)") }
        #expect(try runs("round((SubPlan 1))", .init()) == 500)
        #expect(try runs("(sum(o.v) + (SubPlan 1))", .init()) == 10)
    }

    /// A plan is made with every schema of the session it is made for.
    @Test func aLookingConnectionTakesAWholeSearchPath() async throws {
        try await looking(in: "path_one", "create table first_here (x int)") { writer, looker in
            _ = try await writer.run(
                "create schema path_two; create table path_two.second_here (x int); set search_path = path_one, path_two, nowhere",
                rowLimit: 1)
            #expect(await writer.schemaPath() == ["path_one", "path_two"])
            // Another session cannot read this one's temporary tables.
            _ = try await writer.run(
                "create temp table own (x int); set search_path = path_one, pg_temp, path_two", rowLimit: 1)
            #expect(await writer.schemaPath() == ["path_one", "path_two"])
            await #expect(throws: DatabaseError.self) { try await looker.plan("select * from second_here", values: []) }
            try await looker.setSchemas(["path_one", "path_two"])
            #expect(try await looker.plan("select * from second_here", values: []).steps.first?.table == "second_here")
            #expect(try await looker.plan("select * from first_here", values: []).steps.first?.table == "first_here")
            // A later one that only the other session has does not keep the rest from being planned.
            try await looker.setSchemas(["path_one", "path_nowhere", "path_two"])
            #expect(try await looker.plan("select * from first_here, second_here", values: []).steps.count == 1)
            await #expect(throws: DatabaseError.self) { try await looker.setSchemas(["path_nowhere", "path_one"]) }
            _ = try await writer.run("drop schema path_two cascade", rowLimit: 1)
        }
    }

    /// Runs `sql` in a new schema, then `test` with a connection that may do
    /// anything and one held to looking, both on that schema.
    private func looking(
        in schema: String, ofDatabase database: String? = nil, limits: ReadLimits = ReadLimits(), _ sql: String,
        _ test: (_ writer: any DatabaseConnection, _ looker: any DatabaseConnection) async throws -> Void
    ) async throws {
        var settings = try #require(TestServer.shared).settings
        if let database {
            let maker = try await driver.connect(settings)
            _ = try await maker.run("create database \(database)", rowLimit: 1)
            await maker.close()
            settings["dbname"] = database
        }
        let writer = try await driver.connect(settings)
        _ = try await writer.run("create schema \(schema); set search_path = \(schema); \(sql)", rowLimit: 1)
        let looker = try await driver.connect(settings)
        try await looker.restrict(to: limits)
        try await looker.setSchema(schema)
        do { try await test(writer, looker) } catch {
            await looker.close()
            await writer.close()
            throw error
        }
        await looker.close()
        await writer.close()
    }

    private func all(_ steps: [QueryPlan.Step]) -> [QueryPlan.Step] { steps.flatMap { [$0] + all($0.steps) } }

    private func value(_ sql: String, _ connection: any DatabaseConnection) async throws -> String? {
        try await connection.run(sql, rowLimit: 1).last?.rows.first?.first ?? nil
    }

    private let orders = """
        create table orders (id int primary key, customer int, email text);
        insert into orders select g, g % 1000, 'ann@example.com' from generate_series(1, 20000) g;
        create index orders_customer on orders (customer); analyze orders;
        """

    @Test func aPlanNamesItsTablesAndIndexes() async throws {
        try await looking(in: "plan_names", orders) { (_, looker) async throws in
            let plan = try await looker.plan("select * from orders o where customer = 7 order by email", values: [])
            #expect(!plan.dependsOnValues)
            let steps = all(plan.steps)
            #expect(steps.first?.role == .sort)
            let lookup = try #require(steps.first { $0.index != nil })
            #expect(lookup.role == .indexLookup && lookup.index == "orders_customer")
            let table = try #require(steps.first { $0.table != nil })
            #expect(table.table == "orders" && table.schema == "plan_names")
            #expect((table.rowCount ?? 0) > 5 && (table.rowCount ?? 0) < 60 && (table.cost ?? 0) > 0)
            #expect(steps.contains { $0.details.contains { $0.label == "Index Cond" && $0.value.contains("customer = 7") } })

            let scan = try await looker.plan("select * from orders where email = 'x'", values: [])
            #expect(all(scan.steps).contains { $0.role == .scan && $0.table == "orders" })
            let count = try await looker.plan("select count(*) from orders a join orders b on a.customer = b.id", values: [])
            #expect(Set(all(count.steps).map(\.role)).isSuperset(of: [.aggregate, .join]))
        }
    }

    /// Planned for any value, and not for one that stands in for it.
    @Test func parametersNeedNoValues() async throws {
        try await looking(in: "plan_params", orders) { (_, looker) async throws in
            let plan = try await looker.plan("select * from orders where customer = $1 and id > $2 limit $3", values: [])
            #expect(!plan.dependsOnValues)
            #expect(all(plan.steps).contains { $0.index == "orders_customer" })
            #expect(all(plan.steps).contains { $0.details.contains { $0.value.contains("customer = $1") } })
            // Again on the same connection, after one that failed too.
            await #expect(throws: DatabaseError.self) { try await looker.plan("select * from nothing", values: []) }
            #expect(try await looker.plan("select $1::int", values: []).steps.count == 1)
        }
    }

    @Test func aChangeIsPlannedAndNotMade() async throws {
        try await looking(in: "plan_changes", orders) { (writer, looker) async throws in
            for sql in ["update orders set email = $1 where id = $2", "delete from orders", "insert into orders values (0, 0, '')"] {
                #expect(try await looker.plan(sql, values: []).steps.first?.table == "orders")
            }
            #expect(try await value("select count(*) from orders where email = 'ann@example.com'", writer) == "20000")
        }
    }

    @Test func oneStatementOnlyAndNoneIsRun() async throws {
        try await looking(in: "plan_single", orders) { (writer, looker) async throws in
            for sql in [
                "select 1; delete from orders", "analyze orders", "explain analyze delete from orders",
                "analyze delete from orders", "(analyze) delete from orders", "commit", "vacuum orders", "",
                "set default_transaction_read_only = off", "drop table orders",
            ] {
                let error = await #expect(throws: DatabaseError.self, "\(sql)") { try await looker.plan(sql, values: []) }
                #expect(error?.isMessageFreeOfValues == true || error?.messageForReview != nil, "\(sql)")
            }
            #expect(try await value("select count(*) from orders", writer) == "20000")
            let error = await #expect(throws: DatabaseError.self) { try await looker.plan("select * form orders", values: []) }
            #expect(error?.code == "42601" && error?.message.contains("syntax error") == true && error?.position != nil)
            #expect(error?.messageForReview == "It has a syntax error, at “form orders”.")
        }
    }

    /// Planning runs functions that are said to be immutable.
    @Test func aFunctionRunByPlanningCannotWrite() async throws {
        let functions = """
            create function writes(int) returns int volatile language plpgsql as
                $$ begin insert into orders values (-1, 0, ''); return $1; end $$;
            create function hides(int) returns int immutable language plpgsql as $$ begin return writes($1); end $$;
            create function unlocks(int) returns int volatile language plpgsql as
                $$ begin perform set_config('transaction_read_only', 'off', true); return writes($1); end $$;
            create function hides_more(int) returns int immutable language plpgsql as $$ begin return unlocks($1); end $$;
            """
        try await looking(in: "plan_writes", orders + functions) { (writer, looker) async throws in
            // It is run, or this would test nothing.
            _ = try await writer.run("begin; explain select * from orders where id = hides(5)", rowLimit: 99)
            #expect(try await value("select count(*) from orders where id = -1", writer) == "1")
            _ = try await writer.run("rollback", rowLimit: 1)
            for name in ["hides", "hides_more"] {
                await #expect(throws: DatabaseError.self) {
                    try await looker.plan("select * from orders where id = \(name)(5)", values: [])
                }
            }
            #expect(try await value("select count(*) from orders where id = -1", writer) == "0")
        }
    }

    @Test func noValueFromARowReachesAReview() async throws {
        let functions = """
            create function email_of(int) returns text immutable language sql as $$ select email from orders where id = $1 $$;
            create function tells(int) returns int immutable language plpgsql as
                $$ begin raise exception using errcode = '42501', message = email_of($1); end $$;
            """
        try await looking(in: "plan_leaks", orders + functions) { (_, looker) async throws in
            func json(_ value: some Encodable) throws -> String { String(decoding: try JSONEncoder().encode(value), as: UTF8.self) }
            let plan = try await looker.plan("select * from orders where email = email_of(7)", values: [])
            #expect(try json(plan).contains(secret))
            #expect(!(try json(ReviewPlan(connection: "", plan: plan)).contains(secret)))
            // A failed cast quotes the row, and a function can say anything under any code.
            for condition in ["id = email_of(7)::int", "id = tells(7)"] {
                let error = try #require(
                    await #expect(throws: DatabaseError.self) {
                        try await looker.plan("select * from orders where \(condition)", values: [])
                    })
                #expect(error.message.contains(secret))
                #expect(!(try json(ReviewError(connection: "", error)).contains(secret)))
            }
        }
    }

    /// Reading an array of a type with a check runs the check, before
    /// anything is planned. Only a function's own error says that one ran.
    @Test func noValueFromARowReachesAReviewWhileAStatementIsParsed() async throws {
        let types = """
            create function email_of(int) returns text language plpgsql as
                $$ begin return (select email from orders where id = $1); end $$;
            create function tells(text) returns boolean language plpgsql as
                $$ begin raise exception using errcode = '42601', message = email_of(7); end $$;
            create domain told as text check (tells(value));
            create domain cast_wrongly as text check (email_of(7)::int > 0);
            create domain no_operator as text check (email_of(7)::regoper is not null);
            """
        try await looking(in: "plan_parse_leaks", orders + types) { (_, looker) async throws in
            for type in ["told", "cast_wrongly", "no_operator"] {
                let error = try #require(
                    await #expect(throws: DatabaseError.self) { try await looker.plan("select '{x}'::\(type)[]", values: []) })
                #expect(error.message.contains("ann@example"), "\(type)")
                let review = ReviewError(connection: "", error)
                #expect(!String(decoding: try JSONEncoder().encode(review), as: UTF8.self).contains("ann@example"), "\(type)")
            }
            let error = await #expect(throws: DatabaseError.self) { try await looker.plan("select emial from orders", values: []) }
            #expect(error?.messageForReview == "There is no such column, at “emial from orders”.")
        }
    }

    /// Its partitions are those for any value, and not the ones for null.
    @Test func aPlanForAnyValueKeepsItsPartitions() async throws {
        let parted = """
            create table parted (a int, b int) partition by range (a);
            create table parted_1 partition of parted for values from (0) to (10);
            create table parted_2 partition of parted for values from (10) to (20);
            """
        try await looking(in: "plan_parted", parted) { (writer, looker) async throws in
            let version = Int(try await value("show server_version_num", writer) ?? "") ?? 0
            let plan = try await looker.plan("select * from parted where a = $1", values: [])
            let read = Set(all(plan.steps).compactMap(\.table))
            if version >= 160000 {
                #expect(read == ["parted_1", "parted_2"] && !plan.dependsOnValues)
            } else {
                #expect(read.count < 2 && plan.dependsOnValues)
            }
            #expect(try await !looker.plan("select * from parted where b = $1", values: []).dependsOnValues)
        }
    }

    /// One in the schema a plan is made in goes before the server's own.
    @Test func aFunctionNamedAsTheServersOwnIsNotRun() async throws {
        let functions = ["cardinality(regtype[]) returns int", "quote_ident(text) returns text", "current_setting(text) returns text"].map {
            "create function \($0) language plpgsql as $$ begin raise exception 'it ran'; end $$;"
        }.joined()
        try await looking(in: "plan_shadows", orders + functions) { (_, looker) async throws in
            #expect(all(try await looker.plan("select * from orders where id = $1", values: []).steps).contains { $0.table == "orders" })
            #expect(try await looker.statistics(of: CatalogObject(kind: .table, name: "orders")).rowCount == 20000)
        }
    }

    /// Parsing can run a function that lifts the limits the plan is made under.
    @Test func aLimitLiftedWhileParsingIsSetAgain() async throws {
        let lifts = """
            create function lifts(text) returns boolean language plpgsql as
                $$ begin perform set_config('statement_timeout', '0', true); return true; end $$;
            create domain lifting as text check (lifts(value));
            create function slow(int) returns int immutable language plpgsql as $$ begin perform pg_sleep(8); return $1; end $$;
            """
        try await looking(in: "plan_lifts", limits: ReadLimits(seconds: 1), orders + lifts) { (_, looker) async throws in
            for condition in ["id = slow(5)", "id = slow(5) and customer = $1"] {
                let error = await #expect(throws: DatabaseError.self) {
                    try await looker.plan("select '{x}'::lifting[] from orders where \(condition)", values: [])
                }
                #expect(error?.message == "It was stopped after 1 second.", "\(condition)")
            }
        }
    }

    @Test func aParameterOfATypeWithoutNull() async throws {
        let types = """
            create domain filled as int not null; create domain checked as int check (value is not null);
            create table strict (a filled, b checked);
            """
        try await looking(in: "plan_filled", types) { (writer, looker) async throws in
            let version = Int(try await value("show server_version_num", writer) ?? "") ?? 0
            for column in ["a", "b"] {
                let sql = "insert into strict (\(column)) values ($1)"
                if version >= 160000 {
                    #expect(try await looker.plan(sql, values: []).steps.first?.table == "strict")
                } else {
                    let error = await #expect(throws: DatabaseError.self) { try await looker.plan(sql, values: []) }
                    #expect(error?.isMessageFreeOfValues == true && error?.message.contains("refuses null") == true)
                }
            }
        }
    }

    @Test func anIndexThatWasNotFinishedIsNotInUse() async throws {
        try await looking(in: "plan_index", orders) { (writer, looker) async throws in
            await #expect(throws: DatabaseError.self) {
                try await writer.run("create unique index concurrently broken on orders (customer)", rowLimit: 1)
            }
            let table = CatalogObject(kind: .table, schema: "plan_index", name: "orders")
            let description = try await looker.describe(table)
            let review = ReviewTable(connection: "", table: table, description: description, statistics: .init())
            #expect(Dictionary(uniqueKeysWithValues: review.indexes.map { ($0.name, $0.isInUse) })
                == ["broken": false, "orders_customer": true, "orders_pkey": true])
        }
    }

    /// What parsing runs can change where a string ends, and so how many statements there are.
    @Test func aStatementThatChangesHowItIsReadIsNotPlanned() async throws {
        let types = """
            create function turns(text) returns boolean language plpgsql as
                $$ begin perform set_config('standard_conforming_strings', 'off', false); return true; end $$;
            create domain turning as text check (turns(value));
            """
        try await looking(in: "plan_reads", orders + types) { (writer, looker) async throws in
            let sql = #"select '{x}'::turning[], '\', '; commit; delete from orders; --'"#
            let error = await #expect(throws: DatabaseError.self) { try await looker.plan(sql, values: []) }
            #expect(error?.message == "This statement changes settings, and is not planned.")
            #expect(try await value("select count(*) from orders", writer) == "20000")
        }
    }

    @Test func planningEndsAtItsLimits() async throws {
        let slow = """
            create function slow(int) returns int immutable language plpgsql as $$ begin perform pg_sleep(20); return $1; end $$;
            """
        try await looking(in: "plan_limits", limits: ReadLimits(seconds: 1, lockSeconds: 1), orders + slow) { (writer, looker) async throws in
            let late = await #expect(throws: DatabaseError.self) {
                try await looker.plan("select * from orders where id = slow(5)", values: [])
            }
            #expect(late?.kind == .query && late?.message == "It was stopped after 1 second.")
            #expect(late?.isMessageFreeOfValues == true)
        }
        try await looking(in: "plan_locks", limits: ReadLimits(seconds: 15, lockSeconds: 1), orders) { (writer, looker) async throws in
            _ = try await writer.run("begin; lock table orders in access exclusive mode", rowLimit: 1)
            let table = CatalogObject(kind: .table, name: "orders")
            let plan = await #expect(throws: DatabaseError.self) { try await looker.plan("select * from orders", values: []) }
            let size = await #expect(throws: DatabaseError.self) { try await looker.statistics(of: table) }
            for error in [plan, size] {
                #expect(error?.message == "The table is locked. It was given up after 1 second.")
                #expect(error?.isMessageFreeOfValues == true)
            }
            _ = try await writer.run("rollback", rowLimit: 1)
            #expect(try await looker.statistics(of: table).rowCount == 20000)
        }
    }

    @Test func aPlanCanBeStopped() async throws {
        let slow = """
            create function slow(int) returns int immutable language plpgsql as $$ begin perform pg_sleep(20); return $1; end $$;
            """
        try await looking(in: "plan_stop", limits: ReadLimits(seconds: 15), orders + slow) { (_, looker) async throws in
            let planning = Task { try await looker.plan("select * from orders where id = slow(5)", values: []) }
            try await Task.sleep(for: .milliseconds(300))
            planning.cancel()
            let error = await #expect(throws: DatabaseError.self) { try await planning.value }
            #expect(error?.kind == .canceled)
            // Before its first statement: no other one runs.
            let early = Task {
                while !Task.isCancelled { await Task.yield() }
                return try await looker.plan("select * from orders where id = slow(5)", values: [])
            }
            early.cancel()
            let start = ContinuousClock.now
            let stopped = await #expect(throws: DatabaseError.self) { try await early.value }
            #expect(stopped?.kind == .canceled && ContinuousClock.now - start < .seconds(5))
            #expect(try await looker.plan("select 1", values: []).steps.count == 1)
        }
    }

    /// Whoever looks holds nothing else: what is for looking refuses to run,
    /// and what may run refuses to look.
    @Test func lookingAndRunningAreApart() async throws {
        try await looking(in: "plan_apart", orders) { (writer, looker) async throws in
            await #expect(throws: DatabaseError.self) { try await looker.run("select 1", rowLimit: 1) }
            await #expect(throws: DatabaseError.self) { try await looker.maintain("analyze orders") { _ in } }
            await #expect(throws: DatabaseError.self) {
                try await looker.fetch("select 1", batchSize: 1, limit: 1) { _, _ in true }
            }
            await #expect(throws: DatabaseError.self) { try await writer.plan("select 1", values: []) }
            await #expect(throws: DatabaseError.self) {
                try await writer.statistics(of: CatalogObject(kind: .table, name: "orders"))
            }
            #expect(try await looker.describe(CatalogObject(kind: .table, name: "orders")).columns.count == 3)
        }
    }

    @Test func aTablesSizeAndRows() async throws {
        let tables = orders + """
            create table empty (a int); create table uncounted (a int) with (autovacuum_enabled = off);
            insert into uncounted select generate_series(1, 100);
            create table grown (a int) with (autovacuum_enabled = off);
            insert into grown select generate_series(1, 1000); analyze grown;
            insert into grown select generate_series(1, 9000);
            create table parted (a int) partition by range (a);
            create table parted_1 partition of parted for values from (0) to (500);
            create table parted_2 partition of parted for values from (500) to (5000) partition by range (a);
            create table parted_2a partition of parted_2 for values from (500) to (5000);
            insert into parted select generate_series(1, 3000); analyze parted;
            create view seen as select * from orders;
            """
        try await looking(in: "sizes", tables) { (writer, looker) async throws in
            func statistics(_ name: String, _ kind: CatalogObject.Kind = .table) async throws -> TableStatistics {
                try await looker.statistics(of: CatalogObject(kind: kind, schema: "sizes", name: name))
            }
            let counted = try await statistics("orders")
            #expect(counted.rowCount == 20000)
            #expect(counted.bytes.map(String.init) == (try await value("select pg_total_relation_size('orders')", writer)))
            #expect(try await statistics("empty") == TableStatistics(rowCount: 0, bytes: 0))
            let uncounted = try await statistics("uncounted")
            #expect(uncounted.rowCount == nil && (uncounted.bytes ?? 0) > 0)
            // Counted before most of its rows came: told by how it has grown.
            let grown = try #require(try await statistics("grown").rowCount)
            #expect(abs(grown - 10000) < 2000)
            let parted = try await statistics("parted")
            #expect(parted.rowCount == 3000 && (parted.bytes ?? 0) > 0)
            #expect(try await statistics("seen", .view) == TableStatistics())
            let missing = await #expect(throws: DatabaseError.self) { try await statistics("nothing") }
            #expect(missing?.isMessageFreeOfValues == true)
        }
    }

    @Test func aSchemasTablesAreListedAtOnce() async throws {
        let tables = orders + """
            create index on orders (customer); comment on table orders is 'What was bought';
            create table empty (a int); create table uncounted (a int) with (autovacuum_enabled = off);
            insert into uncounted select generate_series(1, 100);
            create table parted (a int primary key) partition by range (a);
            create table parted_1 partition of parted for values from (0) to (500);
            create table parted_2 partition of parted for values from (500) to (5000) partition by range (a);
            create table parted_2a partition of parted_2 for values from (500) to (5000);
            insert into parted select generate_series(1, 3000); analyze parted;
            create view seen as select * from orders;
            create foreign data wrapper nowhere; create server far foreign data wrapper nowhere;
            create foreign table distant (a int) server far;
            """
        try await looking(in: "listed", tables) { (writer, looker) async throws in
            await #expect(throws: DatabaseError.self) { try await writer.tables(inSchema: "listed") }
            let list = try await looker.tables(inSchema: "listed")
            #expect(try await looker.tables(inSchema: nil) == list)
            #expect(list.columns.map(\.name) == [
                "Type", "Rows", "Total size", "Table size", "Index size", "Owner", "Partition of", "Comment",
            ])
            #expect(list.columns.map(\.kind) == [.text, .estimate, .bytes, .bytes, .bytes, .text, .text, .text])
            func row(_ name: String) throws -> [String?] { try #require(list.rows.first { $0.table.name == name }).values }
            #expect(list.rows.map(\.table.name) == [
                "distant", "empty", "orders", "parted", "parted_1", "parted_2", "parted_2a", "uncounted",
            ])
            #expect(list.rows.map(\.table.kind) == [.foreignTable] + Array(repeating: .table, count: 7))
            #expect(list.rows.allSatisfy { $0.table.schema == "listed" })

            let bought = try row("orders")
            #expect(bought[0] == "normal" && bought[1] == "20000" && bought[6] == nil && bought[7] == "What was bought")
            for (place, function) in [(2, "pg_total_relation_size"), (3, "pg_table_size"), (4, "pg_indexes_size")] {
                #expect(bought[place] == (try await value("select \(function)('orders')", writer)))
            }
            #expect(bought[5] == (try await value("select current_user", writer)))
            #expect(try row("empty")[1...4] == ["0", "0", "0", "0"])
            #expect(try row("uncounted")[1] == nil)
            #expect(try row("distant")[0...4] == ["foreign", nil, nil, nil, nil])

            // One with partitions has all that they have, at any depth.
            #expect(try row("parted")[0...1] == ["partitioned", "3000"])
            #expect(try row("parted_2")[6] == "parted")
            #expect(try row("parted_2a")[6] == "parted_2")
            let parts = try ["parted_1", "parted_2a"].map { try Int(row($0)[2] ?? "") ?? 0 }
            #expect(parts.allSatisfy { $0 > 0 })
            #expect(try row("parted")[2] == String(parts[0] + parts[1]))

            #expect(try await looker.tables(inSchema: "nothing").rows.isEmpty)
        }
    }

    /// Whoever has it locked, or waits to, would keep all the others from being listed.
    @Test func aLockedTableIsListedWithoutItsSize() async throws {
        let tables = orders + "create table free (a int); create table indexed (a int primary key);"
        try await looking(in: "listed_locks", limits: ReadLimits(seconds: 15, lockSeconds: 1), tables) { (writer, looker) async throws in
            _ = try await writer.run(
                "begin; lock table orders in access exclusive mode; alter index indexed_pkey set (fillfactor = 70); drop table free", rowLimit: 1)
            _ = try await writer.run("reindex index indexed_pkey", rowLimit: 1)
            let list = try await looker.tables(inSchema: "listed_locks")
            #expect(list.rows.map(\.table.name) == ["free", "indexed", "orders"])
            #expect(list.rows.allSatisfy { $0.values[2...4] == [nil, nil, nil] })
            #expect(list.rows[2].values[1] == "20000")
            _ = try await writer.run("rollback", rowLimit: 1)
            #expect(try await looker.tables(inSchema: "listed_locks").rows.allSatisfy { $0.values[2] != nil })
        }
    }

    /// The lock is on the index of where its long values are, not on the table.
    @Test func aTableWithItsLongValuesLockedIsListedWithoutItsSize() async throws {
        let tables = "create table notes (body text); create table other (body text);"
        try await looking(in: "listed_toast", limits: ReadLimits(seconds: 15, lockSeconds: 1), tables) { (writer, looker) async throws in
            _ = try await writer.run("begin; reindex table notes", rowLimit: 1)
            let list = try await looker.tables(inSchema: "listed_toast")
            #expect(list.rows.map(\.table.name) == ["notes", "other"])
            #expect(list.rows[0].values[2...4] == [nil, nil, nil])
            #expect(list.rows[1].values[2...4].allSatisfy { $0 != nil })
            _ = try await writer.run("rollback", rowLimit: 1)
        }
    }

    /// Behind a pooler the server's session outlives ours.
    @Test func nothingIsLeftInTheSession() async throws {
        let connection = try await driver.connect(try #require(TestServer.shared).settings)
        try await connection.restrict(to: ReadLimits(seconds: 3, lockSeconds: 2))
        try await connection.setSchema("pg_catalog")
        _ = try await connection.plan("select $1::int", values: [])
        await #expect(throws: DatabaseError.self) { try await connection.plan("select 1/0", values: []) }
        let postgres = try #require(connection as? PostgresConnection)
        let left = try await postgres.onQueue {
            try postgres.runBlocking(
                """
                select current_setting('statement_timeout'), current_setting('lock_timeout'),
                       current_setting('default_transaction_read_only'), current_setting('plan_cache_mode'),
                       (select count(*) from pg_prepared_statements), current_setting('search_path')
                """, rowLimit: 1)
        }
        #expect(left.first?.rows == [["0", "0", "off", "auto", "0", "\"$user\", public"]])
        #expect(await !connection.isInTransaction())
        await connection.close()
    }
}

/// Changing the rows of a result, against a real server.
@Suite(.enabled(if: TestServer.shared != nil, "no PostgreSQL server: it is not installed, or aPostgresServerStarts says why"))
struct PostgresRowEditingTests {
    /// A connection with a schema of its own first on its path.
    private func connect(_ schema: String, _ setup: String = "") async throws -> any DatabaseConnection {
        let connection = try await PostgresDriver().connect(try #require(TestServer.shared).settings)
        _ = try await connection.run("create schema if not exists \(schema); set search_path = \(schema)", rowLimit: 1)
        if !setup.isEmpty { _ = try await connection.run(setup, rowLimit: 1) }
        return connection
    }

    private func query(_ sql: String, on connection: any DatabaseConnection) async throws -> QueryResult {
        try #require(try await connection.run(sql, rowLimit: 100).last)
    }

    private func editable(_ sql: String, on connection: any DatabaseConnection) async throws -> (rows: [[String?]], in: EditableRows) {
        let result = try await query(sql, on: connection)
        guard case .editable(let rows) = try await connection.editability(of: result) else {
            throw DatabaseError(kind: .query, message: "\(try await connection.editability(of: result))")
        }
        return (result.rows, rows)
    }

    private func reason(_ sql: String, on connection: any DatabaseConnection) async throws -> String? {
        if case .readOnly(let reason) = try await connection.editability(of: try await query(sql, on: connection)) { reason } else { nil }
    }

    private func save(_ changes: [RowChange], _ rows: EditableRows, on connection: any DatabaseConnection) async throws -> SavedRows {
        try await connection.save(try await connection.script(for: changes, in: rows))
    }

    private func failure(_ changes: [RowChange], _ rows: EditableRows, on connection: any DatabaseConnection) async throws -> RowSaveError {
        try #require(await #expect(throws: RowSaveError.self) { _ = try await save(changes, rows, on: connection) })
    }

    @Test func saysWhichRowsCanBeEditedAndWhyNot() async throws {
        let connection = try await connect(
            "edit_which",
            """
            create table t (id int primary key, name text); create view v as select * from t;
            create table bare (a int); create materialized view m as select * from t;
            create table r (x real primary key); create temp table tmp (id int primary key)
            """)
        let rows = try await editable("select upper(name), name as id, id as key from t x where id > 0 order by 1", on: connection).in
        #expect(rows.table == CatalogObject(kind: .table, schema: "edit_which", name: "t"))
        #expect(rows.columns.map { $0?.name } == [nil, "name", "id"])
        #expect(rows.key == [2])
        #expect(try await editable("select * from tmp", on: connection).in.key == [0])

        // The server gives the same description of this as of `select id, name from t`.
        #expect(try await reason("select x.id, y.name from t x join t y on true", on: connection) == "the query joins tables")
        #expect(try await reason("select name from t", on: connection) == "add “id” to the query to edit these rows")
        #expect(try await reason("select * from bare", on: connection) == "“bare” has no primary key or non-null unique key")
        #expect(try await reason("select * from v", on: connection) == "“v” is a view")
        #expect(try await reason("select * from m", on: connection) == "“m” is a materialized view")
        #expect(try await reason("select * from r", on: connection) == "the key of “r” has a type whose values are rounded")
        #expect(try await reason("select oid, relname from pg_catalog.pg_class", on: connection)?.contains("the server's own") == true)
        #expect(try await reason("insert into t values (1, 'a') returning *", on: connection) != nil)
        // In a script, it is the statement of that result that counts.
        #expect(try await editable("select 1; select * from t", on: connection).in.key == [0])
        await connection.close()
    }

    @Test func savesUpdatesDeletesAndNewRowsTogether() async throws {
        let connection = try await connect(
            "edit_all",
            """
            create table t (id int generated by default as identity primary key, "Name" text unique, n int default 7);
            insert into t ("Name", n) values ('a', 1), ('b', 2), ('c', 3)
            """)
        let (rows, table) = try await editable("select * from t order by id", on: connection)
        let script = try await connection.script(
            for: [
                .insert(values: [.init(1, "it's \\ 'new'")]), .insert(values: []),
                .update(row: rows[0], values: [.init(1, "b"), .init(2, "1")]), .delete(row: rows[1]),
                .update(row: rows[2], values: [.init(0, "30"), .init(2, nil)]), .update(row: rows[2], values: [.init(2, "3")]),
            ], in: table)
        #expect(
            script.statements.map(\.sql) == [
                "DELETE FROM edit_all.t WHERE id = 2 RETURNING id, \"Name\", n",
                "UPDATE edit_all.t SET \"Name\" = 'b' WHERE id = 1 RETURNING id",
                "UPDATE edit_all.t SET id = 30, n = NULL WHERE id = 3 RETURNING id",
                "INSERT INTO edit_all.t (\"Name\") VALUES (E'it''s \\\\ ''new''') RETURNING id",
                "INSERT INTO edit_all.t DEFAULT VALUES RETURNING id",
            ])
        #expect(script.statements.map(\.change) == [3, 2, 4, 0, 1])
        #expect(try await connection.save(script).keys == [["4"], ["5"], ["1"], nil, ["30"], ["3"]])
        #expect(
            try await query("select * from t order by id", on: connection).rows == [
                ["1", "b", "1"], ["4", "it's \\ 'new'", "7"], ["5", nil, "7"], ["30", "c", nil],
            ])
        #expect(await !connection.isInTransaction())
        await connection.close()
    }

    @Test func oneBadChangeUndoesThemAll() async throws {
        let connection = try await connect(
            "edit_bad", "create table t (id int primary key, n int check (n < 10)); insert into t values (1, 1), (2, 2), (3, 3)")
        let (rows, table) = try await editable("select * from t order by id", on: connection)
        let error = try await failure(
            [.update(row: rows[0], values: [.init(1, "5")]), .delete(row: rows[1]), .update(row: rows[2], values: [.init(1, "50")])],
            table, on: connection)
        #expect(error.change == 2 && !error.endedTransaction && !error.mayBeSaved)
        // Refused, and not rounded.
        #expect(try await failure([.update(row: rows[0], values: [.init(1, "1.5")])], table, on: connection).change == 0)
        #expect(try await query("select * from t order by id", on: connection).rows == rows)
        #expect(await !connection.isInTransaction())
        await connection.close()
    }

    @Test func aRowThatIsGoneOrChangedOrThereTwiceIsNotTouched() async throws {
        let connection = try await connect(
            "edit_other",
            """
            create table t (id int primary key, a text, b text); create table child () inherits (t);
            insert into t values (1, 'a', 'b'), (2, 'a', 'b'), (3, 'a', 'b')
            """)
        let other = try await connect("edit_other")
        let (rows, table) = try await editable("select * from t order by id", on: connection)
        _ = try await other.run("update t set b = 'theirs' where id = 1; delete from t where id = 2; insert into child values (3, 'a', 'b')", rowLimit: 1)
        let good = RowChange.insert(values: [.init(0, "9")])
        let changed = try await failure([good, .update(row: rows[0], values: [.init(1, "mine")])], table, on: connection)
        #expect(changed.change == 1 && changed.description.hasPrefix("The row has changed"))
        #expect(try await failure([good, .delete(row: rows[1])], table, on: connection).description.contains("no longer there"))
        #expect(try await failure([good, .delete(row: rows[2])], table, on: connection).description.contains("2 rows"))
        #expect(try await query("select * from t where id in (1, 9)", on: connection).rows == [["1", "a", "theirs"]])
        await other.close()
        await connection.close()
    }

    /// The server checks such a key only when the transaction is committed.
    @Test func aCommitThatFailsSavesNothing() async throws {
        let connection = try await connect(
            "edit_commit",
            """
            create table t (id int primary key, parent int references t deferrable initially deferred); insert into t values (1), (2)
            """)
        let (rows, table) = try await editable("select * from t order by id", on: connection)
        let error = try await failure(
            [.delete(row: rows[1]), .update(row: rows[0], values: [.init(1, "9")])], table, on: connection)
        #expect(error.change == nil && error.error.code == "23503" && !error.mayBeSaved)
        #expect(try await query("select * from t order by id", on: connection).rows == rows)
        #expect(await !connection.isInTransaction())
        await connection.close()
    }

    @Test func aTriggerThatDropsTheWriteFailsTheSave() async throws {
        let connection = try await connect(
            "edit_trigger",
            """
            create table t (id int primary key, a text); insert into t values (1, 'a');
            create function skip() returns trigger language plpgsql as $$ begin return null; end $$;
            create trigger s before update on t for each row execute function skip()
            """)
        let (rows, table) = try await editable("select * from t", on: connection)
        let error = try await failure([.update(row: rows[0], values: [.init(1, "b")])], table, on: connection)
        #expect(error.description.contains("0 rows"))
        await connection.close()
    }

    @Test func theUsersTransactionStaysTheirs() async throws {
        let connection = try await connect("edit_open", "create table t (id int primary key, a text); insert into t values (1, 'a')")
        _ = try await connection.run("begin; insert into t values (2, 'theirs')", rowLimit: 1)
        let (rows, table) = try await editable("select * from t order by id", on: connection)
        let error = try await failure(
            [.update(row: rows[0], values: [.init(1, "x")]), .insert(values: [.init(0, "2")])], table, on: connection)
        #expect(error.change == 1 && !error.endedTransaction)
        #expect(await connection.isInTransaction())
        _ = try await save([.update(row: rows[0], values: [.init(1, "b")])], table, on: connection)
        #expect(try await query("select a from t order by id", on: connection).rows == [["b"], ["theirs"]])
        _ = try await connection.run("rollback", rowLimit: 1)
        #expect(try await query("select a from t", on: connection).rows == [["a"]])

        _ = try await connection.run("begin", rowLimit: 1)
        _ = try? await connection.run("select 1/0", rowLimit: 1)
        #expect(try await failure([.delete(row: rows[0])], table, on: connection).description.contains("has failed"))
        await connection.close()
    }

    @Test func aStopWhileWaitingForARowSavesNothing() async throws {
        let connection = try await connect("edit_stop", "create table t (id int primary key, a text); insert into t values (1, 'a')")
        let other = try await connect("edit_stop")
        let (rows, table) = try await editable("select * from t", on: connection)
        _ = try await other.run("begin; update t set a = 'x'", rowLimit: 1)
        let script = try await connection.script(for: [.insert(values: [.init(0, "2")]), .delete(row: rows[0])], in: table)
        let saving = try await waiting(on: connection) { try await connection.save(script) }
        connection.cancel()
        let error = await #expect(throws: RowSaveError.self) { try await saving.value }
        #expect(error?.error.kind == .canceled)
        _ = try await other.run("rollback", rowLimit: 1)
        #expect(try await query("select * from t", on: connection).rows == rows)
        await other.close()
        await connection.close()
    }

    @Test func whatIsTypedIsAValueWhateverItSays() async throws {
        let connection = try await connect(
            "edit_typed",
            """
            create table t (id int primary key, flag boolean, bytes bytea, num numeric, list int[], doc jsonb, at timestamptz, words text);
            insert into t values (1)
            """)
        let typed = ["true", "\\x00ff", "1e3", "{1,2}", "{\"a\": \"'\"}", "2026-01-02 03:04:05+00", "'); drop table t; --"]
        let (rows, table) = try await editable("select * from t", on: connection)
        _ = try await save([.update(row: rows[0], values: typed.enumerated().map { .init($0 + 1, $1) })], table, on: connection)
        let now = try await query("select *, at = '2026-01-02 03:04:05+00' from t", on: connection).rows[0]
        #expect(Array(now[1...5]) == ["t", "\\x00ff", "1000", "{1,2}", "{\"a\": \"'\"}"])
        #expect(now[7] == typed[6] && now[8] == "t")
        // Neither a comment nor a number: the server is asked, and refuses.
        for (column, text) in [(3, "1--"), (3, "--"), (0, "2 or true"), (1, "maybe")] {
            #expect(try await failure([.update(row: Array(now.dropLast()), values: [.init(column, text)])], table, on: connection).change == 0)
        }
        #expect(try await failure([.insert(values: [.init(0, "3"), .init(7, "a\0b")])], table, on: connection).description.contains("NUL"))
        // The empty string is not NULL.
        _ = try await save([.insert(values: [.init(0, "2"), .init(7, "")])], table, on: connection)
        #expect(try await query("select words is null from t where id = 2", on: connection).rows == [["f"]])
        await connection.close()
    }

    /// Runs `setting` at each step from the query to the save: nothing is ever written.
    @Test(arguments: ["set client_encoding = 'LATIN1'", "set datestyle = 'SQL, MDY'", "set time zone 'Asia/Tokyo'", "set intervalstyle = 'iso_8601'"])
    func aSessionThatReadsValuesOtherwiseSavesNothing(_ setting: String) async throws {
        let schema = "edit_session_\(abs(setting.hashValue))"
        let connection = try await connect(
            schema, "create table hol (d date primary key, note text); insert into hol values ('2026-01-02', ''), ('2026-02-01', '')")
        let start = "set client_encoding = 'UTF8'; set datestyle = 'SQL, DMY'; set time zone 'UTC'; set intervalstyle = 'postgres'"
        _ = try await connection.run(start, rowLimit: 1)
        let select = "select * from hol order by hol.d"
        let (rows, table) = try await editable(select, on: connection)
        #expect(rows[0] == ["02/01/2026", ""])
        let change = [RowChange.delete(row: rows[0])]
        let script = try await connection.script(for: change, in: table)
        _ = try await connection.run(setting, rowLimit: 1)
        await #expect(throws: RowSaveError.self) { try await connection.save(script) }
        await #expect(throws: RowSaveError.self) { try await connection.script(for: change, in: table) }
        _ = try await connection.run(start, rowLimit: 1)
        // Set by the same script, after the rows came.
        let result = try #require(try await connection.run("\(select); \(setting)", rowLimit: 10).first)
        guard case .readOnly = try await connection.editability(of: result) else {
            Issue.record("editable")
            return
        }
        _ = try await connection.run(start, rowLimit: 1)
        #expect(try await query(select, on: connection).rows == rows)
        #expect(try await connection.save(script).keys == [nil])
        #expect(try await query(select, on: connection).rows == [rows[1]])
        await connection.close()
    }

    @Test func aSaveCanceledBeforeItStartsSavesNothing() async throws {
        let connection = try await connect("edit_early", "create table t (id int primary key); insert into t values (1)")
        let (rows, table) = try await editable("select * from t", on: connection)
        let script = try await connection.script(for: [.delete(row: rows[0])], in: table)
        let slow = Task { try await connection.run("select pg_sleep(0.5)", rowLimit: 1) }
        try await Task.sleep(for: .milliseconds(100))
        // It waits its turn behind the other.
        let saving = Task { try await connection.save(script) }
        saving.cancel()
        let error = await #expect(throws: RowSaveError.self) { try await saving.value }
        #expect(error?.error.kind == .canceled)
        _ = try? await slow.value
        #expect(try await query("select * from t", on: connection).rows == rows)
        await connection.close()
    }

    /// To lock a row takes the right to update it.
    @Test func whoMayOnlyDeleteCanDelete() async throws {
        let owner = try await connect(
            "edit_rights",
            """
            create table granted (id int primary key, a text); insert into granted values (1, 'a'), (2, 'b');
            create table secured (id int primary key, a text); insert into secured values (1, 'a'), (2, 'b');
            alter table secured enable row level security; create policy s on secured for select using (true);
            create policy d on secured for delete using (id = 1);
            create role edit_deleter login; grant usage on schema edit_rights to edit_deleter;
            grant select, delete on granted to edit_deleter; grant select, update, delete on secured to edit_deleter
            """)
        var settings = try #require(TestServer.shared).settings
        settings["user"] = "edit_deleter"
        let connection = try await PostgresDriver().connect(settings)
        for name in ["granted", "secured"] {
            let (rows, table) = try await editable("select * from edit_rights.\(name) order by id", on: connection)
            _ = try await owner.run("update edit_rights.\(name) set a = 'theirs' where id = 1", rowLimit: 1)
            let changed = try await failure([.delete(row: rows[0])], table, on: connection)
            #expect(changed.description.hasPrefix("The row has changed"))
            _ = try await save([.delete(row: ["1", "theirs"])], table, on: connection)
            #expect(try await query("select * from edit_rights.\(name)", on: owner).rows == [["2", "b"]])
        }
        let (rows, table) = try await editable("select * from edit_rights.secured", on: connection)
        #expect(try await failure([.delete(row: rows[0])], table, on: connection).description.contains("cannot be deleted"))
        // Nor when a delete before it went through: the row is still there.
        _ = try await owner.run("insert into edit_rights.secured values (1, 'a')", rowLimit: 1)
        #expect(
            try await failure([.delete(row: ["1", "a"]), .delete(row: rows[0])], table, on: connection).description
                .contains("cannot be deleted"))
        #expect(try await query("select count(*) from edit_rights.secured", on: owner).rows == [["2"]])
        await connection.close()
        _ = try await owner.run("drop schema edit_rights cascade; drop role edit_deleter", rowLimit: 1)
        await owner.close()
    }

    /// Types and operators that are not on the search path.
    @Test func keysOfOtherTypesAreFound() async throws {
        let connection = try await connect("edit_types", "create schema edit_ext")
        let hasLtree = (try? await connection.run("create extension ltree schema edit_ext", rowLimit: 1)) != nil
        let hasCitext = (try? await connection.run("create extension citext schema edit_ext", rowLimit: 1)) != nil
        _ = try await connection.run(
            """
            create type edit_ext.pair as (a int, b text); create type edit_ext.mood as enum ('ok', 'bad');
            create domain edit_ext.code as text check (value <> ''); create domain edit_ext.feeling as edit_ext.mood;
            create domain edit_ext.inner_feeling as edit_ext.feeling; create domain edit_ext.short as char(3);
            create domain edit_ext.number as int; create domain edit_ext.list as int[]; create domain edit_ext.rough as real
            """, rowLimit: 1)
        let keys = [("pair", "(1,x)", "(2,y)"), ("mood", "ok", "bad"), ("code", "a", "b"), ("feeling", "ok", "bad"), ("inner_feeling", "ok", "bad"),
            ("short", "abc", "xyz"), ("number", "1", "2"), ("list", "{1,2}", "{3}")]
            + (hasLtree ? [("ltree", "a.b", "a.c")] : []) + (hasCitext ? [("citext", "A", "b")] : [])
        for (type, old, new) in keys {
            _ = try await connection.run(
                "create table k_\(type) (k edit_ext.\(type) primary key, a text); insert into k_\(type) values ('\(old)', 'a')", rowLimit: 1)
            let (rows, table) = try await editable("select * from k_\(type)", on: connection)
            #expect(try await save([.update(row: rows[0], values: [.init(0, new), .init(1, "b")])], table, on: connection).keys == [[new]])
            _ = try await save([.delete(row: [new, "b"])], table, on: connection)
            #expect(try await query("select * from k_\(type)", on: connection).rows.isEmpty)
        }
        _ = try await connection.run(
            """
            create table k_rough (k edit_ext.rough primary key); create table k_name (k regclass primary key, a text);
            insert into k_name values ('pg_class', 'a')
            """, rowLimit: 1)
        #expect(try await reason("select * from k_rough", on: connection)?.contains("rounded") == true)
        #expect(try await reason("select * from k_name", on: connection)?.contains("search path") == true)
        #expect(hasLtree && hasCitext, "the server has no contrib extensions: ltree and citext were not tried")
        _ = try await connection.run("drop schema edit_types cascade; drop schema edit_ext cascade", rowLimit: 1)
        await connection.close()
    }

    @Test func aDeleteThatTakesAnotherChangedRowAlongFailsTheSave() async throws {
        let connection = try await connect(
            "edit_cascade",
            """
            create table n (id int primary key, parent int references n on delete cascade, name text);
            insert into n values (1, null, 'a'), (2, 1, 'b')
            """)
        let (rows, table) = try await editable("select * from n order by id", on: connection)
        let error = try await failure([.delete(row: rows[0]), .update(row: rows[1], values: [.init(2, "x")])], table, on: connection)
        #expect(error.change == 1)
        #expect(try await query("select * from n order by id", on: connection).rows == rows)
        await connection.close()
    }

    @Test func aRowAndItsChildAreDeletedTogether() async throws {
        let connection = try await connect(
            "edit_family",
            """
            create table t (id int primary key, parent int, foreign key (parent) references t (id) on delete cascade);
            insert into t values (1, null), (2, 1), (3, 2), (4, null)
            """)
        let other = try await connect("edit_family")
        let (rows, table) = try await editable("select * from t order by id", on: connection)
        // One that someone else took is still missed, though it comes after a delete.
        _ = try await other.run("delete from t where id = 4", rowLimit: 1)
        #expect(try await failure(rows.map { .delete(row: $0) }, table, on: connection).change == 3)
        #expect(try await query("select * from t order by id", on: connection).rows == Array(rows[..<3]))
        #expect(try await save(rows[..<3].map { .delete(row: $0) }, table, on: connection).keys == [nil, nil, nil])
        #expect(try await query("select * from t", on: connection).rows.isEmpty)
        await other.close()
        await connection.close()
    }

    @Test func childrenAreDeletedBeforeTheirParents() async throws {
        let connection = try await connect(
            "edit_order_rules",
            """
            create table plain (id int primary key, parent int, foreign key (parent) references plain (id));
            insert into plain values (1, null), (2, 1), (3, 2);
            create table nulls (id int primary key, parent int, foreign key (parent) references nulls (id) on delete set null);
            insert into nulls values (1, null), (2, 1), (3, 2);
            create table falls (id int primary key, parent int, foreign key (parent) references falls (id) on delete cascade);
            insert into falls values (1, null), (2, 1), (3, 2);
            """)
        for name in ["plain", "nulls", "falls"] {
            let (rows, table) = try await editable("select * from \(name) order by id", on: connection)
            let script = try await connection.script(for: rows.map { .delete(row: $0) }, in: table)
            // What cascades goes either way, and stays as it was staged.
            #expect(script.statements.map(\.change) == (name == "falls" ? [0, 1, 2] : [2, 1, 0]))
            #expect(try await connection.save(script).keys == [nil, nil, nil])
            #expect(try await query("select * from \(name)", on: connection).rows.isEmpty)
        }
        await connection.close()
    }

    @Test func childrenAreFoundByAnyKeyOfTheTable() async throws {
        let connection = try await connect(
            "edit_order_keys",
            """
            create table pair (a int, b int, up_a int, up_b int, primary key (a, b),
              foreign key (up_a, up_b) references pair (a, b));
            insert into pair values (1, 1, null, null), (1, 2, 1, 1), (2, 1, 1, 2);
            create table code (id int primary key, code text unique, up text, foreign key (up) references code (code));
            insert into code values (1, 'x', null), (2, 'y', 'x'), (3, null, 'y')
            """)
        for name in ["pair", "code"] {
            let (rows, table) = try await editable("select * from \(name) order by 1, 2", on: connection)
            _ = try await save(rows.map { .delete(row: $0) }, table, on: connection)
            #expect(try await query("select * from \(name)", on: connection).rows.isEmpty)
        }
        await connection.close()
    }

    /// Keys that differ in what they do when the row they refer to goes.
    @Test func eachKeyOrdersTheRowsByItsOwnRule() async throws {
        let connection = try await connect(
            "edit_order_mixed",
            """
            create table team (id int primary key, manager int, mentor int, foreign key (manager) references team (id),
              foreign key (mentor) references team (id) on delete set null);
            insert into team values (1, null, null), (2, null, null), (3, null, null), (4, null, 2);
            update team set manager = 3 where id = 2; update team set manager = 4, mentor = 1 where id = 3;
            create table task (id int primary key, parent int, needs int,
              foreign key (parent) references task (id) on delete cascade, foreign key (needs) references task (id));
            insert into task values (1, null, null), (2, 1, null), (3, 1, 2), (4, null, 2)
            """)
        let (team, people) = try await editable("select * from team order by id", on: connection)
        // 2 is managed by 3, 3 by 4, and 4 has 2 for a mentor: only the managers count.
        for order in [[0, 1, 2, 3], [3, 2, 1, 0]] {
            let script = try await connection.script(for: order.map { .delete(row: team[$0]) }, in: people)
            let places = script.statements.map { order[$0.change] }
            #expect(places.filter { $0 != 0 } == [1, 2, 3])
            #expect(places.firstIndex(of: 2) ?? 9 < places.firstIndex(of: 0) ?? 0)
        }
        // On PostgreSQL the mentor's delete would change a row that is still to go.
        #expect(try await failure(team.map { .delete(row: $0) }, people, on: connection).change != nil)
        #expect(try await query("select * from team order by id", on: connection).rows == team)
        let (all, tasks) = try await editable("select * from task order by id", on: connection)
        // 4 keeps 2 there, so it goes before 1, which would take 2 along.
        let script = try await connection.script(for: [all[0], all[1], all[3]].map { .delete(row: $0) }, in: tasks)
        #expect(script.statements.map(\.change) == [2, 0, 1])
        // 3, which was not picked, keeps 2 there as well, but 1 takes both.
        _ = try await connection.save(script)
        #expect(try await query("select * from task", on: connection).rows.isEmpty)
        await connection.close()
    }

    @Test func rowsWithNoRightOrderAreLeftToTheServer() async throws {
        let connection = try await connect(
            "edit_order_none",
            """
            create table ring (id int primary key, parent int, foreign key (parent) references ring (id));
            insert into ring values (1, null), (2, 1), (3, 3); update ring set parent = 2 where id = 1;
            create table part (id int primary key, parent int, foreign key (parent) references part (id));
            insert into part values (1, null), (2, 1)
            """)
        let (ring, table) = try await editable("select * from ring order by id", on: connection)
        // One that refers to itself can go.
        _ = try await save([.delete(row: ring[2])], table, on: connection)
        #expect(try await failure(ring[..<2].map { .delete(row: $0) }, table, on: connection).change == 0)
        #expect(try await query("select * from ring order by id", on: connection).rows == Array(ring[..<2]))

        // Without the column that refers, nothing tells which is the child.
        let (part, shown) = try await editable("select id from part order by id", on: connection)
        #expect(try await failure(part.map { .delete(row: $0) }, shown, on: connection).change == 0)
        #expect(try await query("select id from part order by id", on: connection).rows == part)
        await connection.close()
    }

    /// Where a comma groups digits, the server reads `12,50` as 1250.
    @Test func anAmountOfMoneyIsAPlainNumber() async throws {
        let connection = try await connect(
            "edit_money",
            """
            create domain price as money; create domain fee as price;
            create table t (id int primary key, a money, b fee, c money[]); insert into t values (1, 1, 2, array[3::money])
            """)
        let (rows, table) = try await editable("select * from t", on: connection)
        #expect(table.columns.map { $0?.readOnlyReason == nil } == [true, true, true, false])
        for column in [1, 2] {
            for text in ["12,50", "$12.50", "1,250.00", "--1", ""] {
                #expect(try await failure([.update(row: rows[0], values: [.init(column, text)])], table, on: connection).change == 0)
            }
        }
        _ = try await save([.update(row: rows[0], values: [.init(1, "12.50"), .init(2, "-3")])], table, on: connection)
        #expect(try await query("select a::numeric, b::money::numeric from t", on: connection).rows == [["12.50", "-3.00"]])
        await connection.close()
    }
}

/// A query tab on the tests' server, worked as a user does. Its window is never on screen.
@MainActor
private final class RowTab {
    let pane: QueryPane
    private let window: NSWindow

    init(_ settings: [String: String]) {
        pane = QueryPane(settings: settings, appearance: Appearance())
        // Never the real question, which would wait for a click.
        pane.confirm = { _, _, _ in true }
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = pane.view
        window.layoutIfNeeded()
    }

    private func wait(for condition: () -> Bool) async throws {
        for _ in 0..<6000 where !condition() { try await Task.sleep(for: .milliseconds(5)) }
        try #require(condition(), "The tab did not get there: \(pane.footer.stringValue)")
    }

    func run(_ sql: String) async throws {
        (pane.keyView as? NSTextView)?.string = sql
        pane.runAll()
        try await wait { !pane.isBusy }
    }

    /// Types over what has the keyboard, which adding a row leaves in a cell.
    func type(_ text: String) throws {
        let editor = try #require(window.firstResponder as? NSTextView)
        try #require(editor !== pane.keyView)
        editor.insertText(text, replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
    }

    func change(_ row: Int, _ column: Int, to text: String) throws {
        pane.grid.edit(row: row, column: column)
        try type(text)
    }

    /// Shows each result of a script in turn, until it is the one.
    func pick(_ isMeant: (RowTab) -> Bool) async throws {
        func picker(_ view: NSView) -> NSPopUpButton? {
            if let button = view as? NSPopUpButton, button.itemTitles.first?.hasPrefix("1. ") == true { return button }
            return view.subviews.lazy.compactMap(picker).first
        }
        let results = try #require(picker(pane.view))
        for index in 0..<results.numberOfItems {
            results.selectItem(at: index)
            results.sendAction(results.action, to: results.target)
            try await wait { !pane.isBusy }
            if isMeant(self) { return }
        }
        Issue.record("No result is the one.")
    }

    func delete(_ row: Int) {
        pane.grid.select([row])
        pane.grid.deleteRows()
    }

    /// Goes through the review; gives why it failed, or nil.
    func save() async throws -> String? {
        pane.reviewRows()
        try await wait { !pane.isBusy }
        let review = try #require(pane.rowReview, "\(pane.footer.stringValue)")
        review.save()
        try await wait { review.failure != nil || (pane.rowReview == nil && !pane.isBusy) }
        let failure = review.failure
        if failure != nil { review.cancel() }
        return failure
    }

    func shown(_ row: Int) -> [RowEdits.Value] {
        (0..<(pane.grid.edits?.table.columns.count ?? 0)).compactMap { pane.grid.edits?.value(row: row, column: $0) }
    }

    func close() {
        pane.terminate()
        window.close()
    }
}

/// From the grid to the server and back. What the table has is read on another connection.
@MainActor
@Suite(.enabled(if: TestServer.shared != nil, "no PostgreSQL server: it is not installed, or aPostgresServerStarts says why"))
struct PostgresRowGridTests {
    /// A tab in a new schema with these tables, and another connection there.
    private func open(_ schema: String, _ setup: String) async throws -> (tab: RowTab, other: any DatabaseConnection) {
        let server = try #require(TestServer.shared)
        let settings = server.settings
        let other = try await PostgresDriver().connect(settings)
        _ = try await other.run("create schema \(schema); set search_path = \(schema)", rowLimit: 1)
        _ = try await other.run(setup, rowLimit: 1)
        let folder = try #require(server.directory.addingPercentEncoding(withAllowedCharacters: .alphanumerics))
        return (RowTab(["driver": "postgres", "url": "postgresql://tester@/postgres?host=\(folder)&port=\(server.port)", "schema": schema]), other)
    }

    private func rows(_ sql: String, _ connection: any DatabaseConnection) async throws -> [[String?]] {
        try #require(try await connection.run(sql, rowLimit: 100).last).rows
    }

    @Test func whatIsChangedInTheGridIsWhatTheTableHas() async throws {
        let (tab, other) = try await open(
            "grid_all",
            """
            create table t_all (id serial primary key, name varchar(80), born date, note text);
            insert into t_all (name, born, note) values ('Ann', '1990-01-02', 'x'), ('Bo', null, 'y'), ('Cy', '2001-05-06', null)
            """)
        try await tab.run("select * from t_all order by id")
        let hostile = "Zoë \"q\" \\ '; drop table t_all; --"
        try tab.change(0, 1, to: hostile)
        tab.pane.grid.setValue(.null, row: 2, column: 2)
        tab.pane.grid.setValue(.text(""), row: 2, column: 3)
        tab.delete(1)
        // The keyboard is in the name: the server numbers the row.
        tab.pane.grid.addRow()
        try tab.type("New")
        #expect(try await rows("select name from t_all order by id", other) == [["Ann"], ["Bo"], ["Cy"]])

        #expect(try await tab.save() == nil)
        #expect(
            try await rows("select * from t_all order by id", other) == [
                ["1", hostile, "1990-01-02", "x"], ["3", "Cy", nil, ""], ["4", "New", nil, nil],
            ])
        #expect(tab.shown(0)[1] == .text(hostile) && tab.shown(2) == [.text("4"), .text("New"), .null, .null])
        #expect(tab.pane.grid.selectedRows == [0, 1, 2] && tab.pane.tablesWithUnsavedRows.isEmpty)
        #expect(tab.pane.footer.stringValue.hasPrefix("Saved 4 rows · 3 rows"))
        // The rows read again can be changed in turn.
        try tab.change(2, 1, to: "Newer")
        #expect(try await tab.save() == nil)
        #expect(try await rows("select name from t_all where id = 4", other) == [["Newer"]])
        tab.close()
        await other.close()
    }

    @Test func aFailedSaveLeavesTheTableAndTheChanges() async throws {
        let (tab, other) = try await open(
            "grid_bad",
            """
            create table t_bad (id int primary key, name varchar(80), born date);
            insert into t_bad values (1, 'a', null), (2, 'b', null), (3, 'c', null)
            """)
        try await tab.run("select * from t_bad order by id")
        try tab.change(0, 1, to: "A")
        tab.delete(1)
        try tab.change(2, 2, to: "not a date")
        let before = try await rows("select * from t_bad order by id", other)
        #expect(try await tab.save()?.contains("not a date") == true)
        #expect(try await rows("select * from t_bad order by id", other) == before)
        #expect(tab.pane.grid.edits?.count == 3 && tab.pane.grid.selectedRows == [2])

        // Put right, but someone else was at the first row meanwhile.
        try tab.change(2, 2, to: "2020-02-03")
        _ = try await other.run("update t_bad set name = 'theirs' where id = 1", rowLimit: 1)
        #expect(try await tab.save()?.contains("has changed since the query ran") == true)
        #expect(try await rows("select * from t_bad order by id", other) == [["1", "theirs", nil], ["2", "b", nil], ["3", "c", nil]])
        #expect(tab.pane.grid.edits?.count == 3 && tab.pane.grid.selectedRows == [0])

        // Without that row's change, the rest can be saved.
        tab.pane.grid.setValue(.text("a"), row: 0, column: 1)
        #expect(try await tab.save() == nil)
        #expect(try await rows("select * from t_bad order by id", other) == [["1", "theirs", nil], ["3", "c", "2020-02-03"]])
        tab.close()
        await other.close()
    }

    @Test func whatIsSavedInAnOpenTransactionGoesWithIt() async throws {
        let (tab, other) = try await open("grid_tx", "create table t_tx (id int primary key, name varchar(80)); insert into t_tx values (1, 'a'), (2, 'b')")
        try await tab.run("begin")
        try await tab.run("select * from t_tx order by id")
        try tab.change(0, 1, to: "A")
        tab.delete(1)
        #expect(try await tab.save() == nil)
        #expect(tab.pane.footer.stringValue.hasPrefix("Saved 2 rows in the open transaction") && tab.pane.status.isInTransaction)
        #expect(tab.shown(0) == [.text("1"), .text("A")])
        #expect(try await rows("select * from t_tx order by id", other) == [["1", "a"], ["2", "b"]])
        try await tab.run("rollback")
        #expect(try await rows("select * from t_tx order by id", other) == [["1", "a"], ["2", "b"]])

        try await tab.run("begin")
        try await tab.run("select * from t_tx order by id")
        try tab.change(0, 1, to: "A")
        #expect(try await tab.save() == nil)
        try await tab.run("commit")
        #expect(try await rows("select * from t_tx order by id", other) == [["1", "A"], ["2", "b"]])
        tab.close()
        await other.close()
    }

    @Test func aSavedRowTheQueryNoLongerGivesIsSaid() async throws {
        let (tab, other) = try await open("grid_gone", "create table t_gone (id int primary key, name varchar(80)); insert into t_gone values (1, 'a'), (2, 'a')")
        try await tab.run("select * from t_gone where name = 'a' order by id")
        try tab.change(0, 1, to: "b")
        #expect(try await tab.save() == nil)
        #expect(tab.pane.footer.stringValue.hasPrefix("Saved 1 row · 1 not in this result · 1 row"))
        #expect(tab.shown(0) == [.text("2"), .text("a")] && tab.pane.grid.selectedRows.isEmpty)
        #expect(try await rows("select name from t_gone order by id", other) == [["b"], ["a"]])
        tab.close()
        await other.close()
    }

    /// Known by the key it got.
    @Test func aNewRowWithAKeyTheServerMakesIsSaved() async throws {
        let (tab, other) = try await open("grid_uuid", "create table t_uuid (id uuid default gen_random_uuid() primary key, name varchar(80))")
        try await tab.run("select * from t_uuid")
        #expect(tab.pane.grid.edits?.isEmpty == true)
        tab.pane.grid.addRow()
        tab.pane.grid.commitTyping()
        tab.pane.grid.setValue(.text("New"), row: 0, column: 1)
        #expect(try await tab.save() == nil)
        #expect(tab.pane.footer.stringValue.hasPrefix("Saved 1 row · 1 row") && tab.pane.grid.selectedRows == [0])
        #expect(tab.shown(0).last == .text("New"))
        #expect(try await rows("select name from t_uuid", other) == [["New"]])
        tab.close()
        await other.close()
    }

    /// The rows just saved are not lost with a query that then fails.
    @Test func aQueryThatFailsWhenRunAgainKeepsTheTransaction() async throws {
        let (tab, other) = try await open(
            "grid_again",
            "create table t_again (id int primary key, n int); insert into t_again values (1, 1), (2, 2)")
        try await tab.run("begin")
        try await tab.run("select id, n, 10 / n as part from t_again order by id")
        try tab.change(0, 1, to: "0")
        #expect(try await tab.save() == nil)
        #expect(tab.pane.footer.stringValue.contains("Saved 1 row in the open transaction, but they could not be read again: "))
        #expect(tab.pane.status.isInTransaction)
        try await tab.run("commit")
        #expect(try await rows("select n from t_again order by id", other) == [["0"], ["2"]])
        tab.close()
        await other.close()
    }

    /// The script ends on another search path than its first query ran on.
    @Test func aResultIsNotFilledFromAnotherSchema() async throws {
        let (tab, other) = try await open(
            "grid_path",
            """
            create schema grid_path_b; create table t_path (id int primary key, name text); insert into t_path values (1, 'a');
            create table grid_path_b.t_path (id int primary key, name text); insert into grid_path_b.t_path values (1, 'b')
            """)
        try await tab.run("set search_path = grid_path; select * from t_path; set search_path = grid_path_b; select * from t_path")
        try await tab.pick { $0.pane.grid.edits?.table.table.schema == "grid_path" }
        try tab.change(0, 1, to: "A")
        #expect(try await tab.save() == nil)
        #expect(tab.pane.footer.stringValue.contains("Saved 1 row. They were not read again: the query now reads another table"))
        #expect(tab.pane.grid.edits == nil && tab.pane.grid.result?.rows == [["1", "a"]])
        #expect(try await rows("select name from grid_path.t_path union all select name from grid_path_b.t_path", other) == [["A"], ["b"]])
        tab.close()
        await other.close()
    }

    /// The catalog is held in a database of its own, so that the stop comes in the middle of reading it.
    @Test(arguments: ["pg_class", "pg_attribute"]) func aStopWhileAskingKeepsTheTransaction(_ catalog: String) async throws {
        var settings = try #require(TestServer.shared).settings
        let watcher = try await PostgresDriver().connect(settings)
        let database = "edit_stop_\(catalog)"
        _ = try await watcher.run("create database \(database)", rowLimit: 1)
        settings["dbname"] = database
        let connection = try await PostgresDriver().connect(settings), holder = try await PostgresDriver().connect(settings)
        _ = try await connection.run("create table t (id int primary key, n int)", rowLimit: 1)
        _ = try await connection.run("begin", rowLimit: 1)
        _ = try await connection.run("insert into t values (1, 1)", rowLimit: 1)
        let result = try #require(try await connection.run("select * from t", rowLimit: 10).last)
        _ = try await holder.run("begin", rowLimit: 1)
        _ = try await holder.run("lock table pg_catalog.\(catalog) in access exclusive mode", rowLimit: 1)

        let asking = Task { try await connection.editability(of: result) }
        let waits = "select count(*) from pg_stat_activity where datname = '\(database)' and wait_event_type = 'Lock'"
        for _ in 0..<1000 where try await rows(waits, watcher) != [["1"]] { try await Task.sleep(for: .milliseconds(5)) }
        #expect(try await rows(waits, watcher) == [["1"]])
        connection.cancel()
        await #expect(throws: DatabaseError.self) { _ = try await asking.value }
        _ = try await holder.run("rollback", rowLimit: 1)

        #expect(await connection.isInTransaction())
        _ = try await connection.run("commit", rowLimit: 1)
        #expect(try await rows("select * from t", connection) == [["1", "1"]])
        await connection.close()
        await holder.close()
        await watcher.close()
    }
}
