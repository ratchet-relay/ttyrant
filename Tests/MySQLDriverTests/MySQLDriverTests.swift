import AppKit
import Foundation
import os
import Testing
import TTYrantKit

@testable import DatabaseDriver
@testable import MySQLDriver
@testable import TTYrantUI

/// A MySQL server of the tests' own: a new data directory in the temporary
/// folder, reached over TCP on 127.0.0.1 and over a socket there, with a
/// user who has a password, so MySQL's default sign-in
/// (`caching_sha2_password`) is the one tested. Started for the first test
/// that needs it and stopped when the tests exit. Nil where no MySQL is
/// installed; the tests are then skipped. One that is installed and does not
/// start fails the run (see `aMySQLServerStarts`). `TTYRANT_TEST_MYSQL_BIN` names the
/// directory holding `mysqld` and `mysql` when it is not one of the usual ones.
private final class TestServer: Sendable {
    /// The directory its programs are in; nil where it is not installed.
    static let bin: String? = {
        let named = ProcessInfo.processInfo.environment["TTYRANT_TEST_MYSQL_BIN"]
        let usual = ["8.4", "9"].flatMap { ["/opt/homebrew/opt/mysql@\($0)/bin", "/usr/local/opt/mysql@\($0)/bin"] }
        let candidates = [named].compactMap { $0 } + usual + ["/opt/homebrew/opt/mysql/bin", "/usr/local/opt/mysql/bin"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0 + "/mysqld") }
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
    let password = "s3cret pass"
    let database = "ttyrant_test"
    var socket: String { directory + "/sock" }

    var settings: ConnectionSettings {
        ConnectionSettings([
            "host": "127.0.0.1", "port": port, "user": "tester", "password": password, "database": database,
        ])
    }

    private init(bin: String) throws {
        // Short: a socket's path may not be much over a hundred characters.
        let directory = NSTemporaryDirectory() + "ttyrant-my-\(getpid())"
        self.directory = directory
        var isStarted = false
        defer { if !isStarted { try? FileManager.default.removeItem(atPath: directory) } }
        try? FileManager.default.removeItem(atPath: directory)
        guard (try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)) != nil,
            Self.run(
                bin + "/mysqld",
                ["--no-defaults", "--initialize-insecure", "--datadir=\(directory)/data", "--log-error=\(directory)/init.log"])
        else { throw StartFailure("\(bin)/mysqld could not make its data directory.", log: directory + "/init.log") }

        let setup = """
            CREATE USER 'tester'@'%' IDENTIFIED BY '\(password)';
            GRANT ALL ON *.* TO 'tester'@'%' WITH GRANT OPTION;
            CREATE DATABASE \(database);
            """
        // Another process can take the port before the server does.
        var port = ""
        for _ in 0..<3 where !isStarted {
            port = String(try SSHTunnel.freePort())
            let server = Process()
            server.executableURL = URL(fileURLWithPath: bin + "/mysqld")
            server.arguments = [
                "--no-defaults", "--datadir=\(directory)/data", "--socket=\(directory)/sock", "--port=\(port)",
                // Only a user with the right to may list the databases.
                "--skip-show-database",
                "--bind-address=127.0.0.1", "--mysqlx=OFF", "--log-error=\(directory)/log", "--pid-file=\(directory)/pid",
                "--innodb-flush-log-at-trx-commit=0", "--skip-log-bin",
            ]
            server.standardOutput = FileHandle.nullDevice
            server.standardError = FileHandle.nullDevice
            try server.run()
            for _ in 0..<120 where !isStarted && server.isRunning {
                isStarted = Self.run(bin + "/mysql", ["--no-defaults", "--socket=\(directory)/sock", "-uroot", "-e", setup])
                if !isStarted { usleep(250_000) }
            }
            if isStarted {
                serverProcess = server
            } else if server.isRunning {
                // Up, and yet of no use: another port would not help.
                Self.stop(server)
                break
            }
        }
        self.port = port
        guard isStarted else { throw StartFailure("\(bin)/mysqld did not start.", log: directory + "/log") }

        cleanupDirectory = directory
        atexit {
            if let server = serverProcess { TestServer.stop(server) }
            if let directory = cleanupDirectory { try? FileManager.default.removeItem(atPath: directory) }
        }
    }

    /// Asks the server to stop, and kills it when it has not within 10 seconds:
    /// `waitUntilExit()` has no limit, and would keep the test run from ending.
    private static func stop(_ server: Process) {
        server.terminate()
        for _ in 0..<1000 where server.isRunning { usleep(10_000) }
        if server.isRunning { kill(server.processIdentifier, SIGKILL) }
    }

    /// Loads a file with the `mysql` command, as a user does; returns what it says went wrong, or nil.
    func load(_ script: String, into database: String) throws -> String? {
        let file = directory + "/\(UUID().uuidString).sql"
        try script.write(toFile: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: file) }
        let (process, errors) = (Process(), Pipe())
        process.executableURL = URL(fileURLWithPath: try #require(Self.bin) + "/mysql")
        process.arguments = ["--no-defaults", "--socket=\(socket)", "-uroot", database]
        process.standardInput = try FileHandle(forReadingFrom: URL(fileURLWithPath: file))
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errors
        try process.run()
        let said = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return process.terminationStatus == 0 ? nil : said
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
/// quietly skipping every test below. CI sets `TTYRANT_TEST_MYSQL_REQUIRED`,
/// so there one that is not installed does too.
@Test(.enabled(
    if: TestServer.bin != nil || ProcessInfo.processInfo.environment["TTYRANT_TEST_MYSQL_REQUIRED"] != nil,
    "needs a MySQL installation"))
func aMySQLServerStarts() throws {
    #expect(try TestServer.started.get() != nil, "TTYRANT_TEST_MYSQL_REQUIRED is set, but MySQL is not installed")
}

/// Starts `body` and returns once the server runs a statement of it like `pattern` on `connection`. A stop sent
/// earlier can find nothing to stop, and is lost.
private func started<T: Sendable>(
    _ pattern: String, on connection: any DatabaseConnection, _ body: @escaping @Sendable () async throws -> T
) async throws -> Task<T, any Error> {
    let id = try #require(try await connection.run("select connection_id()", rowLimit: 1).first?.rows.first?.first ?? nil)
    let looker = try await MySQLDriver().connect(try #require(TestServer.shared).settings)
    let task = Task { try await body() }
    let sql = "select count(*) from information_schema.PROCESSLIST where ID = \(id) and COMMAND = 'Query' and INFO like '\(pattern)'"
    let start = ContinuousClock.now
    var isRunning = false
    while !isRunning, ContinuousClock.now - start < .seconds(30) {
        isRunning = try await looker.run(sql, rowLimit: 1).first?.rows == [["1"]]
        if !isRunning { try await Task.sleep(for: .milliseconds(10)) }
    }
    await looker.close()
    try #require(isRunning, "The server never ran a statement like \(pattern).")
    return task
}

@Suite(.enabled(if: TestServer.shared != nil, "no MySQL server: it is not installed, or aMySQLServerStarts says why"))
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
        let port = try #require(TestServer.shared).port
        let connection = try await connect()
        #expect(connection.summary.hasPrefix("tester@127.0.0.1:\(port)/ttyrant_test, MySQL 8."))
        #expect(connection.place?.login == "tester@127.0.0.1:\(port)" && connection.place?.product.hasPrefix("MySQL 8.") == true)
        #expect(connection.database == "ttyrant_test")
        #expect(try await value("select current_user()", on: connection) == "tester@%")
        await connection.close()
    }

    /// It goes to the tunnel's end on this Mac, for a cancel too.
    @Test func connectsAndCancelsThroughATunnel() async throws {
        let server = try #require(TestServer.shared)
        var settings = server.settings
        settings["host"] = "localhost"
        settings["port"] = nil
        settings.setOn(.ssh, true)
        settings["ssh-host"] = "jump"
        let error = await #expect(throws: DatabaseError.self) { try await driver.connect(settings) }
        #expect(error?.message == "The SSH tunnel is not open.")

        settings.tunnel = SSHTunnelLease(
            port: try #require(UInt16(server.port)), output: SSHOutput(),
            plan: try SSHTunnelPlan(settings, defaultPort: driver.defaultPort)) {}
        let connection = try await driver.connect(settings)
        #expect(connection.summary.hasPrefix("tester@localhost:3306/ttyrant_test, MySQL 8."))
        let slow = try await started("%sleep(30)%", on: connection) { try await connection.run("select sleep(30)", rowLimit: 1) }
        connection.cancel()
        let stopped = await #expect(throws: DatabaseError.self) { try await slow.value }
        #expect(stopped?.kind == .canceled)
        await connection.close()
    }

    /// Through a tunnel the certificate is checked against the database's
    /// own name, not the address on this Mac that the connection goes to:
    /// it has to be for that name and from a trusted authority.
    @Test func checksTheCertificateThroughATunnel() async throws {
        let server = try #require(TestServer.shared)
        // A certificate for db.example from the server's own authority, in
        // place of the one it made, which is for no host. The authority stays
        // the same, so what other tests check still holds.
        let (data, key, request, certificate, names) = (
            server.directory + "/data", server.directory + "/named-key.pem", server.directory + "/named.csr",
            server.directory + "/named-cert.pem", server.directory + "/named.ext")
        try "subjectAltName=DNS:db.example\n".write(toFile: names, atomically: true, encoding: .utf8)
        #expect(
            TestServer.run(
                "/usr/bin/openssl",
                ["req", "-newkey", "rsa:2048", "-nodes", "-subj", "/CN=named", "-keyout", key, "-out", request]))
        #expect(
            TestServer.run(
                "/usr/bin/openssl",
                [
                    "x509", "-req", "-in", request, "-CA", data + "/ca.pem", "-CAkey", data + "/ca-key.pem",
                    "-set_serial", "77", "-days", "2", "-extfile", names, "-out", certificate,
                ]))
        let admin = try await connect()
        _ = try await admin.run(
            "SET GLOBAL ssl_cert = '\(certificate)'; SET GLOBAL ssl_key = '\(key)'; ALTER INSTANCE RELOAD TLS",
            rowLimit: 1)
        await admin.close()

        let other = server.directory + "/tunnel-other-ca.pem"
        #expect(
            TestServer.run(
                "/usr/bin/openssl",
                [
                    "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2", "-subj", "/CN=other",
                    "-keyout", server.directory + "/tunnel-other-ca.key", "-out", other,
                ]))
        func cipher(_ mode: String, host: String, authority: String?) async throws -> String? {
            var settings = server.settings
            settings["host"] = host
            settings["port"] = nil
            settings["ssl-mode"] = mode
            settings["ssl-ca"] = authority
            settings.setOn(.ssh, true)
            settings["ssh-host"] = "jump"
            settings.tunnel = SSHTunnelLease(
                port: try #require(UInt16(server.port)), output: SSHOutput(),
                plan: try SSHTunnelPlan(settings, defaultPort: driver.defaultPort)) {}
            let connection = try await driver.connect(settings)
            let cipher = try await value("show session status like 'Ssl_cipher'", on: connection)
            await connection.close()
            return cipher
        }
        for mode in ["verify_ca", "verify_identity"] {
            #expect(try await cipher(mode, host: "db.example", authority: data + "/ca.pem")?.isEmpty == false, "\(mode)")
            // Another host's certificate, an authority that did not sign it,
            // and none named at all.
            let wrongHost = await #expect(throws: DatabaseError.self, "\(mode)") {
                try await cipher(mode, host: "other.example", authority: data + "/ca.pem")
            }
            #expect(wrongHost?.kind == .connection)
            let wrongAuthority = await #expect(throws: DatabaseError.self, "\(mode)") {
                try await cipher(mode, host: "db.example", authority: other)
            }
            #expect(wrongAuthority?.kind == .connection)
            let noAuthority = await #expect(throws: DatabaseError.self, "\(mode)") {
                try await cipher(mode, host: "db.example", authority: nil)
            }
            #expect(noAuthority?.kind == .connection)
        }
        // With no check asked for, the name does not matter.
        #expect(try await cipher("required", host: "other.example", authority: nil)?.isEmpty == false)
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

    /// The SSL page's fields, with the certificates the server made itself.
    @Test func theSSLFieldsReachTheServer() async throws {
        let data = try #require(TestServer.shared).directory + "/data"
        let admin = try await connect()
        _ = try await admin.run("CREATE USER IF NOT EXISTS 'certified'@'%' REQUIRE X509", rowLimit: 1)
        await admin.close()
        func cipher(_ ssl: [String: String]) async throws -> String? {
            let connection = try await connect {
                $0["user"] = "certified"
                $0["password"] = nil
                $0["database"] = nil
                $0.values.merge(ssl) { $1 }
            }
            let cipher = try await value("show session status like 'Ssl_cipher'", on: connection)
            await connection.close()
            return cipher
        }
        let client = ["ssl-mode": "required", "ssl-cert": data + "/client-cert.pem", "ssl-key": data + "/client-key.pem"]
        #expect(try await cipher(client)?.isEmpty == false)
        await #expect(throws: DatabaseError.self) { try await cipher(["ssl-mode": "required"]) }
        // With no mode chosen, or SSL off, the certificate is not sent.
        for mode in ["", "disabled"] {
            await #expect(throws: DatabaseError.self) { try await cipher(client.merging(["ssl-mode": mode]) { $1 }) }
        }
        await #expect(throws: DatabaseError.self) { try await cipher(client.merging(["ssl-cipher": "no-such-cipher"]) { $1 }) }
        // One for TLS 1.2 is taken, and leaves TLS 1.3 its own.
        let chosen = ["ssl-cipher": "ECDHE-RSA-AES128-GCM-SHA256"]
        #expect(try await cipher(client.merging(chosen) { $1 })?.hasPrefix("TLS_") == true)
    }

    /// An authority in the URL does not turn on what ssl-mode turns off.
    @Test func disabledStaysPlainWithAnAuthorityNamed() async throws {
        let server = try #require(TestServer.shared)
        let ca = server.directory + "/data/ca.pem"
        let connection = try await connect {
            $0["url"] = "mysql://127.0.0.1/?ssl-mode=DISABLED&ssl-ca=\(ca)"
        }
        #expect(try await value("show session status like 'Ssl_cipher'", on: connection) == "")
        await connection.close()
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
        let port = try #require(TestServer.shared).port
        for host in [nil, "localhost"] {
            let connection = try await connect { $0["host"] = host }
            #expect(connection.summary.hasPrefix("tester@localhost:\(port)/ttyrant_test, MySQL "))
            #expect(try await value("select 5", on: connection) == "5")
            await connection.close()
        }
    }

    @Test func aServerThatIsNotThereIsAConnectionError() async throws {
        let error = await #expect(throws: DatabaseError.self) { try await connect { $0["port"] = "1" } }
        #expect(error?.kind == .connection)
        #expect(error?.message.isEmpty == false)
    }

    /// What tells a tab that its database is gone.
    @Test func aMissingDatabaseIsToldFromOtherFailures() async throws {
        let missing = await #expect(throws: DatabaseError.self) { try await connect { $0["database"] = "not_here" } }
        #expect(missing?.refusesOnlyDatabase == true)
        let refused = await #expect(throws: DatabaseError.self) { try await connect { $0["password"] = "nope" } }
        #expect(refused?.refusesOnlyDatabase == false)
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
        // Of several, the one on the line it says.
        let second = message.replacingOccurrences(of: "line 1", with: "line 2")
        #expect(MySQLConnection.position(of: second, in: "select frm t,\r\nselect frm t") == 23)
        #expect(MySQLConnection.position(of: second, in: "\n\n select frm t,\r\nselect frm t") == 26)
        #expect(MySQLConnection.position(of: second, in: "select frm t,\nfrm t frm t") == nil)
        // The line is one of the statement that failed, and which that is is not said.
        #expect(MySQLConnection.position(of: second, in: "select frm t;\r\nselect frm t") == nil)
        let two = "create procedure a() begin\n frm t;\nend;\ncreate procedure b() begin\n frm t;\nend"
        #expect(MySQLConnection.position(of: second, in: two) == nil)
        // Nothing is quoted where the text ends too early.
        #expect(MySQLConnection.position(of: "near '' at line 1", in: "select") == 7)
        // Counted in code points.
        #expect(MySQLConnection.position(of: message, in: "select '👍🏽' frm t") == 13)
        #expect(MySQLConnection.position(of: "Unknown column 'x'", in: "select x") == nil)
    }

    /// As one that ends in a stray parenthesis does.
    @Test func aPositionInALongStatementIsFoundAtOnce() {
        let sql = "insert into t values " + String(repeating: "(1, 'one'), ", count: 200_000) + "(1))"
        let start = ContinuousClock.now
        #expect(MySQLConnection.position(of: "near ')' at line 1", in: sql) == nil)
        #expect(start.duration(to: .now) < .seconds(30))
    }

    /// The server counts lines after the space before a statement.
    @Test func theLineOfAnErrorIsCountedAsTheServerDoes() async throws {
        let connection = try await connect()
        for before in ["", "\n\n  ", "-- one\n\n", "select 1;\n\n"] {
            let sql = before + "select 1 as x,\n  2 x x,\n  3 x x"
            let error = await #expect(throws: DatabaseError.self) { try await connection.run(sql, rowLimit: 1) }
            let position = try #require(error?.position, "\(before.debugDescription): \(error?.message ?? "")")
            #expect(position == before.unicodeScalars.count + 22, "\(before.debugDescription)")
        }
        // Short enough to be there twice.
        for before in ["", "\n\n  ", "-- one\n\n", "select 1;\n\n"] {
            let sql = before + "select ')',\n 1 )"
            let error = await #expect(throws: DatabaseError.self) { try await connection.run(sql, rowLimit: 1) }
            #expect(error?.position == before.unicodeScalars.count + 16, "\(before.debugDescription): \(error?.message ?? "")")
        }
        await connection.close()
    }

    @Test func aResultPastTheLimitIsCutShortAndTheQueryStopped() async throws {
        let connection = try await connect()
        try await numbers(on: connection)
        let started = ContinuousClock.now
        // Left to finish, this would send a billion rows.
        let results = try await connection.run(
            "select a.n from numbers a, numbers b, numbers c", rowLimit: 1000)
        #expect(ContinuousClock.now - started < .seconds(10))
        #expect(results.count == 1)
        #expect(results[0].rows.count == 1000)
        #expect(results[0].isCutShort)
        #expect(try await value("select 2", on: connection) == "2")
        await connection.close()
    }

    @Test func aScriptKeepsItsWritesAndGoesOnPastTheLimit() async throws {
        let connection = try await connect()
        try await numbers(on: connection)
        let big = "select a.n from numbers a, numbers b, numbers c"
        _ = try await connection.run("create temporary table kept (x int)", rowLimit: 1)
        let results = try await connection.run(
            "insert into kept values (1); \(big); insert into kept values (2); select 'last'", rowLimit: 1000)
        #expect(results.map(\.isCutShort) == [false, true, false, false])
        #expect(results.last?.rows == [["last"]])
        #expect(try await value("select count(*) from kept", on: connection) == "2")

        _ = try await connection.run("begin", rowLimit: 1)
        _ = try await connection.run("insert into kept values (3)", rowLimit: 1)
        #expect(try await connection.run(big, rowLimit: 1000).first?.isCutShort == true)
        #expect(try await value("select count(*) from kept", on: connection) == "3")
        _ = try await connection.run("rollback", rowLimit: 1)
        #expect(try await value("select count(*) from kept", on: connection) == "2")

        let error = await #expect(throws: DatabaseError.self) {
            try await connection.run("insert into kept values (4); selec 1", rowLimit: 10)
        }
        #expect(error?.position == 30)
        #expect(error?.resultsBefore.count == 1)
        await connection.close()
    }

    /// Where the routine ends is not known, so what follows is sent with it.
    @Test func whatFollowsARoutineIsSaidNotToHaveRun() async throws {
        let connection = try await connect()
        try await numbers(on: connection)
        let results = try await connection.run(
            """
            create procedure limit_body() begin select 1; select 2; end;
            select a.n from numbers a, numbers b, numbers c;
            select 'never'
            """, rowLimit: 1000)
        #expect(results.count == 2)
        #expect(results.last?.isCutShort == true)
        #expect(results.last?.skippedRest == true)
        #expect(try await connection.run("call limit_body()", rowLimit: 10).first?.rows == [["1"]])
        #expect(try await connection.run("call limit_body()", rowLimit: 0).last?.skippedRest == true)
        _ = try await connection.run("drop procedure limit_body", rowLimit: 1)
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
        let running = try await started("%sleep(30)%", on: connection) { try await connection.run("select sleep(30)", rowLimit: 10) }
        let start = ContinuousClock.now
        connection.cancel()
        let error = await #expect(throws: DatabaseError.self) { try await running.value }
        #expect(error?.kind == .canceled)
        #expect(ContinuousClock.now - start < .seconds(10))
        // Stopping when nothing runs does nothing, and the connection is still good.
        connection.cancel()
        #expect(try await value("select 3", on: connection) == "3")
        await connection.close()
    }

    @Test func aStoppedLongResultIsCanceled() async throws {
        let connection = try await connect()
        let running = try await started("%COLUMNS c", on: connection) {
            try await connection.run(
                "select count(*) from information_schema.COLUMNS a, information_schema.COLUMNS b, information_schema.COLUMNS c",
                rowLimit: 10)
        }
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
        #expect(await connection.isInTransaction())
        _ = try await connection.run("rollback", rowLimit: 1)
        #expect(await !connection.isInTransaction())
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
        // A new connection can be made to where it went.
        #expect(await moved.currentDatabase() == "mysql")
        #expect(await moved.reasonToStayOpen() == nil)
        _ = try await moved.run("use ttyrant_test; set @kept = 1", rowLimit: 1)
        #expect(await moved.currentDatabase() == "ttyrant_test")
        #expect(await moved.reasonToStayOpen() == "holds session state (SET, variables or temporary tables)")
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

    // MARK: Descriptions and DDL

    /// A database of a test's own, dropped and made again.
    private func freshDatabase(_ name: String) async throws -> any DatabaseConnection {
        let connection = try await connect()
        _ = try await connection.run("drop database if exists \(name); create database \(name)", rowLimit: 1)
        await connection.close()
        return try await connect { $0["database"] = name }
    }

    private static let needs = "create table customers (region int, id int, primary key (region, id));"
    private static let table = #"""
        create table `Order ``Lines` (
          id bigint unsigned not null auto_increment primary key,
          name varchar(40) not null default 'it''s \\ odd' comment 'odd ''name'' x',
          code varchar(20) character set latin1 default '7',
          size int default 7, flags bit(3) default b'101', raw binary(2) default 'ab', bare text,
          made timestamp(6) not null default current_timestamp(6) on update current_timestamp(6),
          token varchar(60) default (concat('a''b', '\\', repeat('x', 3))),
          price decimal(10,2), total decimal(12,2) as (price * 2) stored, label varchar(50) as (concat(name, '\'')),
          region int, customer int,
          constraint price_check check (price > 0), constraint name_check check (name <> 'it''s') not enforced,
          constraint to_customer foreign key (region, customer) references customers (region, id)
            on delete cascade on update set null,
          unique key by_name (name), unique key by_start (bare(10)),
          key mixed (size desc, (lower(name))) comment 'an index', fulltext key words (bare)
        ) engine = InnoDB default charset = utf8mb4 collate = utf8mb4_bin comment = 'what''s in an order';
        create trigger second_one before insert on `Order ``Lines` for each row
          begin set new.size = 1; set new.region = null; end;
        create trigger after_it before insert on `Order ``Lines` for each row set new.code = 'x;y'
        """#
    private static let object = CatalogObject(kind: .table, name: "Order `Lines")

    @Test func aTableIsDescribedInFull() async throws {
        let connection = try await freshDatabase("described")
        _ = try await connection.run(Self.needs + Self.table, rowLimit: 1)
        let table = try await connection.describe(Self.object)
        let columns = Dictionary(uniqueKeysWithValues: table.columns.map { ($0.name, $0) })
        #expect(
            columns["id"]
                == .init(name: "id", type: "bigint unsigned", isNullable: false, generation: .autoIncrement))
        #expect(
            columns["name"]
                == .init(
                    name: "name", type: "varchar(40)", isNullable: false, defaultValue: #"'it''s \\ odd'"#,
                    comment: "odd 'name' x"))
        #expect(columns["code"]?.defaultValue == "'7'")
        #expect(columns["code"]?.collation == "latin1_swedish_ci")
        #expect(columns["size"]?.defaultValue == "7")
        #expect(columns["flags"]?.defaultValue == "b'101'")
        #expect(columns["raw"]?.defaultValue == "0x6162")
        #expect(columns["bare"] == .init(name: "bare", type: "text"))
        #expect(columns["made"]?.defaultValue == "CURRENT_TIMESTAMP(6)")
        #expect(columns["made"]?.onUpdate == "CURRENT_TIMESTAMP(6)")
        guard case .expression(let total, isStored: true)? = columns["total"]?.generation else {
            Issue.record("total is not generated")
            return
        }
        #expect(total == "(`price` * 2)")

        // Every default and expression is SQL the server takes as it is.
        for column in table.columns {
            if let value = column.defaultValue, column.onUpdate == nil {
                _ = try await connection.run(
                    "alter table `Order ``Lines` alter column `\(column.name)` set default \(value)", rowLimit: 1)
            }
            if case .expression(let expression, _)? = column.generation {
                _ = try await connection.run("select \(expression) from `Order ``Lines`", rowLimit: 1)
            }
        }
        #expect(try await connection.describe(Self.object) == table)

        #expect(table.primaryKey == .init(name: "PRIMARY", columns: ["id"]))
        // Unique on part of a column is an index and no more.
        #expect(table.uniqueConstraints == [.init(name: "by_name", columns: ["name"])])
        #expect(table.checks.map(\.name) == ["name_check", "price_check"])
        #expect(table.checks.map(\.isEnforced) == [false, true])
        #expect(table.checks[1].expression == "(`price` > 0)")
        _ = try await connection.run("select \(table.checks[0].expression) from `Order ``Lines`", rowLimit: 1)
        #expect(
            table.foreignKeys == [
                .init(
                    name: "to_customer", columns: ["region", "customer"], referencedSchema: "described",
                    referencedTable: "customers", referencedColumns: ["region", "id"], onDelete: "CASCADE",
                    onUpdate: "SET NULL")
            ])

        let indexes = Dictionary(uniqueKeysWithValues: table.indexes.map { ($0.name, $0) })
        let mixed = try #require(indexes["mixed"])
        #expect(mixed.parts == [.init(.column("size"), isDescending: true), .init(.expression("lower(`name`)"))])
        #expect(mixed.comment == "an index" && mixed.method == "btree" && !mixed.isUnique && mixed.constraint == nil)
        #expect(indexes["by_start"]?.parts == [.init(.column("bare"), prefixLength: 10)])
        #expect(indexes["by_start"]?.isUnique == true)
        #expect(indexes["by_start"]?.constraint == nil)
        #expect(indexes["by_name"]?.constraint == "by_name")
        #expect(indexes["words"]?.method == "fulltext")
        #expect(indexes["PRIMARY"]?.constraint == "PRIMARY")

        // As they run, not by name.
        #expect(table.triggers.map(\.name) == ["second_one", "after_it"])
        #expect(table.triggers[1].definition.contains("set new.code = 'x;y'"))
        #expect(table.comment == "what's in an order")
        #expect(
            table.options == [
                .init(id: "engine", label: "Engine", value: "InnoDB"),
                .init(id: "charset", label: "Character Set", value: "utf8mb4"),
                .init(id: "collation", label: "Collation", value: "utf8mb4_bin"),
            ])
        await connection.close()
    }

    // MARK: Exports

    @Test func aTableComesBackFromItsExportWithTheSameRows() async throws {
        let original = try await freshDatabase("export_rows")
        _ = try await original.run(
            #"""
            set time_zone = '+00:00', sql_mode = 'NO_AUTO_VALUE_ON_ZERO', foreign_key_checks = 0;
            create table `Order Lines` (
              id int auto_increment primary key, parent int, `select` text, price decimal(10, 2), small float, big double,
              raw varbinary(20), fixed binary(3), doc json, bits bit(10), place point, kind enum('a', 'b'), at timestamp null,
              day datetime(6), clock time, y year, hidden int invisible, zero int(5) zerofill,
              twice decimal(12, 2) as (price * 2) stored, touched int default 0,
              foreign key (parent) references `Order Lines` (id));
            insert into `Order Lines` (id, parent, `select`, price, small, big, raw, fixed, doc, bits, place, kind, at, day, clock, y, hidden, zero) values
              (0, 7, 'it''s; -- "x"', 1.50, 0.1, 0.1e0 + 0.2e0, x'00ff27', 'ab', '{"a": "\\\\ \'"}', b'1000000001', point(1, 2), 'b',
               '2026-11-01 05:30:00', '2026-01-02 03:04:05.678901', '-12:00:01', 1999, 11, 42),
              (3, 0, 'back\\slash\nnul\0 é 😀', -3, 16777217, -0e0, '', null, 'null', 0, null, null, null, '0000-00-00', null, null, 12, null),
              (7, null, '', 0, 3.4e38, 1e300, null, null, null, null, null, 'a', null, null, null, null, null, null);
            create trigger touching before insert on `Order Lines` for each row begin set new.touched = 1; end
            """#, rowLimit: 1)
        let table = CatalogObject(kind: .table, name: "Order Lines")
        let rows = """
            set time_zone = '+00:00';
            select *, hidden, small + 0e0, hex(raw), hex(`select`), st_astext(place) from `Order Lines` order by id
            """
        let wanted = try await original.run(rows, rowLimit: 100).last?.rows
        #expect(wanted?.count == 3)
        func open() async throws -> any DatabaseConnection { try await connect { $0["database"] = "export_rows" } }

        let whole = try await exported(.structureAndData, table, driver: driver, connect: open)
        let copy = try await freshDatabase("export_rows_copy")
        // Loaded in another time zone, and in a mode that would refuse or misread it.
        let session = "set time_zone = '-05:00', sql_mode = 'STRICT_ALL_TABLES,NO_ZERO_DATE,NO_ZERO_IN_DATE,NO_BACKSLASH_ESCAPES'; "
        do { _ = try await copy.run(session + whole, rowLimit: 1) } catch { Issue.record("\(error)\n\(whole)") }
        #expect(
            try await copy.run("select @@time_zone, @@foreign_key_checks, @@sql_mode like '%STRICT_ALL_TABLES%'", rowLimit: 1).last?.rows
                == [["-05:00", "1", "1"]])
        #expect(try await copy.run(rows, rowLimit: 100).last?.rows == wanted)
        #expect(try await copy.describe(table).triggers.count == 1)

        let data = try await exported(.data, table, driver: driver, connect: open)
        #expect(!data.contains("CREATE") && !data.contains("twice"))
        _ = try await copy.run("drop trigger touching; truncate table `Order Lines`; " + data, rowLimit: 1)
        #expect(try await copy.run(rows, rowLimit: 100).last?.rows == wanted)

        for format in [ResultExport.csv, .json, .excel] {
            let text = try await exported(.data, table, format: format, driver: driver, connect: open)
            #expect(text.contains("slash"), "\(format)")
        }
        await copy.close()
        await original.close()
    }

    /// The `mysql` command ends a statement at the first semicolon, unless the file says otherwise.
    @Test func anExportWithTriggersLoadsWithTheMySQLCommandAndInTheApp() async throws {
        let original = try await freshDatabase("export_triggers")
        for sql in [
            "create table t (id int primary key, a int default 0, note varchar(20))", "insert into t values (1, 5, 'a;b')",
            "create trigger plain before insert on t for each row set new.a = new.a + 1",
            "create trigger noted before insert on t for each row set new.a = new.a * 10 -- it's ten",
            "create trigger block before insert on t for each row begin set new.a = new.a + 2; /* ;;;;;;;;;;;;;;;;;;;; */ set new.note = ';;;'; end",
            "create trigger last_one before update on t for each row begin if new.a > 1 then set new.a = 1; end if; end",
        ] { _ = try await original.run(sql, rowLimit: 1) }
        let table = CatalogObject(kind: .table, name: "t")
        let whole = try await exported(.structureAndData, table, driver: driver) { try await connect { $0["database"] = "export_triggers" } }
        let wanted = try await original.describe(table).triggers
        #expect(wanted.count == 4)

        let byCommand = try await freshDatabase("export_triggers_command")
        #expect(try #require(TestServer.shared).load(whole, into: "export_triggers_command") == nil, "\(whole)")
        let byApp = try await freshDatabase("export_triggers_app")
        do { _ = try await byApp.run(whole, rowLimit: 1) } catch { Issue.record("\(error)\n\(whole)") }
        for copy in [byCommand, byApp] {
            #expect(try await copy.describe(table).triggers == wanted)
            #expect(try await copy.run("select * from t", rowLimit: 9).last?.rows == [["1", "5", "a;b"]])
            _ = try await copy.run("insert into t values (2, 0, '')", rowLimit: 1)
            #expect(try await copy.run("select a, note from t where id = 2", rowLimit: 9).last?.rows == [["12", ";;;"]])
            await copy.close()
        }
        await original.close()
    }

    @Test func aScriptWithDelimiterLinesRuns() async throws {
        let connection = try await freshDatabase("delimiter_lines")
        let script = """
            create table t (
            delimiter int);
            -- two routines
            delimiter //
            create procedure one() begin select 1; select '//'; end //
            create procedure two() begin select 2; end//
            DELIMITER ;
            call one(); call two();
            """
        let results = try await connection.run(script, rowLimit: 9)
        #expect(results.flatMap(\.rows) == [["1"], ["//"], ["2"]])
        // An error is still where it is in the script.
        let wrong = "-- é 😀\ndelimiter $$\nselect 1$$\nselect 2 from where$$"
        let error = await #expect(throws: DatabaseError.self) { try await connection.run(wrong, rowLimit: 9) }
        let place = try #require(wrong.range(of: "where")).lowerBound
        #expect(error?.position == wrong.unicodeScalars.distance(from: wrong.startIndex, to: place) + 1, "\(String(describing: error))")
        await connection.close()
    }

    /// What the `mysql` command makes of a script, the app makes too.
    @Test(arguments: [
        "delimiter //\ncreate procedure p1() begin select 1; end;\n//\ncreate procedure p2() begin select 2; end;\n//\ndelimiter ;",
        "delimiter #\ncreate procedure p1() begin select 1; end #\ncreate procedure p2() begin select 2; end #\ndelimiter ;",
        "delimiter \"$$\"\ncreate procedure p1() begin select 1; end$$\ndelimiter '//'\ncreate procedure p2() begin select '$$'; end//",
        "delimiter `;;`\r\ncreate procedure p1() begin select 1; /* ;; */ end;;\r\ndelimiter ;\r\ncreate procedure p2() select 2;",
        "delimiter $$\ncreate procedure p1() begin select 1; -- it's $$\nend$$ /*!50003 create procedure p2() begin /* x */ select 'a'; select 'b'; end */$$",
        "delimiter //\n//\n-- none\n//\ncreate procedure p1() select 1; create procedure p2() select 2//",
    ])
    func aScriptMakesWhatTheMySQLCommandMakesOfIt(script: String) async throws {
        // The scripts run at once.
        let name = "delimiters_" + UUID().uuidString.prefix(8)
        let (command, app) = (try await freshDatabase(name), try await freshDatabase(name + "_app"))
        #expect(try #require(TestServer.shared).load(script, into: name) == nil)
        do { _ = try await app.run(script, rowLimit: 9) } catch { Issue.record("\(error)") }
        var made: [[[String?]]] = []
        for connection in [command, app] {
            let bodies = """
                select ROUTINE_NAME, ROUTINE_DEFINITION from information_schema.ROUTINES where ROUTINE_SCHEMA = database() order by 1
                """
            made.append(try await connection.run(bodies, rowLimit: 9).last?.rows ?? [])
            await connection.close()
        }
        #expect(made[0].count == 2 && made[0] == made[1])
    }

    /// Its triggers are in `/*! ... */`, and one's own comment ends inside of that.
    @Test func aFileFromMySQLDumpRuns() async throws {
        let server = try #require(TestServer.shared)
        let original = try await freshDatabase("dumped")
        for sql in [
            "create table t (id int primary key, note varchar(9))", "insert into t values (1, 'a;;b')",
            "create trigger noted before insert on t for each row begin /* x */ set new.note = 'x'; set new.note = 'y'; end",
        ] { _ = try await original.run(sql, rowLimit: 1) }
        let file = server.directory + "/dumped.sql"
        #expect(TestServer.run(
            try #require(TestServer.bin) + "/mysqldump",
            ["--no-defaults", "--socket=\(server.socket)", "-uroot", "--result-file=\(file)", "dumped"]))
        let script = try String(contentsOfFile: file, encoding: .utf8)
        #expect(script.contains("/*!50003 TRIGGER"))
        let copy = try await freshDatabase("dumped_copy")
        do { _ = try await copy.run(script, rowLimit: 1) } catch { Issue.record("\(error)\n\(script)") }
        _ = try await copy.run("insert into t values (2, '')", rowLimit: 1)
        #expect(try await copy.run("select note from t order by id", rowLimit: 9).last?.rows == [["a;;b"], ["y"]])
        await copy.close()
        await original.close()
    }

    @Test(arguments: [
        ("delimiter //\na; b //\ndelimiter ;\nc; d", ["\na; b ", "\nc; d"]), ("a;\nDELIMITER ;;\r\nb;;", ["a;\n", "\r\nb"]),
        // The delimiter in a string, a name or a comment ends nothing.
        ("delimiter $$\n'$$' `$$` /* $$ */ -- $$\n'\\'$$'$$", ["\n'$$' `$$` /* $$ */ -- $$\n'\\'$$'"]),
    ])
    func aScriptIsCutAtItsDelimiters(script: String, expected: [String]) {
        let pieces = SQLScript.pieces(in: script, dialect: .mysql) ?? []
        #expect(pieces.map(\.text).filter { !$0.allSatisfy(\.isWhitespace) } == expected)
        for piece in pieces { #expect((script as NSString).substring(from: piece.start).hasPrefix(piece.text)) }
    }

    /// A name, a string, a comment, none named and another word.
    @Test(arguments: [
        "select 1; select 2", "select\ndelimiter // from t", "'\ndelimiter //\n' //", "/*\ndelimiter //\n*/ a //", "delimiter\na //",
        "delimiters // a",
    ])
    func whatIsNoDelimiterCommandCutsNothing(script: String) {
        #expect(SQLScript.pieces(in: script, dialect: .mysql) == nil)
        #expect(SQLScript.pieces(in: "delimiter //\na //", dialect: SQLDialect(keywords: [])) == nil)
    }

    // MARK: Duplicates

    private static let toDuplicate = #"""
        set sql_mode = 'NO_AUTO_VALUE_ON_ZERO', foreign_key_checks = 0;
        create table makers (id int primary key);
        create table `Order Lines` (
          id int auto_increment primary key, parent int, maker int, day date default '0000-00-00', hidden int invisible,
          price int comment 'AUTO_INCREMENT=77', twice int as (price * 2) stored, touched int default 0,
          key cheap (price), constraint positive check (price > 0),
          constraint up foreign key (parent) references `Order Lines` (id),
          constraint made foreign key (maker) references makers (id) on delete cascade) comment 'it''s';
        insert into `Order Lines` (id, parent, maker, price, hidden) values (0, 7, 1, 3, 11), (1, 0, 1, 4, 12), (9, 0, 1, 5, 13);
        delete from `Order Lines` where id = 9;
        create trigger touching before insert on `Order Lines` for each row begin set new.touched = new.touched + 1; end;
        create trigger touching_copy before update on makers for each row set new.id = new.id;
        set sql_mode = 'ANSI_QUOTES';
        create trigger touching_again before insert on `Order Lines` for each row set new."touched" = new."touched" * 10;
        set sql_mode = default, foreign_key_checks = 1
        """#

    @Test func aTableIsDuplicatedWithItsRows() async throws {
        let connection = try await freshDatabase("duplicate_rows")
        _ = try await connection.run(Self.toDuplicate, rowLimit: 1)
        let original = CatalogObject(kind: .table, name: "Order Lines")
        let copy = CatalogObject(kind: .table, name: "Copy `1")
        let ddl = try await connection.ddl(for: original)
        let wanted = try await connection.run("select *, hidden from `Order Lines` order by id", rowLimit: 9).last?.rows
        #expect(wanted?.count == 2)

        let script = try await connection.script(
            duplicating: original, as: .init(name: copy.name, includesRows: true, parts: [.foreignKeys, .triggers]))
        for sql in [script.setup, script.create, script.finish] {
            do { _ = try await connection.run(sql, rowLimit: 1) } catch { Issue.record("\(error)\n\(sql)") }
        }
        #expect(try await connection.run("select *, hidden from `Copy ``1` order by id", rowLimit: 9).last?.rows == wanted)
        #expect(try await connection.ddl(for: original) == ddl)

        let new = try await connection.describe(copy)
        #expect(new.comment == "it's" && new.checks.count == 1 && new.indexes.contains { $0.name == "cheap" })
        #expect(new.foreignKeys.map(\.columns).sorted { $0[0] < $1[0] } == [["maker"], ["parent"]])
        #expect(new.foreignKeys.first { $0.columns == ["parent"] }?.referencedTable == copy.name)
        #expect(new.foreignKeys.first { $0.columns == ["maker"] }?.onDelete == "CASCADE")
        // In the same order, with names nothing else has.
        #expect(new.triggers.map(\.name) == ["touching_copy_2", "touching_again_copy"])
        // Past the row that was deleted, and through both triggers.
        _ = try await connection.run("insert into `Copy ``1` (price) values (6)", rowLimit: 1)
        #expect(
            try await connection.run("select id, touched from `Copy ``1` order by id desc limit 1", rowLimit: 1).last?.rows
                == [["10", "10"]])

        _ = try await connection.run(script.undo, rowLimit: 1)
        #expect(try await Set(connection.catalog().map(\.name)) == ["Order Lines", "makers"])
        await connection.close()
    }

    @Test func aTableIsDuplicatedWithoutItsRowsOrWhatWasNotAskedFor() async throws {
        let connection = try await freshDatabase("duplicate_bare")
        _ = try await connection.run(Self.toDuplicate, rowLimit: 1)
        let script = try await connection.script(
            duplicating: CatalogObject(kind: .table, name: "Order Lines"), as: .init(name: "bare", includesRows: false))
        #expect(script.finish.isEmpty)
        _ = try await connection.run(script.setup + script.create, rowLimit: 1)
        let new = try await connection.describe(CatalogObject(kind: .table, name: "bare"))
        #expect(new.foreignKeys.isEmpty && new.triggers.isEmpty && new.checks.count == 1)
        _ = try await connection.run("insert into bare (price) values (6)", rowLimit: 1)
        #expect(try await connection.run("select id from bare", rowLimit: 9).last?.rows == [["1"]])
        await connection.close()
    }

    private final class Password: SecretStore {
        func secret(_ account: String) -> String? { TestServer.shared?.password }
        func setSecret(_ value: String?, for account: String) {}
    }

    /// Stopped in the middle of the rows, it leaves nothing behind. Not on the main actor: other
    /// tests hold the main thread at times for longer than the copy runs, and it would be missed.
    @Test func aDuplicateThatIsStoppedIsTakenAway() async throws {
        let connection = try await freshDatabase("duplicate_stopped")
        try await numbers(on: connection)
        // Each row's hash takes a while, so the copy is still at it when it is stopped.
        _ = try await connection.run(
            """
            create table slow (n int primary key, long_one char(128) as (sha2(repeat(n, 9000000), 512)) stored);
            insert into slow (n) select n from numbers where n <= 40
            """, rowLimit: 1)

        let store = await ConnectionStore(registry: DriverRegistry([driver]), secrets: Password(), fileURL: nil)
        var values = try #require(TestServer.shared).settings.values
        values["database"] = "duplicate_stopped"
        await store.save(SavedConnection(id: "s", name: "S", driver: driver.id, values: values))
        let table = CatalogObject(kind: .table, name: "slow")
        let copying = Task {
            try await store.duplicate(
                "s", database: nil, table: table, as: .init(name: "slow_copy", includesRows: true), confirm: { _ in true })
        }
        let isCopying = "select count(*) from information_schema.PROCESSLIST where INFO like 'INSERT INTO `slow_copy`%'"
        for _ in 0..<1000 where try await value(isCopying, on: connection) == "0" { try await Task.sleep(for: .milliseconds(5)) }
        #expect(try await value(isCopying, on: connection) == "1")
        copying.cancel()
        let error = await #expect(throws: DatabaseError.self) { try await copying.value }
        #expect(error?.kind == .canceled)
        #expect(try await Set(connection.catalog().map(\.name)) == ["numbers", "slow"])
        await connection.close()
    }

    @Test func aTablesDDLMakesItAgain() async throws {
        let connection = try await freshDatabase("ddl_table")
        _ = try await connection.run(Self.needs + Self.table, rowLimit: 1)
        let ddl = try await connection.ddl(for: Self.object)
        let copy = try await freshDatabase("ddl_table_copy")
        _ = try await copy.run(Self.needs + ddl, rowLimit: 1)
        // Made from its own words, a column says the character set its collation implies.
        let again = try await copy.ddl(for: Self.object).replacingOccurrences(of: " CHARACTER SET utf8mb4", with: "")
        #expect(again == ddl, "\(again)\n\(ddl)")
        // The same but for the database its key points into, which is its own.
        var original = try await connection.describe(Self.object)
        original.foreignKeys[0].referencedSchema = "ddl_table_copy"
        let described = try await copy.describe(Self.object)
        #expect(described == original, "\(described.triggers)\n\(original.triggers)")
        // Another database's table can be asked for by name.
        let elsewhere = CatalogObject(kind: .table, schema: "ddl_table", name: "Order `Lines")
        #expect(try await copy.ddl(for: elsewhere) == ddl)
        await copy.close()
        await connection.close()
    }

    @Test func viewsAndRoutinesAreListedAndMadeAgain() async throws {
        let connection = try await freshDatabase("ddl_others")
        _ = try await connection.run(
            """
            create table orders (id int primary key);
            create view recent as select id from orders where id > 5;
            create function same(a int, b varchar(40)) returns int deterministic return a;
            create procedure same(in a int, inout b decimal(10,2), out c text) begin set b = 1; set c = 'x;y'; end;
            create procedure tidy() select 1
            """, rowLimit: 1)
        let catalog = try await connection.catalog()
        #expect(catalog.map(\.name) == ["orders", "recent", "same", "same", "tidy"])
        #expect(catalog.map(\.kind) == ["table", "view", "function", "procedure", "procedure"])
        #expect(
            catalog.map(\.signature)
                == [nil, nil, "a int, b varchar(40)", "a int, INOUT b decimal(10,2), OUT c text", ""])
        #expect(catalog[2].detail == "int")

        #expect(try await connection.describe(CatalogObject(kind: .view, name: "recent")).columns.map(\.name) == ["id"])
        for node in catalog where node.kind != "table" {
            let object = try #require(CatalogObject(node))
            let ddl = try await connection.ddl(for: object)
            _ = try await connection.run("drop \(node.kind) \(node.name)", rowLimit: 1)
            _ = try await connection.run(ddl, rowLimit: 1)
            let again = try await connection.ddl(for: object)
            #expect(again == ddl, "\(again)\n\(ddl)")
        }
        let error = await #expect(throws: DatabaseError.self) {
            try await connection.describe(CatalogObject(kind: .table, name: "it's gone"))
        }
        #expect(error?.message == "There is no table it's gone.")
        #expect(await connection.reasonToStayOpen() == nil)
        await connection.close()
    }

    /// What Edit View shows and runs, of views whose text could be misread.
    @Test func viewsAreReplacedInPlace() async throws {
        let connection = try await freshDatabase("replaced")
        _ = try await connection.run("create table orders (id int, `a, from b` int, note text)", rowLimit: 1)
        let views: [(name: String, sql: String, lines: Int, tail: String)] = [
            ("The Late", "create sql security invoker view `The Late` as select id, note from orders where id > 5 with local check option",
             4, "WITH LOCAL CHECK OPTION"),
            ("as view", "create view `as view` as select `a, from b`, ' as x, from y where \\' `' as `from` from orders order by id limit 5",
             5, ""),
            ("listed", "create view listed (`x as y`, z) as select id, count(*) from orders where id in (select 5 from dual) group by id having count(*) > 5",
             8, ""),
            ("joined", "create view joined as select o.id, case when o.id > 1 and o.id < 9 then 'a' else 'b' end as size from orders o join orders p on p.id = o.id left join orders q on q.id = o.id where (o.id > 5 or o.id < 2) and o.note is not null and exists (select 1 from orders r where r.id between 1 and 5)",
             15, ""),
            ("both_of", "create view both_of as with c as (select id, 5 as n from orders) select id, n from c union all select 5, 6", 11, ""),
        ]
        for view in views {
            _ = try await connection.run(view.sql, rowLimit: 1)
            let object = CatalogObject(kind: .view, name: view.name)
            let before = try await connection.ddl(for: object)
            let definition = try await connection.viewDefinition(of: object)
            let query = SQLFormatter.format(definition.query, dialect: driver.dialect)
            #expect(query.split(separator: "\n").count == view.lines, "\(query)")
            #expect(SQLFormatter.format(query, dialect: driver.dialect) == query)
            #expect(definition.tail == view.tail && definition.head.hasSuffix(" AS"), "\(definition)")
            #expect(try QueryText.viewQuery(definition.query, dialect: driver.dialect) == definition.query)
            _ = try await connection.run(definition.statement(with: query + " -- why"), rowLimit: 1)
            #expect(try await connection.ddl(for: object) == before, "\(definition)")
            // The same each time, or it would seem changed by somebody else.
            #expect(try await connection.viewDefinition(of: object) == definition)
        }
        let late = CatalogObject(kind: .view, name: "The Late")
        let definition = try await connection.viewDefinition(of: late)
        let changed = definition.query.replacingOccurrences(of: "> 5", with: "> 6")
        _ = try await connection.run(definition.statement(with: changed), rowLimit: 1)
        #expect(try await connection.ddl(for: late).contains("> 6"))
        #expect(definition.head.contains("SQL SECURITY INVOKER"))
        await #expect(throws: DatabaseError.self) {
            try await connection.viewDefinition(of: CatalogObject(kind: .table, name: "orders"))
        }
        _ = try await connection.run(TableChange.drop.sql(late, options: [], driver: driver), rowLimit: 1)
        #expect(try await !connection.catalog().map(\.name).contains("The Late"))
        await connection.close()
    }

    @Test func aTemplateRunsAsItIs() async throws {
        let connection = try await freshDatabase("templates")
        let kinds: [CatalogObject.Kind] = [.view, .function, .procedure]
        for (index, kind) in kinds.enumerated() {
            let sql = try #require(driver.template(creating: kind, named: "`t \(index)`"))
            _ = try await connection.run(sql, rowLimit: 1)
        }
        let made = try await connection.catalog()
        #expect(made.map(\.name) == ["t 0", "t 1", "t 2"])
        #expect(made.map(\.kind) == kinds.map(\.rawValue))
        #expect(!driver.hasSchemas && driver.template(creating: .table, named: "t") == nil)
        #expect(driver.template(creating: .materializedView, named: "t") == nil)
        await connection.close()
    }

    // MARK: Changing a routine

    private func change(
        _ routine: CatalogObject, to sql: String, on connection: any DatabaseConnection
    ) async throws -> RoutineDefinition {
        let original = try await connection.routine(routine)
        try await connection.prepare(changing: routine, from: original, to: sql)
        _ = try await connection.run(driver.script(changing: routine, to: sql).sql, rowLimit: 1)
        return try await connection.routine(routine)
    }

    @Test func aRoutineIsChangedAndABadChangeLeavesItAlone() async throws {
        let connection = try await freshDatabase("routine_edit")
        _ = try await connection.run(
            """
            set sql_mode = 'ANSI_QUOTES';
            create function twice(a int) returns int deterministic begin return a * 2; end;
            create procedure twice(in a int, inout b int) begin set b = a * 2; end;
            set sql_mode = default
            """, rowLimit: 1)
        let function = CatalogObject(kind: .function, name: "twice", signature: "a int")
        let before = try await connection.routine(function)
        #expect(before.settings == ["SET sql_mode = 'ANSI_QUOTES'"] && before.warnings.isEmpty)

        let changed = try await change(
            function, to: before.sql.replacingOccurrences(of: "a * 2", with: "a * 3"), on: connection)
        #expect(changed.sql.contains("a * 3") && changed.settings == before.settings)

        // Refused under its other name, before the old one is dropped.
        for bad in ["return nonsense(;", "return a; end loop x;"] {
            await #expect(throws: DatabaseError.self) {
                try await connection.prepare(
                    changing: function, from: changed,
                    to: changed.sql.replacingOccurrences(of: "return a * 3;", with: bad))
            }
        }
        // It points into the definition, and not into the one with the other name.
        for (bad, at) in [("return a 1;", "1;"), ("return a; end loop x;", "loop x")] {
            let text = changed.sql.replacingOccurrences(of: "return a * 3;", with: bad)
            let error = await #expect(throws: DatabaseError.self) {
                try await connection.prepare(changing: function, from: changed, to: text)
            }
            let position = try #require(error?.position)
            #expect(String(String.UnicodeScalarView(text.unicodeScalars.dropFirst(position - 1))).hasPrefix(at))
        }
        // One that misses its end points past it, whatever it ends in.
        let open = "create function twice(a int) returns int deterministic begin return a;"
        for end in ["", "\n", "\n\n"] {
            let refused = await #expect(throws: DatabaseError.self) {
                try await connection.prepare(changing: function, from: changed, to: open + end)
            }
            #expect(refused?.position == (open + end).unicodeScalars.count + 1)
            // A new one is sent as its script.
            let script = TableScript(statements: [(open + end).withoutLastSemicolon], isAtomic: false)
            let failed = await #expect(throws: DatabaseError.self) { try await connection.run(script.sql, rowLimit: 1) }
            let place = try #require(failed?.position.flatMap(script.statement))
            #expect(place == (0, script.statements[0].unicodeScalars.count + 1))
        }
        #expect(try await connection.routine(function) == changed)
        let names = try await connection.catalog().map { "\($0.kind) \($0.name)" }
        #expect(names == ["function twice", "procedure twice"])

        let procedure = CatalogObject(kind: .procedure, name: "twice")
        let text = try await connection.routine(procedure).sql.replacingOccurrences(of: "a * 2", with: "a * 5")
        #expect(try await change(procedure, to: text, on: connection).sql.contains("a * 5"))
        #expect(try await connection.routine(function) == changed)
        await connection.close()
    }

    @Test func rightsThatWouldBeLostAreNamed() async throws {
        let connection = try await freshDatabase("routine_rights")
        _ = try await connection.run(
            """
            create function f() returns int deterministic return 1;
            create user if not exists 'routine_reader'@'localhost';
            grant execute on function routine_rights.f to 'routine_reader'@'localhost'
            """, rowLimit: 1)
        let read = try await connection.routine(CatalogObject(kind: .function, name: "f"))
        #expect(read.warnings == ["Rights given on this function alone are lost: routine_reader@localhost."])
        _ = try await connection.run("drop user 'routine_reader'@'localhost'", rowLimit: 1)
        await connection.close()
    }

    @Test func aCallRunsAsItIs() async throws {
        let connection = try await freshDatabase("routine_calls")
        _ = try await connection.run(
            """
            create function plain(a int, b varchar(40)) returns int deterministic return a;
            create procedure back(in a int, inout b int, out `c d` text) begin set b = 7; set `c d` = 'x'; end;
            create procedure tidy() begin end
            """, rowLimit: 1)
        for node in try await connection.catalog() {
            let sql = try #require(driver.call(node, named: "`\(node.name)`"))
            let results = try await connection.run(sql, rowLimit: 10)
            if node.name == "back" {
                #expect(sql == """
                    SET @b = NULL;
                    CALL `back`(
                        NULL, -- a int
                        @b, -- INOUT b int
                        @`c d` -- OUT c d text
                    );
                    SELECT @b, @`c d`;

                    """)
                #expect(results.last?.rows == [["7", "x"]])
            }
        }
        await connection.close()
    }

    // MARK: Changing a table

    /// Runs what a draft makes of a table, and expects the table it asks
    /// for, with nothing left to change. Returns the statements.
    @discardableResult
    private func apply(
        to table: CatalogObject = MySQLDriverTests.object, on connection: any DatabaseConnection,
        _ edit: (inout TableDraft) throws -> Void
    ) async throws -> String {
        var draft = TableDraft(editing: table, try await connection.describe(table))
        try edit(&draft)
        let script = try driver.script(for: draft)
        #expect(!script.isAtomic)
        do {
            _ = try await connection.run(script.sql, rowLimit: 1)
        } catch {
            Issue.record("\(error)\n\(script.sql)")
            return script.sql
        }
        let made = try await connection.describe(table)
        #expect(Shape(made) == Shape(draft), "\(script.sql)")
        #expect(try driver.script(for: TableDraft(editing: table, made)).statements.isEmpty)
        return script.sql
    }

    /// What the designer tab does: rows edited, and what rests on a dropped
    /// column dropped with it.
    @Test func aDesignIsApplied() async throws {
        let connection = try await freshDatabase("design_rows")
        let table = CatalogObject(kind: .table, name: "New One")
        var new = TableDesign(creating: table)
        let id = new.addColumn(.init(name: "id", type: "int", generation: .autoIncrement))
        for name in ["a", "b", "c", "d"] { new.addColumn(.init(name: name, type: "int", comment: "it's \(name)")) }
        new.setInKey(id, true)
        _ = try await connection.run(try driver.script(for: new.draft()).sql, rowLimit: 1)
        _ = try await connection.run(
            """
            alter table `New One` add unique one_a (a), add constraint to_self foreign key (d) references `New One` (id);
            create index by_c on `New One` (c, b);
            insert into `New One` (a, b, c, d) values (1, 2, 3, 1)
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
        design.addColumn(.init(name: "c", type: "varchar(10)", isNullable: false, defaultValue: "'new'"))
        let sql = try driver.script(for: design.draft()).sql
        _ = try await connection.run(sql, rowLimit: 1)
        let made = try await connection.describe(table)
        #expect(made.columns.map(\.name) == ["id", "b", "a", "c"], "\(sql)")
        #expect(made.columns[1].comment == "it's a")
        #expect(made.primaryKey?.columns == ["id"] && made.foreignKeys.isEmpty)
        #expect(made.uniqueConstraints.map(\.columns) == [["b"]])
        #expect(!made.indexes.contains { $0.name == "by_c" || $0.name == "to_self" })
        #expect(try await connection.run("select * from `New One`", rowLimit: 5).first?.rows == [["1", "1", "2", "new"]])

        // A statement that fails says how many were done before it.
        let error = await #expect(throws: DatabaseError.self) {
            try await connection.run("alter table `New One` add e int;\nalter table `New One` drop column gone;\n", rowLimit: 1)
        }
        #expect(error?.resultsBefore.count == 1)
        await connection.close()
    }

    /// The designer's foreign keys: each made, changed and dropped, then read back.
    @Test func foreignKeysAreDesigned() async throws {
        let connection = try await freshDatabase("design_foreign_keys")
        _ = try await connection.run(
            """
            create table customers (id int primary key);
            create table `Bills` (shop int, number int, primary key (shop, number))
            """, rowLimit: 1)
        func table(_ name: String) -> CatalogObject { CatalogObject(kind: .table, schema: nil, name: name) }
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
            .init(columns: [2], reference: .table(schema: nil, name: "customers", columns: ["id"])))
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
            name: "To Bills", columns: [3, 4], reference: .table(schema: nil, name: "Bills", columns: ["shop", "number"]),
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

        var new = TableDesign(creating: CatalogObject(kind: .table, schema: nil, name: "Items"))
        for name in ["code", "Shop", "price", "size"] { new.addColumn(.init(name: name, type: "int")) }
        new.addConstraint(.init(name: "one_code", columns: [1, 0]))
        new.addConstraint(.init(columns: [3]))
        new.addConstraint(.init(name: "priced", kind: .check, expression: "price > 0"))
        new.addConstraint(.init(kind: .check, expression: "size < 100"))
        var design = try await apply(new)
        #expect(design.constraints.count == 4 && !design.constraints.contains { $0.value.name.isEmpty })
        #expect(design[constraint: try id("one_code", design)]?.columns == [1, 0])
        #expect(design[constraint: try id("priced", design)]?.expression == "(`price` > 0)")
        let unnamed = try #require(design.constraints.first { $0.value.kind == .check && $0.value.name != "priced" }).id

        // A new name alone, new columns, a new expression, and a column renamed beside them.
        design[0]?.name = "number"
        design[constraint: try id("one_code", design)] = .init(name: "One Number", columns: [0, 2])
        design[constraint: try id("priced", design)]?.expression = "price > 5 and 'it''s' <> ''"
        design[constraint: unnamed]?.name = "Small"
        design = try await apply(design)
        #expect(design.constraints.count == 4)
        #expect(design[constraint: try id("One Number", design)]?.columns == [0, 2])
        #expect(design[constraint: try id("Small", design)]?.expression == "(`size` < 100)")
        #expect(design[constraint: try id("priced", design)]?.expression.contains("> 5") == true)
        await #expect(throws: DatabaseError.self) {
            try await connection.run("insert into `Items` (price) values (3)", rowLimit: 1)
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

        var new = TableDesign(creating: CatalogObject(kind: .table, schema: nil, name: "Items"))
        for name in ["code", "Shop", "price"] { new.addColumn(.init(name: name, type: "int")) }
        new.addColumn(.init(name: "note", type: "text"))
        new.addColumn(.init(name: "place", type: "point", isNullable: false))
        new.addIndex(.init(name: "by_shop", parts: [.init(.column(1)), .init(.column(0))]))
        new.addIndex(.init(parts: [.init(.column(2))]))
        new.addIndex(.init(name: "words", parts: [.init(.column(3))], method: "fulltext"))
        new.addIndex(.init(name: "places", parts: [.init(.column(4))], method: "spatial"))
        var design = try await apply(new)
        #expect(design.indexes.count == 4 && !design.indexes.contains { $0.value.name.isEmpty })
        for (name, place) in [("by_shop", 0), ("words", 2), ("places", 3)] {
            #expect(design[index: try id(name, design)] == new[index: place])
        }
        let unnamed = try #require(design.indexes.first { $0.value.parts == [.init(.column(2))] }).id

        // Another order, a new name alone, and a column renamed beside them.
        design[0]?.name = "number"
        design[index: try id("by_shop", design)]?.parts = [.init(.column(0)), .init(.column(1))]
        design[index: unnamed]?.name = "By Price"
        #expect(try driver.script(for: design.draft()).sql.contains("RENAME INDEX `price` TO `By Price`"))
        design = try await apply(design)
        #expect(design.indexes.count == 4)
        #expect(design[index: try id("by_shop", design)]?.parts == [.init(.column(0)), .init(.column(1))])

        // Of whole columns, a unique index is a unique constraint here.
        design[index: try id("By Price", design)]?.isUnique = true
        design = try await apply(design)
        #expect(design.indexes.count == 3 && design.constraints.map(\.value) == [.init(name: "By Price", columns: [2])])

        // The parser of a full-text index does not stay with another method.
        _ = try await connection.run(
            "alter table `Items` drop index words, add fulltext index words (note) with parser ngram", rowLimit: 1)
        design = TableDesign(editing: design.table, try await connection.describe(design.table))
        let words = try id("words", design)
        design[index: words] = .init(name: "words", parts: [.init(.column(3), prefixLength: 9)])
        design = try await apply(design)
        #expect(design[index: try id("words", design)]?.method == "btree")
        #expect(design[index: try id("words", design)]?.parts == [.init(.column(3), prefixLength: 9)])

        // The index the server made for a foreign key goes along with the key.
        design.addForeignKey(.init(name: "to_code", columns: [1], reference: .itself([2])))
        design = try await apply(design)
        let made = try id("to_code", design)
        design.dropForeignKey(0)
        design.dropIndex(made)
        design = try await apply(design)
        #expect(design.foreignKeys.isEmpty && design.indexes.count == 3)

        // One moved off a dropped column stays.
        design[index: try id("by_shop", design)]?.parts = [.init(.column(0))]
        design.drop(1)
        design = try await apply(design)
        #expect(design[index: try id("by_shop", design)]?.parts == [.init(.column(0))])
        for index in design.indexes { design.dropIndex(index.id) }
        design = try await apply(design)
        #expect(design.indexes.isEmpty && !design.isEdited)
        await connection.close()
    }

    /// A collation picked from the list is read back as the one picked.
    @Test func aCollationIsPickedFromTheServers() async throws {
        let connection = try await freshDatabase("design_collations")
        _ = try await connection.run("create table t (a int)", rowLimit: 1)
        let choices = try await connection.columnChoices()
        #expect(choices.computesOnRead && choices.collations.contains { $0.name == "utf8mb4_bin" })
        let table = CatalogObject(kind: .table, name: "t")
        var design = TableDesign(editing: table, try await connection.describe(table))
        for (index, name) in ["utf8mb4_bin", "latin1_swedish_ci"].enumerated() {
            design.addColumn(.init(name: "c\(index)", type: "varchar(9)", collation: name))
        }
        design.addColumn(.init(name: "at", type: "datetime(3)", onUpdate: "CURRENT_TIMESTAMP(3)"))
        _ = try await connection.run(try driver.script(for: design.draft()).sql, rowLimit: 1)
        let made = try await connection.describe(table).columns.dropFirst()
        #expect(made.map(\.collation) == ["utf8mb4_bin", "latin1_swedish_ci", nil])
        #expect(made.last?.onUpdate == "CURRENT_TIMESTAMP(3)")
        await connection.close()
    }

    /// The designer's grid takes a type apart, and writes it from the parts.
    @Test func aTypeTakenApartIsStillItself() async throws {
        let connection = try await freshDatabase("design_type_parts")
        let types = [
            "varchar(20)", "char(3)", "binary(4)", "varbinary(9)", "decimal(10,2)", "decimal(8,3) unsigned", "decimal(5)",
            "int unsigned", "int", "tinyint(1)", "bigint unsigned", "datetime(6)", "timestamp(3) null", "time(2)", "bit(4)", "double",
            "float", "enum('a,1','b(2)')", "set('x','y')", "text", "json", "year",
        ]
        let made = { (name: String, types: [String]) in
            _ = try await connection.run(
                "create table \(name) (" + types.enumerated().map { "c\($0) \($1)" }.joined(separator: ", ") + ")", rowLimit: 1)
            return try await connection.describe(CatalogObject(kind: .table, name: name)).columns.map(\.type)
        }
        let first = try await made("first", types)
        let again = first.map { driver.capabilities.parts(of: $0).type }
        #expect(try await made("again", again) == first, "\(again)")
        // As the grid writes a name it completed.
        let offered = driver.capabilities.columnTypes + (driver.capabilities.otherColumnTypes + driver.capabilities.typeAliases.keys)
            .map { driver.capabilities.parts(ColumnTypeParts(name: ""), renamed: $0).type }
        #expect(try await made("offered", offered).count == offered.count)
        await connection.close()
    }

    /// Every way to drop a column of a key of several.
    @Test func aColumnOfAKeyOfSeveralIsDropped() async throws {
        let connection = try await freshDatabase("design_dropped_key")
        let table = CatalogObject(kind: .table, name: "t")
        func remade() async throws -> TableDesign {
            _ = try await connection.run(
                """
                drop table if exists t;
                create table t (a int, b int, c int, d int, primary key (a, b), constraint c_d unique (c, d), constraint to_self foreign key (c, d) references t (a, b));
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

        // An AUTO_INCREMENT column must stay in a key: without one MySQL
        // refuses, and nothing is changed.
        _ = try await connection.run("drop table t; create table t (a int auto_increment, b int, primary key (a, b))", rowLimit: 1)
        let before = try await connection.describe(table)
        design = TableDesign(editing: table, before)
        design.drop(1)
        await #expect(throws: DatabaseError.self) { _ = try await apply(design) }
        #expect(try await connection.describe(table) == before)
        design.setInKey(0, true)
        made = try await apply(design)
        #expect(made.primaryKey?.columns == ["a"] && made.columns.map(\.generation) == [.autoIncrement])
        await connection.close()
    }

    private func orders(_ name: String) async throws -> any DatabaseConnection {
        let connection = try await freshDatabase(name)
        _ = try await connection.run(Self.needs + Self.table, rowLimit: 1)
        return connection
    }

    @Test func aDesignedTableIsMade() async throws {
        let connection = try await freshDatabase("design_new")
        _ = try await connection.run(Self.needs, rowLimit: 1)
        var draft = TableDraft(creating: CatalogObject(kind: .table, name: "New `One"))
        draft.columns = [
            .init(.init(name: "id", type: "int", isNullable: false, generation: .autoIncrement)),
            .init(.init(name: "select", type: "varchar(40)", isNullable: false, defaultValue: #"'it''s \\'"#, comment: #"it's \ odd"#)),
            .init(.init(name: "region", type: "int")), .init(.init(name: "customer", type: "int")),
            .init(.init(name: "twice", type: "int", generation: .expression("(`region` * 2)", isStored: false))),
            .init(.init(name: "made", type: "timestamp", defaultValue: "CURRENT_TIMESTAMP", onUpdate: "CURRENT_TIMESTAMP")),
        ]
        draft.primaryKey = .init(.init(name: "PRIMARY", columns: ["id"]))
        draft.uniqueConstraints = [.init(.init(name: "new_unique", columns: ["region", "select"]))]
        draft.checks = [.init(.init(name: "new_check", expression: "(`region` > 0)", isEnforced: false))]
        draft.foreignKeys = [
            .init(
                .init(
                    name: "new_foreign", columns: ["region", "customer"], referencedSchema: "design_new",
                    referencedTable: "customers", referencedColumns: ["region", "id"], onDelete: "CASCADE", onUpdate: "RESTRICT"))
        ]
        draft.indexes = [
            // The one the foreign key would otherwise be given.
            .init(.init(name: "pair", parts: [.init(.column("region")), .init(.column("customer"))], method: "btree")),
            .init(
                .init(
                    name: "mixed", parts: [.init(.expression("lower(`select`)")), .init(.column("region"), isDescending: true)],
                    method: "btree", comment: "an index")),
            .init(.init(name: "words", parts: [.init(.column("select"))], method: "fulltext", attributes: "WITH PARSER `ngram`")),
        ]
        draft.triggers = [
            .init(.init(name: "touched", definition: "CREATE TRIGGER touched BEFORE INSERT ON `New ``One` FOR EACH ROW SET NEW.region = 1;"))
        ]
        draft.comment = "what's new"
        draft.options = [
            .init(id: "engine", label: "Engine", value: "InnoDB"),
            .init(id: "charset", label: "Character Set", value: "utf8mb4"),
            .init(id: "collation", label: "Collation", value: "utf8mb4_bin"),
        ]
        let script = try driver.script(for: draft)
        _ = try await connection.run(script.sql, rowLimit: 1)
        var made = try await connection.describe(draft.table)
        #expect(made.triggers.map(\.name) == ["touched"])
        made.triggers = []
        draft.triggers = []
        #expect(Shape(made) == Shape(draft), "\(script.sql)")
        await connection.close()
    }

    @Test func columnsAreAddedDroppedRenamedAndChanged() async throws {
        let connection = try await orders("design_columns")
        _ = try await connection.run("alter table `Order ``Lines` add spot point srid 4326, add hidden int invisible", rowLimit: 1)
        let sql = try await apply(on: connection) { draft in
            func place(_ name: String) throws -> Int { try #require(draft.columns.firstIndex { $0.value.name == name }) }
            draft.columns.removeAll { ["token", "label"].contains($0.value.name) }
            draft.columns.append(.init(.init(name: "added", type: "int", isNullable: false, defaultValue: "4", comment: "new")))
            try draft.columns[place("size")].value.type = "bigint"
            try draft.columns[place("size")].value.defaultValue = nil
            try draft.columns[place("name")].value.comment = nil
            try draft.columns[place("code")].value.isNullable = false
            try draft.columns[place("made")].value.onUpdate = nil
            try draft.columns[place("total")].value.generation = .expression("(`price` * 3)", isStored: true)
            try draft.columns[place("spot")].value.comment = "where"
            try draft.columns[place("hidden")].value.type = "bigint"
            // Two names that trade places, in the foreign key and out of it.
            let (region, customer) = (try place("region"), try place("customer"))
            draft.renameColumn(at: region, to: "between")
            draft.renameColumn(at: customer, to: "region")
            draft.renameColumn(at: region, to: "customer")
        }
        #expect(sql.contains("RENAME COLUMN `region` TO `customer`"))
        #expect(sql.contains("SRID 4326") && sql.contains("INVISIBLE"))

        // One takes the name of one that goes, and a check of the old name goes too.
        try await apply(on: connection) { draft in
            draft.columns.removeAll { $0.value.name == "added" }
            draft.checks.removeAll { $0.value.name == "name_check" }
            draft.uniqueConstraints = []
            draft.indexes.removeAll { $0.value.name == "mixed" }
            let name = try #require(draft.columns.firstIndex { $0.value.name == "name" })
            draft.renameColumn(at: name, to: "added")
        }
        await connection.close()
    }

    @Test func keysAndIndexesAreAddedDroppedAndChanged() async throws {
        let connection = try await orders("design_keys")
        _ = try await connection.run(
            """
            alter table `Order ``Lines` add fulltext key grams (name) with parser ngram, alter index mixed invisible,
              drop index by_name, add unique key by_name (name desc) comment 'names'
            """, rowLimit: 1)
        let sql = try await apply(on: connection) { draft in
            func place(_ name: String) throws -> Int { try #require(draft.indexes.firstIndex { $0.value.name == name }) }
            // The counter must be a key the whole time.
            draft.primaryKey?.value.columns = ["id", "size"]
            draft.columns[3].value.isNullable = false
            draft.uniqueConstraints[0].value.columns = ["name", "region"]
            try draft.indexes[place("mixed")].value.parts.removeLast()
            try draft.indexes[place("grams")].value.comment = "said"
            try draft.indexes[place("words")].value.name = "all words"
            draft.indexes.removeAll { $0.value.name == "by_start" }
            draft.indexes.append(.init(.init(name: "start", parts: [.init(.column("code"), prefixLength: 3)], method: "btree")))
        }
        #expect(sql.contains("DROP PRIMARY KEY") && sql.contains("ADD PRIMARY KEY (`id`, `size`)"))
        #expect(sql.contains("ADD UNIQUE KEY `by_name` (`name` DESC, `region`) COMMENT 'names'"))
        #expect(sql.contains("COMMENT 'an index' INVISIBLE"))
        #expect(sql.contains("COMMENT 'said' WITH PARSER `ngram`"))
        #expect(sql.contains("RENAME INDEX `words` TO `all words`"))
        try await apply(on: connection) { draft in
            draft.uniqueConstraints[0].value.name = "renamed"
            draft.primaryKey = nil
            draft.columns[0].value.generation = nil
        }
        await connection.close()
    }

    @Test func constraintsAreAddedDroppedAndChanged() async throws {
        let connection = try await orders("design_constraints")
        try await apply(on: connection) { draft in
            draft.checks[0].value.isEnforced = true
            draft.checks[1].value.expression = "(`price` > 1)"
            draft.checks.append(.init(.init(name: "added", expression: "(`size` < 100)")))
            draft.foreignKeys[0].value.onDelete = "RESTRICT"
        }
        try await apply(on: connection) { draft in
            draft.checks.removeAll { $0.value.name == "price_check" }
            draft.checks[0].value.name = "renamed"
            draft.foreignKeys = []
            draft.indexes.removeAll { $0.value.name == "to_customer" }
        }
        await connection.close()
    }

    @Test func optionsAndTheCommentAreChanged() async throws {
        let connection = try await orders("design_options")
        _ = try await connection.run("insert into `Order ``Lines` (name, bare, price) values ('é', 'ü', 2)", rowLimit: 1)
        let sql = try await apply(on: connection) { draft in
            draft.comment = nil
            draft.options[2].value = "utf8mb4_0900_ai_ci"
        }
        // The columns that have the table's collation go along, and only they.
        #expect(sql.contains("MODIFY COLUMN `name`") && !sql.contains("MODIFY COLUMN `code`"))
        #expect(try await connection.run("select name, bare from `Order ``Lines`", rowLimit: 1).first?.rows == [["é", "ü"]])

        _ = try await connection.run("create table plain (a int, b varchar(3))", rowLimit: 1)
        try await apply(to: CatalogObject(kind: .table, name: "plain"), on: connection) { draft in
            draft.options[0].value = "MyISAM"
            draft.options[1].value = "latin1"
            draft.options[2].value = "latin1_bin"
        }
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
            _ = try await connection.run("insert into Items (code) values (1)", rowLimit: 1)
            return (try await connection.run("select note from Items", rowLimit: 100).first?.rows ?? []).map { $0[0] }
        }
        func option(_ id: String, _ label: String, _ value: String) -> TableDescription.Option {
            .init(id: id, label: label, value: value)
        }

        // What the server has for a table's options: a collation and its character set go together.
        let choices = try await connection.columnChoices().tableOptions
        #expect(choices.map(\.id) == ["engine", "charset", "collation"])
        #expect(choices[0].values.map(\.name).contains("InnoDB") && choices[0].values.map(\.name).contains("MyISAM"))
        #expect(choices[1].values.first { $0.name == "latin1" }?.sets == ["collation": "latin1_swedish_ci"])
        #expect(choices[2].values.first { $0.name == "latin1_bin" }?.sets == ["charset": "latin1"])

        var new = TableDesign(creating: CatalogObject(kind: .table, schema: nil, name: "Items"))
        new.addColumn(.init(name: "code", type: "int"))
        new.addColumn(.init(name: "note", type: "varchar(20)"))
        new.comment = "what's sold"
        // In the order they were picked, which is not the one MySQL wants them in.
        new.setOption(option("collation", "Collation", "latin1_bin"))
        new.setOption(option("charset", "Character Set", "latin1"))
        new.addTrigger(
            .init(
                name: "Touch It",
                definition: "CREATE TRIGGER `Touch It` BEFORE INSERT ON `Items` FOR EACH ROW\nBEGIN\n    SET NEW.note = 'a;b';\nEND;"))
        var design = try await apply(new)
        #expect(design.comment == "what's sold" && !design.isEdited)
        #expect(try driver.script(for: design.draft()).statements.isEmpty)
        #expect(
            design.options == [
                option("engine", "Engine", "InnoDB"), option("charset", "Character Set", "latin1"),
                option("collation", "Collation", "latin1_bin"),
            ])
        let made = try #require(design[trigger: 0])
        #expect(made.name == "Touch It" && driver.dialect.triggerName(in: made.definition) == "Touch It")
        #expect(try await notes() == ["a;b"])

        design[trigger: 0]?.definition = made.definition.replacingOccurrences(of: "'a;b'", with: "'c'")
        design.comment = ""
        design.setOption(option("engine", "Engine", "MyISAM"))
        design.setOption(option("charset", "Character Set", "utf8mb4"))
        design.setOption(option("collation", "Collation", "utf8mb4_bin"))
        design = try await apply(design)
        #expect(design.comment.isEmpty && !design.isEdited)
        #expect(design.options.map(\.value) == ["MyISAM", "utf8mb4", "utf8mb4_bin"])
        #expect(try await notes() == ["a;b", "c"])

        // A new name is a new trigger here.
        design[trigger: 0]?.name = "later"
        let before = try #require(design[trigger: 0]).definition
        design[trigger: 0]?.definition = driver.dialect.triggerStatement(before, named: "later")
        let renamed = try driver.script(for: design.draft()).sql
        #expect(renamed.contains("DROP TRIGGER `designed_triggers`.`Touch It`") || renamed.contains("DROP TRIGGER `Touch It`"))
        design = try await apply(design)
        #expect(design.triggers.map(\.value.name) == ["later"])
        #expect(try await notes() == ["a;b", "c", "c"])

        design.dropTrigger(0)
        design = try await apply(design)
        #expect(design.triggers.isEmpty && !design.isEdited)
        #expect(try driver.script(for: design.draft()).statements.isEmpty)
        await connection.close()
    }

    /// The order they run in is part of what they do.
    @Test func triggersKeepTheirOrder() async throws {
        let connection = try await orders("design_triggers")
        _ = try await connection.run("create trigger other before delete on `Order ``Lines` for each row set @a = 1", rowLimit: 1)
        let sql = try await apply(on: connection) { draft in
            let first = try #require(draft.triggers.firstIndex { $0.value.name == "second_one" })
            draft.triggers[first].value.definition = draft.triggers[first].value.definition.replacingOccurrences(
                of: "new.size = 1", with: "new.size = 2")
        }
        #expect(sql.contains("DROP TRIGGER `after_it`") && !sql.contains("`other`"))

        var draft = TableDraft(editing: Self.object, try await connection.describe(Self.object))
        let other = try #require(draft.triggers.firstIndex { $0.value.name == "other" })
        draft.triggers[other].value.name = "another"
        _ = try await connection.run(try driver.script(for: draft).sql, rowLimit: 1)
        #expect(
            Set(try await connection.describe(Self.object).triggers.map(\.name)) == ["another", "second_one", "after_it"])
        try await apply(on: connection) { $0.triggers = [] }
        await connection.close()
    }

    @Test func whatMySQLCannotDoIsRefused() {
        func refused(_ change: (inout TableDraft) -> Void) {
            var draft = TableDraft(
                editing: CatalogObject(kind: .table, name: "t"), TableDescription(columns: [.init(name: "a", type: "int")]))
            change(&draft)
            #expect(throws: DatabaseError.self) { try driver.script(for: draft) }
        }
        refused { $0.columns[0].value.generation = .identity(always: true) }
        refused { $0.indexes = [.init(.init(name: "i", parts: [.init(.column("a"))], method: "btree", predicate: "a > 1"))] }
        refused { $0.options = [.init(id: "tablespace", label: "Tablespace", value: "x")] }
        #expect(throws: DatabaseError.self) {
            try driver.script(for: TableDraft(creating: CatalogObject(kind: .view, name: "v")))
        }
    }

    @Test func everyMaintenanceStatementRunsAndSaysWhatItDid() async throws {
        let connection = try await freshDatabase("maintained")
        _ = try await connection.run("create table `Order Lines` (id int primary key); insert into `Order Lines` values (1)", rowLimit: 1)
        #expect(driver.capabilities.maintenance.map(\.name) == ["Analyze", "Optimize", "Check"])
        for maintenance in driver.capabilities.maintenance {
            let messages = OSAllocatedUnfairLock(initialState: [ServerMessage]())
            try await connection.maintain(maintenance.sql("`Order Lines`")) { message in messages.withLock { $0.append(message) } }
            let said = messages.withLock { $0 }
            #expect(said.last == ServerMessage(text: "status: OK"), "\(maintenance.statement)")
            #expect(said.allSatisfy { $0.level == .info })

            // The statement does not fail: a row says that the table is not there.
            messages.withLock { $0 = [] }
            try await connection.maintain(maintenance.sql("gone")) { message in messages.withLock { $0.append(message) } }
            #expect(messages.withLock { $0 }.contains { $0.level == .error && $0.text.contains("gone") })
        }
        await connection.close()
    }

    /// Not every storage engine can do all of it, and the server only notes that.
    @Test(arguments: [
        ("InnoDB", []), ("MyISAM", []), ("ARCHIVE", ["Analyze"]), ("CSV", ["Analyze", "Optimize"]),
        ("MEMORY", ["Analyze", "Optimize", "Check"]),
    ])
    func maintenanceAnEngineCannotDoIsAWarning(engine: String, cannot: [String]) async throws {
        let connection = try await freshDatabase("maintained_\(engine.lowercased())")
        _ = try await connection.run("create table kept (id int not null) engine = \(engine); insert into kept values (1)", rowLimit: 1)
        var warned: [String] = []
        for maintenance in driver.capabilities.maintenance {
            let messages = OSAllocatedUnfairLock(initialState: [ServerMessage]())
            try await connection.maintain(maintenance.sql("kept")) { message in messages.withLock { $0.append(message) } }
            let said = messages.withLock { $0 }
            #expect(!said.isEmpty && !said.contains { $0.level == .error })
            if said.contains(where: { $0.level == .warning }) { warned.append(maintenance.name) }
        }
        #expect(warned == cannot)
        await connection.close()
    }

    /// Unlike a table that is not there, one the user may not touch fails the statement.
    @Test func maintenanceTheUserMayNotDoIsAnError() async throws {
        let owner = try await freshDatabase("maintained_denied")
        _ = try await owner.run(
            """
            create table kept (id int primary key); create table other (id int primary key);
            drop user if exists maintains_denied; create user maintains_denied identified by 'secret';
            grant select on maintained_denied.other to maintains_denied
            """, rowLimit: 1)
        let connection = try await connect {
            $0["user"] = "maintains_denied"
            $0["password"] = "secret"
            $0["database"] = "maintained_denied"
        }
        for maintenance in driver.capabilities.maintenance {
            let refused = await #expect(throws: DatabaseError.self, "\(maintenance.statement)") {
                try await connection.maintain(maintenance.sql("kept")) { _ in }
            }
            #expect(refused?.kind == .query && refused?.message.contains("denied") == true, "\(maintenance.statement)")
        }
        await connection.close()
        _ = try await owner.run("drop user maintains_denied", rowLimit: 1)
        await owner.close()
    }

    @Test func maintenanceCanBeStopped() async throws {
        let connection = try await freshDatabase("maintained_not")
        _ = try await connection.run("create table kept (id int primary key)", rowLimit: 1)
        let blocker = try await connect { $0["database"] = "maintained_not" }
        _ = try await blocker.run("lock tables kept write", rowLimit: 1)
        let running = try await started("OPTIMIZE%", on: connection) { try await connection.maintain("OPTIMIZE TABLE kept") { _ in } }
        connection.cancel()
        let stopped = await #expect(throws: DatabaseError.self) { try await running.value }
        #expect(stopped?.kind == .canceled)
        await blocker.close()
        await connection.close()
    }

    @Test func itOffersNothingItsStatementsWouldIgnore() {
        let capabilities = driver.capabilities
        #expect(capabilities.truncateOptions.isEmpty && capabilities.dropOptions.isEmpty && !capabilities.hasTransactionalDDL)
    }

    @Test func theCatalogSaysWhatACallTakes() async throws {
        let connection = try await driver.connect(try #require(TestServer.shared).settings)
        for sql in [
            "drop function if exists call_f", "drop procedure if exists call_p",
            "create function call_f(a int, b varchar(20)) returns int deterministic return 1",
            "create procedure call_p(in a int, out b int, inout c int) set b = 1",
        ] { _ = try await connection.run(sql, rowLimit: 1) }
        let catalog = try await connection.catalog()
        for sql in ["drop function call_f", "drop procedure call_p"] { _ = try await connection.run(sql, rowLimit: 1) }
        await connection.close()
        let function = try #require(catalog.first { $0.name == "call_f" })
        #expect(function.parameters == [.init(name: "a", type: "int"), .init(name: "b", type: "varchar(20)")])
        #expect(function.signature == "a int, b varchar(20)")
        #expect(catalog.first { $0.name == "call_p" }?.parameters == [
            .init(name: "a", type: "int"), .init(name: "b", type: "int", mode: "OUT"), .init(name: "c", type: "int", mode: "INOUT"),
        ])
    }

    /// It lists its functions nowhere, but says which of those called it does
    /// not have: 1305, or 1630 for one written with a space.
    @Test func theServerHasEveryFunctionOffered() async throws {
        let connection = try await driver.connect(try #require(TestServer.shared).settings)
        func isMissing(_ name: String) async -> Bool {
            do {
                _ = try await connection.run("select \(name)()", rowLimit: 1)
                return false
            } catch {
                return ["1305", "1630"].contains((error as? DatabaseError)?.code)
            }
        }
        #expect(await isMissing("no_such_function"))
        var missing: [String] = []
        for name in driver.dialect.functions.sorted() where await isMissing(name) { missing.append(name) }
        #expect(missing == [])
        // Called with nothing, these work, or lack only the window they need.
        for name in driver.dialect.functionsWithoutArguments.sorted() {
            do {
                _ = try await connection.run("select \(name)()", rowLimit: 1)
            } catch {
                _ = try await connection.run("select \(name)() over (order by null)", rowLimit: 1)
            }
        }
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

    @Test func theSSLFieldsWinOverTheURLWithAModeChosen() throws {
        var settings = ConnectionSettings([
            "url": "mysql://db/shop?ssl-mode=DISABLED&ssl-ca=/url.pem", "ssl-ca": "~/ca.pem",
        ])
        #expect(try Endpoint(settings).tls == .disabled)
        #expect(try Endpoint(settings).certificateAuthority == "/url.pem")
        settings["ssl-mode"] = "required"
        #expect(try Endpoint(settings).tls == .required)
        #expect(try Endpoint(settings).certificateAuthority == NSHomeDirectory() + "/ca.pem")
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

/// Renaming a table on a server.
@Suite(.enabled(if: TestServer.shared != nil))
struct MySQLRenameTests {
    @Test func aTableIsRenamedWhereItIsOrKeepsItsName() async throws {
        let driver = MySQLDriver()
        let connection = try await driver.connect(try #require(TestServer.shared).settings)
        let schema: String? = nil
        func run(_ sql: String) async throws { _ = try await connection.run(sql, rowLimit: 1) }
        for sql in [
            "drop table if exists `Old Name`, `New ``Name`, taken", "create table `Old Name` (a int)", "create table taken (a int)",
        ] { try await run(sql) }
        func isThere(_ name: String) async throws -> Bool {
            try await !connection.describe(CatalogObject(kind: .table, schema: schema, name: name)).columns.isEmpty
        }
        let old = CatalogObject(kind: .table, schema: schema, name: "Old Name")
        try await run(try driver.statement(renaming: old, to: "New `Name"))
        #expect(try await isThere("New `Name"))
        let renamed = CatalogObject(kind: .table, schema: schema, name: "New `Name")
        let taken = try driver.statement(renaming: renamed, to: "taken")
        await #expect(throws: DatabaseError.self) { try await run(taken) }
        #expect(try await isThere("New `Name"))
        for sql in ["drop table `New ``Name`, taken"] { try await run(sql) }
        await connection.close()
    }

    /// Rights given on it alone stay with the old name, which the user is told before.
    @Test func aTableWarnsOfRightsThatGoByItsName() async throws {
        let driver = MySQLDriver()
        let settings = try #require(TestServer.shared).settings
        let connection = try await driver.connect(settings)
        func run(_ sql: String) async throws { _ = try await connection.run(sql, rowLimit: 1) }
        let database = try #require(connection.database)
        for sql in [
            "drop table if exists rights_old, `Rights ``New`", "drop user if exists table_reader, table_writer",
            "create table rights_old (a int, b int)", "create user table_reader identified by 'reads'", "create user table_writer",
            "grant select on `\(database)`.* to table_reader",
        ] { try await run(sql) }
        let (old, new) = (CatalogObject(kind: .table, name: "rights_old"), "Rights `New")
        // Rights on the whole database stay.
        #expect(try await connection.warning(renaming: old, to: new) == nil)
        for sql in ["grant select on rights_old to table_reader", "grant update (b) on rights_old to table_writer"] { try await run(sql) }
        let lost = try #require(try await connection.warning(renaming: old, to: new))
        #expect(lost.contains("stay with the name rights_old") && lost.contains("table_reader@%, table_writer@%"))
        #expect(!lost.contains("left on the name"))
        // One who may not look is told that.
        var others = settings
        (others["user"], others["password"]) = ("table_reader", "reads")
        let reader = try await driver.connect(others)
        #expect(try await reader.warning(renaming: old, to: new)?.contains("may not see") == true)
        await reader.close()
        // The warning is true, and the rights now wait on the old name.
        #expect(try await connection.script(renaming: old, to: new) == nil)
        try await run(try driver.statement(renaming: old, to: new))
        let renamed = CatalogObject(kind: .table, name: new)
        #expect(try await connection.warning(renaming: renamed, to: "rights_other") == nil)
        let gained = try #require(try await connection.warning(renaming: renamed, to: old.name))
        #expect(gained.contains("left on the name rights_old") && gained.contains("table_reader@%, table_writer@%"))
        #expect(!gained.contains("stay with the name"))
        for sql in ["drop table `Rights ``New`", "drop user table_reader, table_writer"] { try await run(sql) }
        await connection.close()
    }

    /// Who could read a dropped table reads the next one of its name, a copy too.
    @Test func aNewTableWarnsOfRightsLeftOnItsName() async throws {
        let driver = MySQLDriver()
        let settings = try #require(TestServer.shared).settings
        let connection = try await driver.connect(settings)
        func run(_ sql: String) async throws { _ = try await connection.run(sql, rowLimit: 1) }
        for sql in [
            "drop table if exists left_over, left_copy", "drop user if exists left_reader", "create table left_over (a int)",
            "create table left_copy (a int)", "create user left_reader identified by 'reads'",
        ] { try await run(sql) }
        let copy = CatalogObject(kind: .table, name: "left_copy")
        #expect(try await connection.warning(creating: copy) == nil)
        for sql in ["grant select on left_copy to left_reader", "drop table left_copy"] { try await run(sql) }
        let warning = try #require(try await connection.warning(creating: copy))
        #expect(warning.contains("left on the name left_copy") && warning.hasSuffix(": left_reader@%."))
        #expect(try await connection.warning(creating: CatalogObject(kind: .table, name: "left_other")) == nil)
        // A view gets those of a table, which is true of them too.
        var others = settings
        (others["user"], others["password"]) = ("left_reader", "reads")
        let view = CatalogObject(kind: .view, name: copy.name)
        #expect(try await connection.warning(creating: view)?.contains("apply to this view: left_reader@%") == true)
        try await run("create view left_copy as select * from left_over")
        let viewer = try await driver.connect(others)
        _ = try await viewer.run("select * from left_copy", rowLimit: 1)
        await viewer.close()
        try await run("drop view left_copy")
        // The warning is true: the copy can be read, and the original cannot.
        let script = try await connection.script(
            duplicating: CatalogObject(kind: .table, name: "left_over"), as: .init(name: copy.name, includesRows: true))
        for sql in [script.setup, script.create, script.finish] where !sql.isEmpty { try await run(sql) }
        let reader = try await driver.connect(others)
        _ = try await reader.run("select * from left_copy", rowLimit: 1)
        await #expect(throws: DatabaseError.self) { try await reader.run("select * from left_over", rowLimit: 1) }
        // One who may not look is told that.
        #expect(try await reader.warning(creating: copy)?.contains("may not see") == true)
        await reader.close()
        for sql in ["drop table left_over, left_copy", "drop user left_reader"] { try await run(sql) }
        await connection.close()
    }

    /// The prompt has to fit on the screen.
    @Test func manyUsersWithRightsAreCounted() async throws {
        let driver = MySQLDriver()
        let connection = try await driver.connect(try #require(TestServer.shared).settings)
        func run(_ sql: String) async throws { _ = try await connection.run(sql, rowLimit: 1) }
        let users = (10...21).map { "many_\($0)" }
        for sql in [
            "drop table if exists rights_many", "drop user if exists \(users.joined(separator: ", "))", "create table rights_many (a int)",
            "create user \(users.joined(separator: ", "))", "grant select on rights_many to \(users.prefix(10).joined(separator: ", "))",
        ] { try await run(sql) }
        let table = CatalogObject(kind: .table, name: "rights_many")
        let ten = try #require(try await connection.warning(renaming: table, to: "rights_few"))
        #expect(ten.hasSuffix("many_18@%, many_19@%."))
        try await run("grant select on rights_many to many_20, many_21")
        let twelve = try #require(try await connection.warning(renaming: table, to: "rights_few"))
        #expect(twelve.hasSuffix("many_18@%, many_19@% and 2 more.") && !twelve.contains("many_20"))
        for sql in ["drop table rights_many", "drop user \(users.joined(separator: ", "))"] { try await run(sql) }
        await connection.close()
    }

    /// Where the server takes both for one name, the rights stay.
    @Test func aTableThatChangesOnlyItsCaseWarnsWhereRightsAreLost() async throws {
        let driver = MySQLDriver()
        let settings = try #require(TestServer.shared).settings
        let connection = try await driver.connect(settings)
        func run(_ sql: String) async throws -> String? { try await connection.run(sql, rowLimit: 1).last?.rows.first?.first ?? nil }
        let folding = try await run("select @@lower_case_table_names")
        // With 1 there is no other case to change to.
        if folding != "1" {
            for sql in [
                "drop table if exists case_old", "drop table if exists Case_Old", "drop user if exists case_reader",
                "create table case_old (a int)", "create user case_reader identified by 'reads'", "grant select on case_old to case_reader",
            ] { _ = try await run(sql) }
            let old = CatalogObject(kind: .table, name: "case_old")
            #expect(try await connection.warning(renaming: old, to: "Case_Old") == nil || folding == "0")
            #expect(try await connection.warning(renaming: old, to: "Case_Old") != nil || folding == "2")
            _ = try await run(try driver.statement(renaming: old, to: "Case_Old"))
            var others = settings
            (others["user"], others["password"]) = ("case_reader", "reads")
            // It may be let in to a database only for the table it has rights on.
            let reader = try await driver.connect(others)
            let reads = (try? await reader.run("select * from Case_Old", rowLimit: 1)) != nil
            #expect(reads == (folding == "2"))
            await reader.close()
            for sql in ["drop table Case_Old", "drop user case_reader"] { _ = try await run(sql) }
        }
        await connection.close()
    }

    /// Rights given on it alone would stay with the old name: then it keeps that.
    @Test func aViewIsRenamedUnlessRightsWouldBeLost() async throws {
        let driver = MySQLDriver()
        let settings = try #require(TestServer.shared).settings
        let connection = try await driver.connect(settings)
        func run(_ sql: String) async throws { _ = try await connection.run(sql, rowLimit: 1) }
        let database = try #require(connection.database)
        for sql in [
            "drop view if exists `Old View`, `New ``View`", "drop user if exists view_reader", "create view `Old View` as select 1 a",
            "create user view_reader identified by 'reads'", "grant select on `Old View` to view_reader",
        ] { try await run(sql) }
        let (old, new) = (CatalogObject(kind: .view, name: "Old View"), CatalogObject(kind: .view, name: "New `View"))
        await #expect { try await connection.script(renaming: old, to: new.name) } throws: {
            ($0 as? DatabaseError)?.message.contains("view_reader@%") == true
        }
        // One who may not look is told that.
        var others = settings
        (others["user"], others["password"]) = ("view_reader", "reads")
        let reader = try await driver.connect(others)
        await #expect { try await reader.script(renaming: old, to: new.name) } throws: {
            ($0 as? DatabaseError)?.message.contains("may not see") == true
        }
        await reader.close()
        // Rights on the whole database stay.
        for sql in ["revoke select on `Old View` from view_reader", "grant select on `\(database)`.* to view_reader"] { try await run(sql) }
        // Those of a dropped view wait for the next one of its name.
        for sql in ["create view `New ``View` as select 2 a", "grant select on `New ``View` to view_reader", "drop view `New ``View`"] { try await run(sql) }
        await #expect { try await connection.script(renaming: old, to: new.name) } throws: {
            ($0 as? DatabaseError)?.message.contains("left on the name New `View, which would apply to this view: view_reader@%") == true
        }
        try await run("revoke select on `New ``View` from view_reader")
        #expect(try await connection.script(renaming: old, to: new.name) == nil)
        try await run(try driver.statement(renaming: old, to: new.name))
        #expect(try await connection.viewDefinition(of: new).query.contains("1"))
        await #expect(throws: DatabaseError.self) { try await connection.viewDefinition(of: old) }
        for sql in ["drop view `New ``View`", "drop user view_reader"] { try await run(sql) }
        await connection.close()
    }

    @Test func routinesAreNotOfferedANewName() {
        #expect(MySQLDriver().capabilities.renamableKinds == [.table, .view])
    }
}

/// Making and dropping databases on a server.
@Suite(.enabled(if: TestServer.shared != nil))
struct MySQLDatabaseTests {
    @Test func aDatabaseIsMadeUnderItsExactNameAndDropped() async throws {
        let driver = MySQLDriver()
        var settings = try #require(TestServer.shared).settings
        // As the app connects to make one: on no database.
        settings["database"] = nil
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
    /// Who could read a dropped database reads the next one of its name.
    @Test func aNewDatabaseWarnsOfRightsLeftOnItsName() async throws {
        let driver = MySQLDriver()
        var settings = try #require(TestServer.shared).settings
        settings["database"] = nil
        let connection = try await driver.connect(settings)
        func run(_ sql: String) async throws { _ = try await connection.run(sql, rowLimit: 1) }
        let name = "left_shop"
        for sql in [
            "drop database if exists \(name)", "drop user if exists shop_reader, shop_careful, shop_pattern",
            "create user shop_reader identified by 'reads'", "create user shop_careful, shop_pattern", "create database \(name)",
        ] { try await run(sql) }
        #expect(try await connection.warning(creatingDatabase: "left_other") == nil)
        for sql in [
            "grant select on \(name).* to shop_reader", "grant select on `left\\_shop`.* to shop_careful",
            // Meant for databases still to be made.
            "grant select on `left%`.* to shop_pattern", "grant select on `lef__shop`.* to shop_pattern",
        ] { try await run(sql) }
        // It is there: the server refuses another.
        #expect(try await connection.warning(creatingDatabase: name) == nil)
        try await run("drop database \(name)")
        let warning = try #require(try await connection.warning(creatingDatabase: name))
        #expect(warning.contains("left on the name left_shop") && warning.hasSuffix(": shop_careful@%, shop_reader@%."))
        #expect(try await connection.warning(creatingDatabase: "left_other") == nil)
        // The warning is true.
        for sql in [
            try driver.statement(creatingDatabase: name, options: [:]), "create table \(name).secret (a int)",
        ] { try await run(sql) }
        var others = settings
        (others["user"], others["password"]) = ("shop_reader", "reads")
        let reader = try await driver.connect(others)
        _ = try await reader.run("select * from \(name).secret", rowLimit: 1)
        // One who may not look is told that, also when it may not list the databases.
        await #expect(throws: DatabaseError.self) { try await reader.databases() }
        #expect(try await reader.warning(creatingDatabase: "left_other")?.contains("may not see") == true)
        await reader.close()
        for sql in ["drop database \(name)", "drop user shop_reader, shop_careful, shop_pattern"] { try await run(sql) }
        await connection.close()
    }

    @Test func aDatabaseTakesItsOptions() async throws {
        let driver = MySQLDriver()
        let connection = try await driver.connect(try #require(TestServer.shared).settings)
        let choices = try await connection.databaseChoices()
        #expect(Set(choices.keys) == Set(try #require(driver.capabilities.databaseOptions).map(\.id)))
        #expect(choices["collation"]?.first { $0.name == "latin1_bin" }?.sets == ["charset": "latin1"])
        func run(_ sql: String) async throws -> [[String?]] { try await connection.run(sql, rowLimit: 9).first?.rows ?? [] }
        for options in [["charset": "latin1", "collation": "latin1_bin"], ["charset": "binary", "collation": "binary"]] {
            _ = try await run("drop database if exists with_options")
            _ = try await run(try driver.statement(creatingDatabase: "with_options", options: options))
            let made = try await run(
                """
                select DEFAULT_CHARACTER_SET_NAME, DEFAULT_COLLATION_NAME from information_schema.SCHEMATA
                where SCHEMA_NAME = 'with_options'
                """)
            #expect(made == [[options["charset"], options["collation"]]])
        }
        _ = try await run(driver.statement(droppingDatabase: "with_options"))
        await connection.close()
    }
}

/// Table sizes and plans, on a connection held to looking. Each test has a
/// database of its own.
@Suite(.enabled(if: TestServer.shared != nil, "no MySQL server: it is not installed, or aMySQLServerStarts says why"))
struct MySQLPlanTests {
    private let driver = MySQLDriver()
    private let secret = "ann@example.com"

    /// Runs `sql` in a new database, then `test` with a connection that may
    /// do anything and one held to looking, both on that database.
    private func looking(
        in database: String, limits: ReadLimits = ReadLimits(), _ statements: [String] = [],
        _ test: (_ writer: any DatabaseConnection, _ looker: any DatabaseConnection) async throws -> Void
    ) async throws {
        var settings = try #require(TestServer.shared).settings
        let maker = try await driver.connect(settings)
        _ = try await maker.run("drop database if exists \(database); create database \(database)", rowLimit: 1)
        await maker.close()
        settings["database"] = database
        let writer = try await driver.connect(settings)
        for sql in orders + statements { _ = try await writer.run(sql, rowLimit: 9) }
        let looker = try await driver.connect(settings)
        try await looker.restrict(to: limits)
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

    /// The server guesses a table's rows from 20 pages picked at random, and
    /// can be off by several times. `orders` has it read more than there are.
    private let orders = [
        "create table digits (d int)", "insert into digits values (0),(1),(2),(3),(4),(5),(6),(7),(8),(9)",
        """
        create table orders (id int primary key, customer int, email varchar(50), key orders_customer (customer), key orders_email (email))
            stats_sample_pages = 1000
        """,
        """
        insert into orders select n, n % 500, concat('u', n) from
            (select a.d + b.d * 10 + c.d * 100 + e.d * 1000 n from digits a, digits b, digits c, digits e) numbers
        """,
        "update orders set email = 'ann@example.com' where id = 7", "analyze table orders",
    ]

    @Test func aPlanNamesItsTablesAndIndexes() async throws {
        try await looking(in: "plan_names") { (_, looker) async throws in
            let plan = try await looker.plan("select * from orders o where o.customer = 7 order by email", values: [])
            #expect(!plan.dependsOnValues && plan.steps.count == 1)
            #expect((plan.steps.first?.cost ?? 0) > 0)
            #expect(all(plan.steps).contains { $0.role == .sort })
            let lookup = try #require(all(plan.steps).first { $0.table != nil })
            #expect(lookup.table == "orders" && lookup.role == .indexLookup && lookup.index == "orders_customer")
            #expect((lookup.rowCount ?? 0) > 5 && (lookup.rowCount ?? 0) < 60)

            let scan = try await looker.plan("select * from `orders` where concat(email, '') = 'x'", values: [])
            #expect(all(scan.steps).contains { $0.role == .scan && $0.table == "orders" })
            let join = try await looker.plan(
                "select a.customer, count(*) from orders a join plan_names.digits as b on a.customer = b.d group by a.customer",
                values: [])
            #expect(all(join.steps).contains { $0.role == .join })
            #expect(Set(all(join.steps).compactMap(\.table)) == ["orders", "digits"])
            let inner = try await looker.plan(
                "select * from digits x where d > (select avg(y.customer) from orders y) union select 1", values: [])
            #expect(Set(all(inner.steps).compactMap(\.table)) == ["orders", "digits"])
            #expect(try await looker.plan("select 1", values: []).steps.map(\.name) == ["No tables used"])
        }
    }

    @Test func aConditionOnOneColumnIsUnderstood() {
        func column(_ condition: String) -> String? { MySQLPlan.column(in: condition).map { "\($0.name) \($0.as)" } }
        #expect(column("(`shop`.`o`.`id` = 5)") == "id number")
        #expect(column("(`o`.`a``b` = 'it\\'s')") == "a`b text")
        #expect(column("((`o`.`at` >= TIMESTAMP'2026-01-01 00:00:00') and (`o`.`at` < TIMESTAMP'2026-02-01 00:00:00'))") == "at itself")
        for other in ["(`o`.`a` = `o`.`b`)", "(lower(`o`.`a`) = 'x')", "((`o`.`a` = 1) and (`o`.`b` = 2))", "(`o`.`a` <> 1)"] {
            #expect(column(other) == nil, "\(other)")
        }
    }

    /// What the advice says of a count is held against what the server does.
    @Test func adviceOnACountDoesNotSayItRunsMoreThanItDoes() async throws {
        try await looking(in: "plan_loops", [
            "create table customers (id int primary key, grp int not null, n int not null, email varchar(20) not null, key (grp, email)) stats_sample_pages = 1000",
            "create table plain (id int primary key, n int not null, email varchar(20) not null) stats_sample_pages = 1000",
            "create table grps (id int primary key, name varchar(20) not null)",
            "create table members (id int primary key, g int not null, customer int not null, key (g)) stats_sample_pages = 1000",
            "create table items (id int primary key, customer int not null, key (customer)) stats_sample_pages = 1000",
            "insert into plain select m.v, m.v % 10, concat('u', m.v) from (select a.d + b.d * 10 + c.d * 100 + e.d * 1000 v from digits a, digits b, digits c, digits e where e.d < 2) m",
            "insert into customers select id, id % 2, n, email from plain", "insert into grps select d, concat('g', d) from digits",
            "insert into members select id, id % 10, id from plain", "insert into items select a.id * 10 + d, (a.id * 10 + d) % 1500 from plain a, digits",
            "create view some_members as select * from members m where exists (select 1 from grps g where g.id = m.g)",
            "analyze table customers, plain, grps, members, items",
        ]) { (writer, looker) async throws in
            func count(_ of: String) -> String { "(select count(*) from items i where i.customer = \(of)) > 0" }
            func check(_ sql: String, isAdvised: Bool) async throws {
                let plan = try await looker.plan(sql, values: [])
                let said = PlanAdvice.onCounts(in: plan).keys.compactMap { all(plan.steps)[$0].testedCount?.runs }.max()
                let text = try await writer.run("explain analyze \(sql)", rowLimit: 9).first?.rows.first?.first ?? nil
                let made = (text ?? "").matches(of: /Aggregate: count\(.*loops=([0-9]+)/).compactMap { Double($0.output.1) }.max() ?? 0
                #expect((said ?? 0) <= made * 1.5, "\(sql)\n\(text ?? "")")
                #expect((said != nil) == isAdvised, "\(sql), made \(made) times\n\(text ?? "")")
            }
            for sql in [
                "select id from customers c where \(count("c.id"))", "select id, \(count("c.id")) has from customers c", "select id from customers c where grp = 1 and \(count("c.id"))",
                "select o.id from grps g join members o on o.g = g.id where \(count("o.customer"))",
                "select id from customers c where \(count("c.id")) order by n limit 10", "select * from (select id, \(count("c.id")) has from customers c) s",
                "select n, count(*) from customers c where \(count("c.id")) group by n",
            ] { try await check(sql, isAdvised: true) }
            for sql in [
                // Pushed into the index, in the list of what is given, and on a table before or after.
                "select * from customers c where grp = 1 and email like '%u1007' and \(count("c.id"))",
                "select id, \(count("c.id")) has from customers c where email = 'u7'",
                "select c.id from plain c join customers o on o.id = c.id where c.email = 'u7' and \(count("o.id"))",
                "select c.id from plain c join customers o on o.id = c.id where o.email = 'u7' and \(count("c.id"))",
                "select * from (select * from plain where email = 'u7' limit 1000) c where \(count("c.id"))",
                "select * from (select id, \(count("c.id")) has from plain c where email = 'u7') s",
                "select (select max(o.id) from customers o where o.id = c.id and \(count("o.id"))) from plain c where email = 'u7'",
                // Left at the first match.
                "select distinct g.name from grps g join members o on o.g = g.id where \(count("o.customer"))",
                "select g.name from grps g where g.id in (select o.g from members o where \(count("o.customer")))",
                "select c.id from plain c left join members o on o.g = c.id where o.id is null and \(count("c.id"))",
                "select id from customers c where \(count("c.id")) limit 10",
                "select id from customers c where email = 'u7' and id in (select id from plain) and \(count("c.id"))",
                "select id, if(email = 'u7', \(count("c.id")), 0) has from customers c",
            ] { try await check(sql, isAdvised: false) }
            // Whether there is advice or not, it must not say too much.
            for sql in [
                "select id from some_members o where \(count("o.customer"))",
                "select g.name from grps g join members o on o.g = g.id where \(count("o.customer")) group by g.name",
                "select g.name, \(count("g.id")) has from grps g join members o on o.g = g.id group by g.name, g.id",
                "select max(id) from customers c where \(count("c.id"))", "select id from customers c where \(count("c.id")) union select id from plain",
                "select grp, \(count("c.grp")) has from customers c group by grp", "select id from customers c order by \(count("c.id")) limit 5",
                "select min(email) from customers c where grp = 1 and \(count("c.id"))", "select n, count(*) from plain c group by n having \(count("c.n"))",
                "select c.id from grps g join plain c where \(count("g.id"))", "select row_number() over (order by n) from customers c where \(count("c.id"))",
            ] {
                let plan = try await looker.plan(sql, values: [])
                try await check(sql, isAdvised: !PlanAdvice.onCounts(in: plan).isEmpty)
            }
        }
    }

    @Test func aCountOnlyToSeeWhetherThereAreAnyGetsAdvice() async throws {
        try await looking(in: "plan_counts", [
            "create table customers (id int primary key, n int, email varchar(20)) stats_sample_pages = 1000", "create table items (id int primary key, customer int, size int, key (customer))",
            "insert into customers select a.d + b.d * 10 + c.d * 100 + e.d * 1000, a.d, concat('u', a.d + b.d * 10 + c.d * 100 + e.d * 1000) from digits a, digits b, digits c, digits e where e.d < 2",
            "insert into items select a.id * 10 + d, (a.id * 10 + d) % 1500, d from customers a, digits", "analyze table customers, items",
        ]) { (_, looker) async throws in
            func advice(_ sql: String) async throws -> [PlanAdvice] {
                Array(await looker.advice(on: try await looker.plan(sql, values: [])).values)
            }
            func count(_ what: String = "count(*)", _ rest: String = "") -> String { "(select \(what) from items i where i.customer = c.id \(rest))" }
            func customers(_ test: String) -> String { "select id from customers c where \(test)" }
            for test in [
                "\(count()) > 0", "\(count()) >= 1", "\(count()) <> 0", "0 < \(count())", "\(count("count(1)")) > 0", count(),
                "\(count("count(*) as k")) > 0",
            ] {
                let found = try await advice(customers(test))
                #expect(found.count == 1 && found.first?.sql == nil, "\(test)")
                #expect(found.first?.reason.contains("rows of items about 2,000 times") == true, "\(test)")
                #expect(found.first?.reason.contains("Use exists (") == true, "\(test)")
            }
            for test in ["\(count()) = 0", "\(count()) < 1", "not \(count()) > 0"] {
                #expect(try await advice(customers(test)).first?.reason.contains("Use not exists (") == true, "\(test)")
            }
            for sql in [
                customers("\(count("count(size)")) > 0"), customers("\(count("count(distinct size)")) > 0"), customers("\(count()) > 5"),
                customers("\(count()) > 10"), customers("\(count()) = n"), customers("\(count()) + 1 > 0"),
                customers("\(count("count(*)", "group by size")) > 0"), customers("\(count("count(*)", "having count(*) > 2")) > 0"),
                customers("\(count("count(*)", "limit 1")) > 0"), customers("\(count("count(*)", "union select count(*) from items where size = c.id")) > 0"),
                customers("(select count(*) from items) > 0"), customers("exists \(count("1"))"),
                "select id, \(count()) from customers c", "select id, \(count()) k from customers c having k > 0",
            ] { #expect(try await advice(sql).isEmpty, "\(sql)") }
            // What is cheaper is tested first, and the server only guesses how many rows that leaves to count for.
            for test in ["email = 'u7' and \(count()) > 0", "\(count()) > 0 and email = 'u7'", "n > 5 and \(count()) > 0", "n > 5 or \(count()) > 0"] {
                #expect(try await advice(customers(test)).isEmpty, "\(test)")
            }
            // The limit stops the rows of `c`, and the sort those of `s`.
            #expect(try await advice("select * from (select id, n, \(count()) > 0 has from customers c limit 10) s order by n").isEmpty)
            // Only the first table of a join is sorted whole, unless it takes a temporary table.
            func joined(_ of: String, _ order: String) -> String {
                """
                select straight_join c.id, o.id from customers c join items o on o.customer = c.id
                where (select count(*) from items i where i.customer = \(of)) > 0 order by \(order) limit 10
                """
            }
            #expect(try await advice(joined("o.size", "c.n")).isEmpty)
            #expect(try await advice(joined("c.n", "c.n")).count == 1)
            #expect(try await advice(joined("o.size", "o.size")).count == 1)
            // How often it runs under a limit, and not how often it could.
            for sql in [customers("\(count()) > 0 limit 10"), "select exists (\(customers("\(count()) > 0")))"] {
                #expect(try await advice(sql).isEmpty, "\(sql)")
            }
            #expect(try await advice(customers("\(count()) > 0 order by n limit 10")).count == 1)
        }
    }


    @Test func anExpressionOnOneColumnIsUnderstood() {
        func wrapped(_ condition: String) -> String? { MySQLPlan.wrappedColumn(in: condition).map { "\($0.name) \($0.wrapper)" } }
        #expect(wrapped("(lower(`t`.`o`.`na``me`) = 'it\\'s')") == "na`me lower" && wrapped("(upper(`o`.`name`) = 'X')") == "name upper")
        #expect(wrapped("(trim(`o`.`name`) = 'x')") == "name trim" && wrapped("(cast(`o`.`at` as date) = DATE'2026-01-01')") == "at day")
        #expect(wrapped("(cast(`o`.`n` as char charset utf8mb4) = '5')") == "n cast")
        #expect(wrapped("(coalesce(`o`.`name`,'') = 'x')") == "name fallback" && wrapped("(ifnull(`o`.`n`,0) = 5)") == "n fallback")
        for other in [
            "(cast(`o`.`at` as date) = '2026-01-01 05:00:00')", "(cast(`o`.`at` as date) = 'x')", "(lower(`o`.`name`) = DATE'2026-01-01')", "(trim(`o`.`name`) = DATE'2026-01-01')", "(lower(`o`.`name`) = 5)", "(trim(`o`.`name`) = 5)", "(cast(`o`.`n` as char charset utf8mb4) = 'x')", "(ifnull(`o`.`n`,0) = 0)", "(coalesce(`o`.`name`,'X') = 'x')", "(coalesce(`o`.`a`,`o`.`b`) = 5)", "(lower(`o`.`name`) = `o`.`other`)",
            "(lower(`o`.`name`) <> 'x')", "(lower(`o`.`name`,'x') = 'y')", "(cast(`o`.`name` as char charset binary) = 'x')", "(year(`o`.`at`) = 2026)",
            "((lower(`o`.`name`) = 'x') and (`o`.`n` = 5))", "(lower(trim(`o`.`name`)) = 'x')", "(lower(`o`.`name`) = <cache>(upper('x')))",
        ] { #expect(wrapped(other) == nil, "\(other)") }
    }

    @Test func someCollationsTellLettersApartByCase() {
        for name in ["utf8mb4_0900_ai_ci", "utf8mb4_general_ci", "utf8mb4_0900_as_ci", "utf8mb4_turkish_ci", "latin1_swedish_ci", "utf8_general_ci"] {
            #expect(MySQLPlan.ignoresCase(name), "\(name)")
        }
        for name in ["utf8mb4_tr_0900_ai_ci", "utf8mb3_tolower_ci", "utf8mb4_bin", "utf8mb4_0900_as_cs", "cp866_general_ci", "latin7_general_ci", "gbk_chinese_ci", ""] {
            #expect(!MySQLPlan.ignoresCase(name), "\(name)")
        }
    }

    /// What the advice says to do is done, and the server uses an index then.
    @Test func anIndexThatIsNotUsedIsExplained() async throws {
        try await looking(in: "plan_unused", [
            """
            create table big (id int primary key, name varchar(20), cased varchar(20) collate utf8mb4_bin, kind varchar(20), n int, at datetime, ts timestamp,
                plain varchar(20), fits varchar(512) collate utf8mb4_bin, wide varchar(513) collate utf8mb4_bin, zeros int(6) unsigned zerofill, turkish varchar(20) collate utf8mb4_tr_0900_ai_ci,
                han varchar(256) character set gb18030, hanzi varchar(257) character set gb18030, key (fits), key (wide), key (zeros), key (turkish), key (han), key (hanzi), key (name), fulltext key (kind), key (cased), key (kind), key (n), key (at), key (ts)) character set utf8mb4 stats_sample_pages = 1000
            """,
            """
            insert into big select n, concat('N', n), concat('C', n), concat('K', n % 3), n, '2020-01-01' + interval n hour, '2020-01-02' + interval n * 2 minute, n, concat('F', n), concat('W', n), n, concat('I', n), concat('H', n), concat('H', n) from
                (select a.d + b.d * 10 + c.d * 100 + e.d * 1000 + f.d * 10000 n from digits a, digits b, digits c, digits e, digits f where f.d < 2) m
            """, "analyze table big",
        ]) { (writer, looker) async throws in
            func advice(_ test: String) async throws -> PlanAdvice? {
                await looker.advice(on: try await looker.plan("select * from big where \(test)", values: [])).values.first
            }
            func usesIndex(_ test: String) async throws -> Bool {
                all(try await looker.plan("select * from big where \(test)", values: []).steps).contains { $0.index != nil }
            }
            for (test, better) in [
                ("date(at) = '2020-02-01'", "at >= '2020-02-01' and at < '2020-02-02'"), ("cast(ts as date) = '2020-01-05'", "ts >= '2020-01-05' and ts < '2020-01-06'"),
                ("lower(name) = 'n5'", "name = 'n5'"), ("upper(name) = 'N5'", "name = 'N5'"), ("cast(n as char) = '5'", "n = 5"),
                ("coalesce(name, '') = 'N5'", "name = 'N5'"), ("ifnull(n, 0) = 5", "n = 5"),
            ] {
                let found = try await advice(test)
                #expect(found != nil && found?.sql == nil && found?.reason.contains("itself") == true, "\(test)")
                #expect(try await usesIndex(better), "\(better)")
                let rows = { (sql: String) in try await writer.run("select id from big where \(sql) order by id", rowLimit: 100).first?.rows }
                #expect(try await rows(test) == rows(better), "\(test)")
            }
            let number = try await advice("name = 5")
            #expect(number?.sql == nil && number?.reason.contains("in quotes") == true)
            for test in [
                // Few kinds, no index, a value that is the fallback, and what is not understood.
                "lower(kind) = 'k1'", "plain = 5", "lower(cased) = 5", "trim(name) = 5", "lower(name) = 5", "ifnull(name, 0) = 5",
                "coalesce(n, '') = 'x'", "coalesce(n, 'none') = ''", "lower(wide) = 'w5'", "cast(zeros as char) = '5'", "lower(hanzi) = 'h5'", "trim(wide) = 'W5'", "lower(plain) = '5'", "coalesce(name, 'x') = 'X'", "length(name) = 3", "date(at) > '2020-02-01'",
                "lower(name) in ('n5', 'n6')", "lower(name) = 'n5' and plain = '5'", "name > 5",
            ] { #expect(try await advice(test) == nil, "\(test)") }
            // Rows stored the old way allow an index 767 bytes, and the lower case of gb18030 can take twice as many as the text.
            _ = try await writer.run("""
                create table old (id int primary key, fits varchar(95) character set gb18030, wide varchar(96) character set gb18030, key (fits), key (wide)) row_format = compact stats_sample_pages = 1000
                """, rowLimit: 1)
            _ = try await writer.run("insert into old select id, name, name from big", rowLimit: 1)
            _ = try await writer.run("analyze table old", rowLimit: 9)
            func onOld(_ test: String) async throws -> PlanAdvice? {
                await looker.advice(on: try await looker.plan("select * from old where \(test)", values: [])).values.first
            }
            #expect(try await onOld("lower(wide) = 'n5'") == nil)
            #expect(try await onOld("trim(wide) = 'N5'")?.sql != nil)
            _ = try await writer.run(try #require(try await onOld("lower(fits) = 'n5'")?.sql), rowLimit: 1)
            for (test, function, name) in [("lower(cased) = 'c5'", "lower", "cased"), ("lower(fits) = 'f5'", "lower", "fits"),
                ("lower(turkish) = 'i5'", "lower", "turkish"), ("lower(han) = 'h5'", "lower", "han"), ("trim(hanzi) = 'H5'", "trim", "hanzi"), ("trim(name) = 'N5'", "trim", "name")] {
                let found = try #require(try await advice(test))
                #expect(found.sql == "CREATE INDEX `big_\(name)_idx` ON `big` ((\(function)(`\(name)`)));", "\(test)")
                _ = try await writer.run(try #require(found.sql), rowLimit: 1)
                #expect(try await usesIndex(test), "\(test)")
                _ = try await writer.run("drop index big_\(name)_idx on big", rowLimit: 1)
            }
        }
    }

    @Test func anIndexIsAdvisedWhereOneIsMissing() async throws {
        try await looking(in: "plan_advice", [
            """
            create table big (id int primary key, customer int, name varchar(20), note text, wide varchar(255), tenth int)
                character set utf8mb4 stats_sample_pages = 1000
            """,
            """
            insert into big select n, n % 5000, concat('n', n), 'x', n, n % 10 from
                (select a.d + b.d * 10 + c.d * 100 + e.d * 1000 + f.d * 10000 n from digits a, digits b, digits c, digits e, digits f where f.d < 4) m
            """, "analyze table big",
        ]) { (writer, looker) async throws in
            func advice(_ sql: String) async throws -> [PlanAdvice] {
                Array(await looker.advice(on: try await looker.plan(sql, values: [])).values)
            }
            let found = try await advice("select * from big b where b.customer = 7")
            #expect(found.map(\.sql) == ["CREATE INDEX `big_customer_idx` ON `big` (`customer`);"])
            #expect(found.first?.reason.contains("only guesses") == true)
            #expect(try await advice("select * from big where name = 'n7'").count == 1)
            // A text compared with a number, a long text, and a range it guesses a third of the rows for.
            for sql in ["name = 7", "note = 'x'", "customer > 7", "id = 7", "customer + 0 = 7"] {
                #expect(try await advice("select * from big where \(sql)").isEmpty, "\(sql)")
            }
            // Of a table in partitions it may read only one.
            _ = try await writer.run("""
                create table parted (id int, tenth int, primary key (id, tenth)) partition by list (tenth)
                    (partition a values in (0, 1, 2, 3, 4), partition b values in (5), partition c values in (6, 7, 8, 9));
                insert into parted select id, tenth from big; analyze table parted
                """, rowLimit: 9)
            #expect(try await advice("select * from parted where tenth = 5").isEmpty)
            // The name must be free, in any case of letters.
            _ = try await writer.run("create index BIG_customer_idx on big (tenth, customer)", rowLimit: 1)
            let renamed = try await advice("select * from big where customer = 7")
            #expect(renamed.map(\.sql) == ["CREATE INDEX `big_customer_idx2` ON `big` (`customer`);"])
            _ = try await writer.run(try #require(renamed.first?.sql), rowLimit: 1)
            _ = try await writer.run("drop index BIG_customer_idx on big; drop index big_customer_idx2 on big", rowLimit: 1)
            // Under a limit it stops early, but not where all the rows are sorted first.
            #expect(try await advice("select * from big where customer = 7 order by name limit 10").count == 1)
            #expect(try await advice("select tenth, count(*) from big where customer = 7 group by tenth limit 10").count == 1)
            for sql in [
                "select * from big where customer = 7 limit 10", "select * from big where customer = 7 order by id limit 10",
                "select * from digits where exists (select 1 from big where customer = 7)",
                "select * from digits where d in (select tenth from big where customer = 7)",
            ] { #expect(try await advice(sql).isEmpty, "\(sql)") }
            // Three guesses of a third make few rows of any table.
            #expect(try await advice("select * from big where customer > 7 and customer < 90 and customer >= 8").isEmpty)
            // A hint leaves a new index out.
            for hint in ["use index (primary)", "b force index (primary)", "as b ignore index (primary)"] {
                #expect(try await advice("select * from big \(hint) where customer = 7").isEmpty, "\(hint)")
            }
            #expect(try await advice("select /*+ NO_INDEX(big) */ * from big where customer = 7").isEmpty)
            #expect(try await advice("select * from big where name = 'n7' collate utf8mb4_bin").isEmpty)
            // The usual text column can be indexed, where the rows are not in an old format.
            #expect(try await advice("select * from big where wide = 'x'").map(\.sql) == ["CREATE INDEX `big_wide_idx` ON `big` (`wide`);"])
            _ = try await writer.run("create index big_wide_idx on big (wide); drop index big_wide_idx on big", rowLimit: 1)
            _ = try await writer.run("create table old_rows row_format=compact as select * from big; analyze table old_rows", rowLimit: 9)
            #expect(try await advice("select * from old_rows where wide = 'x'").isEmpty)
            #expect(try await advice("select * from old_rows where customer = 7").count == 1)
            // With a histogram the server knows.
            _ = try await writer.run("analyze table big update histogram on tenth, customer", rowLimit: 9)
            #expect(try await advice("select * from big where tenth = 3").isEmpty)
            let known = try await advice("select * from big where customer = 7")
            #expect(known.count == 1 && known.first?.reason.contains("guess") == false)
            // The table of a view in another database has the name of one here.
            _ = try await writer.run("""
                drop database if exists plan_advice_far; create database plan_advice_far;
                create table plan_advice_far.big as select * from big;
                create view recent as select * from plan_advice_far.big; analyze table plan_advice_far.big
                """, rowLimit: 9)
            let far = try await advice("select * from recent where customer = 7")
            _ = try await writer.run("drop view recent; drop database plan_advice_far", rowLimit: 1)
            #expect(far.isEmpty)

            _ = try await writer.run(try #require(found.first?.sql), rowLimit: 1)
            #expect(try await advice("select * from big b where b.customer = 7").isEmpty)
        }
    }

    @Test func parametersTakeTheirSampleValues() async throws {
        try await looking(in: "plan_params") { (_, looker) async throws in
            let sql = "select * from orders where customer = ? and id > ? limit ?"
            let plan = try await looker.plan(sql, values: [.number("7"), .number("-1.5"), .number("3")])
            #expect(plan.dependsOnValues)
            // Alone or merged with another.
            #expect(all(plan.steps).contains { $0.index?.contains("orders_customer") == true })
            // A number would not find a text in its index.
            func index(_ value: SampleValue) async throws -> String? {
                all(try await looker.plan("select * from orders where email = ?", values: [value]).steps).compactMap(\.index).first
            }
            #expect(try await index(.text("it's \\ u7")) == "orders_email")
            #expect(try await index(.number("7")) == nil)
            for values in [[], [SampleValue.number("7")], Array(repeating: .number("1"), count: 4)] {
                let error = await #expect(throws: DatabaseError.self) { try await looker.plan(sql, values: values) }
                #expect(error?.isMessageFreeOfValues == true && error?.message.contains("sample value") == true)
            }
            await #expect(throws: DatabaseError.self) {
                try await looker.plan("select ?", values: [.number("1; drop table orders")])
            }
        }
    }

    @Test func oneQueryOnlyAndNoneIsRun() async throws {
        try await looking(in: "plan_single") { (writer, looker) async throws in
            for sql in [
                "select 1; delete from orders", "analyze select * from orders", "analyze table orders", "for connection 1",
                "/*! for connection 1 */", "/*!80000 analyze */ select 1", "format=tree select 1",
                "commit", "orders", "", "drop table orders", "set session transaction read write", "call nothing()",
            ] {
                let error = await #expect(throws: DatabaseError.self, "\(sql)") { try await looker.plan(sql, values: []) }
                #expect(error?.isMessageFreeOfValues == true, "\(sql)")
            }
            // The server starts a comment at `--` before any control character.
            for mark in ["\r", "\u{0B}", "\u{0C}", "\u{01}", "\u{1F}", "\u{7F}"] {
                for hidden in ["for connection 5", "delete from orders"] {
                    let error = await #expect(throws: DatabaseError.self) {
                        try await looker.plan("--\(mark)select\n\(hidden)", values: [])
                    }
                    #expect(error?.isMessageFreeOfValues == true && error?.code == nil, "\(mark.debugDescription) \(hidden)")
                }
            }
            #expect(try await looker.plan("--\r\nselect 1", values: []).steps.count == 1)
            for sql in ["update orders set email = ''", "delete from orders", "insert into digits values (1)", "replace into digits values (1)"] {
                let error = await #expect(throws: DatabaseError.self, "\(sql)") { try await looker.plan(sql, values: []) }
                #expect(error?.message == driver.capabilities.planning?.changesRefusal)
            }
            await #expect(throws: DatabaseError.self) {
                try await looker.plan("with a as (select 1 x) delete from orders where id in (select x from a)", values: [])
            }
            #expect(try await value("select count(*) from orders", writer) == "10000")
            let error = await #expect(throws: DatabaseError.self) {
                try await looker.plan("select *\nform orders where id = 1", values: [])
            }
            #expect(error?.code == "1064" && error?.position == 10)
            #expect(error?.messageForReview == "It has a syntax error, at “form orders where id = 1”.")
            for (sql, message) in [
                ("select emial from orders", "There is no such column: “emial”."),
                ("select * from nothing", "There is no such table: “nothing”."),
                ("select nofn(id) from orders", "There is no such function: “nofn”."),
            ] {
                let error = await #expect(throws: DatabaseError.self) { try await looker.plan(sql, values: []) }
                #expect(error?.messageForReview == message)
            }
        }
    }

    @Test func aBackslashIsReadAsTheSessionReadsIt() async throws {
        try await looking(in: "plan_backslash") { (_, looker) async throws in
            let sql = #"select * from orders where email = 'C:\' and customer = 'a;b'"#
            await #expect(throws: DatabaseError.self) { try await looker.plan(sql, values: []) }
            let mysql = try #require(looker as? MySQLConnection)
            _ = try await mysql.onQueue { try mysql.runBlocking("SET SESSION sql_mode = 'NO_BACKSLASH_ESCAPES'", rowLimit: 0) }
            #expect(try await !looker.plan(sql, values: []).steps.isEmpty)
        }
    }

    /// The server writes the values of a row it has read into a plan, and marks their quotes.
    @Test func aRowCannotPassForAPartOfThePlan() async throws {
        let rows = [
            "create table users (id int primary key, email varchar(90))", "create table logs (id int, email varchar(90))",
            #"insert into users values (7, 'x", "key": "TEXT FROM A ROW", "table": {"table_name": "MORE TEXT"}, "z": "')"#,
            "insert into logs select id, email from orders",
        ]
        try await looking(in: "plan_injected", rows) { (_, looker) async throws in
            let plan = try await looker.plan("select * from users u join logs o on o.email = u.email where u.id = 7", values: [])
            let review = String(decoding: try JSONEncoder().encode(ReviewPlan(connection: "", plan: plan)), as: UTF8.self)
            #expect(!review.contains("TEXT"))
            let steps = all(plan.steps)
            #expect(steps.contains { $0.table == "users" && $0.index == "PRIMARY" })
            #expect(steps.contains { $0.table == "logs" && $0.index == nil && $0.role == .scan })
        }
    }

    @Test func aFunctionDoesNotLiftTheTimeLimit() async throws {
        try await looking(in: "plan_lifts", limits: ReadLimits(seconds: 1)) { (writer, looker) async throws in
            _ = try await writer.run(
                "create function lifts(a int) returns int deterministic no sql begin set session max_execution_time = 0; return 1; end", rowLimit: 1)
            let error = await #expect(throws: DatabaseError.self) {
                try await looker.plan("select * from (select sleep(8) x limit 1) t where 'a' like 'a' escape lifts(1)", values: [])
            }
            #expect(error?.message == "It was stopped after 1 second.")
        }
    }

    @Test func aMergedViewsTableIsNotTakenForAnother() async throws {
        let view = ["create table logs (id int, email varchar(50))", "insert into logs select id, email from orders",
            "create view that_view as select o.id, o.email from logs o"]
        try await looking(in: "plan_view", view) { (_, looker) async throws in
            let steps = all(try await looker.plan("select * from orders o join that_view v on v.id = o.id", values: []).steps)
            #expect(steps.compactMap(\.table) == ["o", "o"])
        }
    }

    @Test func aTableKeepsItsNameWhereAnAliasIsThereTwice() async throws {
        let parts = [
            "create table parts (id int, k int) partition by hash (id) partitions 2",
            "insert into parts select id, customer from orders",
        ]
        try await looking(in: "plan_twice", parts) { (_, looker) async throws in
            for (sql, tables) in [
                ("with c as (select * from orders o where o.customer < 3) select * from c a join c b on a.id = b.customer", ["orders", "orders"]),
                ("select * from (select customer, count(*) n from orders o group by customer) o where o.n > 5", ["orders"]),
                ("select * from parts partition (p0, p1) as p where p.k = 3", ["parts"]),
            ] {
                #expect(all(try await looker.plan(sql, values: []).steps).compactMap(\.table) == tables, "\(sql)")
            }
        }
    }

    @Test func mergedIndexesAreAllNamed() async throws {
        try await looking(in: "plan_merge") { (_, looker) async throws in
            let steps = all(try await looker.plan("select * from orders where customer = 5 or email = 'u7'", values: []).steps)
            let step = try #require(steps.first { $0.table == "orders" })
            #expect(step.role == .indexLookup && step.index?.contains("orders_customer") == true && step.index?.contains("orders_email") == true)
        }
    }

    @Test func aSubqueryLeavesTheCostInPlace() async throws {
        try await looking(in: "plan_cost") { (_, looker) async throws in
            let sql = "select o.id, (select count(*) from digits) n from orders o join digits d on d.d = o.customer"
            let plan = try await looker.plan(sql, values: [])
            #expect(plan.steps.first?.role == .join)
            #expect((plan.steps.first?.cost ?? 0) > 0)
        }
    }

    /// The cost of a query leaves out its subqueries, and that of a subquery is for one run.
    @Test func aStepHasItsOwnCost() async throws {
        try await looking(in: "plan_own") { (_, looker) async throws in
            let sorted = all(try await looker.plan("select * from orders order by concat(email, 'x')", values: []).steps)
            let sort = try #require(sorted.first { $0.role == .sort }), scan = try #require(sorted.first { $0.table == "orders" })
            #expect((scan.ownCost ?? 0) > 0 && (scan.totalRows ?? 0) > 1000)
            #expect((sort.cost ?? 0) >= (sort.ownCost ?? 0) + (scan.ownCost ?? 0) - 0.02)

            let nested = all(try await looker.plan(
                "select d, (select max(o.id) from orders o where o.customer = digits.d and o.id > digits.d) from digits", values: []).steps)
            let inner = try #require(nested.first { $0.table == "orders" })
            #expect(inner.timesRun == 10)
            #expect(abs((inner.ownCost ?? 0) - (inner.cost ?? 0) * 10) < 0.2)

            let join = try await looker.plan(
                "select * from orders o join digits d on d.d = o.customer where o.id > 5", values: [])
            let sum = all(join.steps).reduce(0) { $0 + ($1.ownCost ?? 0) }
            #expect(abs(sum - (join.steps.first?.cost ?? 0)) < 0.05)

            let derived = all(try await looker.plan(
                "select * from (select customer, count(*) n from orders group by customer limit 5) t join digits on d = customer", values: []).steps)
            let costliest = derived.max { ($0.ownCost ?? 0) < ($1.ownCost ?? 0) }
            #expect(costliest?.table == "orders" && costliest?.timesRun == nil)
        }
    }

    /// How often a step runs, and what part of the plan's cost is its own, as
    /// `EXPLAIN ANALYZE` has them for these queries.
    @Test func aStepIsChargedForTheRunsItHas() async throws {
        try await looking(in: "plan_runs") { (writer, looker) async throws in
            _ = try await writer.run(
                """
                set cte_max_recursion_depth = 100000;
                create table c (id int primary key, a int);
                insert into c with recursive n (i) as (select 1 union all select i + 1 from n where i < 1000) select i, i % 7 from n;
                create table o (id int primary key, customer int, total int, key (customer));
                insert into o with recursive n (i) as (select 1 union all select i + 1 from n where i < 50000) select i, i % 1000 + 1, i % 100 from n;
                create table d (id int primary key, c int, key (c));
                insert into d select id, customer from o where id <= 5000;
                analyze table c, o, d;
                """, rowLimit: 1)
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
            let each = 900.0...1100.0

            // Each of these runs for every row of `c`.
            for sql in [
                "select * from c, lateral (select * from o where o.customer = c.id order by total desc limit 3) t",
                "select c.id, (select total from o where o.customer = 5 order by rand() limit 1) from c",
                "select id, row_number() over (order by a) rn, (select count(*) from o where o.customer = c.id) from c",
            ] {
                let read = try await steps(sql).first { $0.table == "o" }
                #expect(isRun(read, each), "\(sql)")
                #expect((read?.ownCost ?? 0) > 0.5, "\(sql)")
            }

            // What is made once stays once inside what runs again.
            var plan = try await steps("select c.id, (select count(*) from o where o.customer = c.id and o.total > (select avg(total) from o o2)) from c")
            let reads = plan.filter { $0.table == "o" }
            #expect(reads.count == 2 && reads.contains { isRun($0, each) } && reads.contains { isRun($0, 1...1) })

            plan = try await steps("select * from c join o on o.customer = c.id")
            #expect((plan.first { $0.table == "o" }?.totalRows ?? 0) > 40000)

            // So does what comes first in a subquery that runs again.
            plan = try await steps("select c.id, (select count(*) from (select * from o where o.customer = c.id order by total limit 3) t) from c")
            #expect(isRun(plan.first { $0.table == "o" }, each) && (plan.first { $0.table == "o" }?.ownCost ?? 0) > 0.5)

            // The rows a subquery gives a join are not known, but those of the join are.
            plan = try await steps("select c.id, (select max(o2.total) from o o2 where o2.customer = c.id) from c where c.id in (select customer from o where total > 50)")
            #expect(plan.filter { $0.table == "o" }.contains { isRun($0, 400...1100) })

            // How many groups there are is not known, nor how often this runs.
            for sql in [
                "select a, count(*), (select max(total) from o where o.customer = c.a) from c group by a",
                "select a, count(*) from c group by a having (select max(total) from o where o.customer = c.a) > 5",
                "select a, count(*) from c group by a order by (select max(total) from o where o.customer = c.a)",
            ] {
                let read = try await steps(sql).first { $0.table == "o" }
                #expect(read != nil && read?.timesRun == nil && read?.ownCost == nil, "\(sql)")
            }

            // Without groups there is one result, and what takes that runs once.
            for sql in [
                "select count(*), (select max(total) from o where o.customer = max(c.id)) m from c",
                "select (select max(total) from o where o.customer = max(c.id)) m from c",
                "select count(*) n from c having n > (select count(*) from o where o.customer = max(c.id))",
            ] {
                let read = try await steps(sql).first { $0.table == "o" }
                #expect(read != nil && read?.timesRun == nil && read?.ownCost != nil && (read?.ownCost ?? 1) < 0.5, "\(sql)")
            }
            // But not what is aggregated, or is asked of the rows.
            for sql in [
                "select sum((select max(total) from o where o.customer = c.id)) m from c",
                "select count(*) from c where (select max(total) from o where o.customer = c.id) > 5",
                "select a, sum((select count(*) from o where o.customer = c.id)) from c group by a",
            ] { #expect(isRun(try await steps(sql).first { $0.table == "o" }, each), "\(sql)") }

            // The table made for `not in` is kept, unless it depends on the row itself.
            plan = try await steps("select c.id, (select count(*) from o where o.customer = c.id and o.total not in (select d.id from d)) from c")
            #expect(isRun(plan.first { $0.table == "d" }, 1...1) && (plan.first { $0.table == "d" }?.ownCost ?? 1) < 0.3)
            #expect(isRun(plan.first { $0.table == "o" }, each))
            plan = try await steps("select c.id, (select count(*) from o where o.customer = c.id and o.total not in (select d.id + 0 from d where d.c > c.a)) from c")
            #expect((plan.first { $0.table == "d" }?.timesRun ?? 0) > 1000)

            // The table after a subquery's rows has its own cost only.
            plan = try await steps("select c.*, d.* from c join d on d.c = c.id where c.id in (select customer from o where total > 98)")
            #expect(plan.max { ($0.ownCost ?? 0) < ($1.ownCost ?? 0) }?.table == "o")
        }
    }

    /// As the server writes them, in the note on a plan.
    @Test func aRewrittenStatementSaysWhichQueriesGiveOneRow() {
        func read(_ text: String) -> [Set<Int>] { [MySQLSelects(text).givesOneRow, MySQLSelects(text).aggregated] }
        #expect(read("/* select#1 */ select count(0) AS `n`,(/* select#2 */ select `t`.`o`.`id` from `t`.`o`) AS `m` from `t`.`c`") == [[1], []])
        // An aggregate in a condition on rows is of the query around.
        #expect(read("/* select#1 */ select (/* select#2 */ select 1 from `t`.`o` where (`t`.`o`.`a` = max(`t`.`c`.`id`))) AS `m` from `t`.`c`") == [[1], []])
        #expect(read("/* select#1 */ select sum((/* select#2 */ select max(`t`.`o`.`a`) from `t`.`o`)) AS `m` from `t`.`c`") == [[1, 2], [2]])
        #expect(read("/* select#1 */ select count(0) AS `n` from `t`.`c` group by `t`.`c`.`a` having (count(0) > 1)") == [[], []])
        #expect(read("/* select#1 */ select count(0) OVER ()  AS `n`,'max(1)' AS `sum(``a``)` from `t`.`c`") == [[], []])
        #expect(read("with `w` as (/* select#3 */ select max(`t`.`c`.`id`) AS `k` from `t`.`c`) /* select#1 */ select `w`.`k` AS `k` from `w`") == [[3], []])
        #expect(read("/* select#1 */ select group_concat(`t`.`c`.`a` order by `t`.`c`.`a` ASC separator ',(') AS `g` from `t`.`c`") == [[1], []])
        #expect(read("/* select#1 */ select 1 AS `1` union /* select#2 */ select count(0) AS `n` from `t`.`c`") == [[2], []])
    }

    @Test func anInvisibleIndexIsNotInUse() async throws {
        try await looking(in: "plan_index") { (writer, looker) async throws in
            _ = try await writer.run("alter table orders alter index orders_email invisible", rowLimit: 1)
            let table = CatalogObject(kind: .table, name: "orders")
            let review = ReviewTable(connection: "", table: table, description: try await looker.describe(table), statistics: .init())
            #expect(Dictionary(uniqueKeysWithValues: review.indexes.map { ($0.name, $0.isInUse) })
                == review.indexes.reduce(into: [:]) { $0[$1.name] = $1.name != "orders_email" })
        }
    }

    /// Its plans could pass a row on to a review.
    @Test func mariaDBIsNotLookedAt() async throws {
        var settings = try #require(TestServer.shared).settings
        settings["database"] = "mysql"
        let connection = try #require(try await driver.connect(settings) as? MySQLConnection)
        try await connection.onQueue { connection.isMariaDB = true }
        let error = await #expect(throws: DatabaseError.self) { try await connection.restrict(to: ReadLimits()) }
        #expect(error?.message == "Plans and table sizes are not available for MariaDB." && error?.isMessageFreeOfValues == true)
        // Not on a connection that was not restricted either.
        await #expect(throws: DatabaseError.self) { try await connection.plan("select 1", values: []) }
        await #expect(throws: DatabaseError.self) { try await connection.statistics(of: CatalogObject(kind: .table, name: "user")) }
        #expect(try await connection.run("select 1", rowLimit: 1).first?.rows == [["1"]])
        await connection.close()
    }

    @Test func windowsAreNoJoin() async throws {
        try await looking(in: "plan_windows") { (_, looker) async throws in
            let one = "select id, row_number() over (partition by customer order by id) n, rank() over (order by email) from orders"
            let alone = all(try await looker.plan(one, values: []).steps)
            #expect(!alone.contains { $0.role == .join } && alone.compactMap(\.table) == ["orders"])
            let two = "select o.id, row_number() over (order by o.email) n from orders o join digits d on d.d = o.customer"
            let join = try #require(all(try await looker.plan(two, values: []).steps).first { $0.role == .join })
            #expect(Set(all(join.steps).compactMap(\.table)) == ["orders", "digits"])
        }
    }

    /// Planning runs a derived table that has one row, and the functions in it.
    @Test func aFunctionRunByPlanningCannotWrite() async throws {
        let function = """
            create function writes(a int) returns int deterministic modifies sql data
            begin insert into digits values (99); return a; end
            """
        try await looking(in: "plan_writes", [function]) { (writer, looker) async throws in
            let sql = "select * from (select writes(5) x limit 1) t join orders o on o.id = t.x"
            _ = try await writer.run("explain format=json \(sql)", rowLimit: 9)
            // MySQL does not run it here, and refuses it all the same.
            _ = try await writer.run("delete from digits where d = 99", rowLimit: 1)
            let error = await #expect(throws: DatabaseError.self) { try await looker.plan(sql, values: []) }
            #expect(error?.code == "1792" && error?.isMessageFreeOfValues == true)
            #expect(try await value("select count(*) from digits where d = 99", writer) == "0")
        }
    }

    @Test func noValueFromARowReachesAReview() async throws {
        let function = """
            create function tells(a int) returns int deterministic reads sql data begin
              declare found varchar(50); select email into found from orders where id = a;
              signal sqlstate '45000' set mysql_errno = 1064, message_text = found; return 1; end
            """
        try await looking(in: "plan_leaks", [function]) { (_, looker) async throws in
            func json(_ value: some Encodable) throws -> String { String(decoding: try JSONEncoder().encode(value), as: UTF8.self) }
            let plan = try await looker.plan(
                "select * from orders a join orders b on b.email = a.email where a.id = 7", values: [])
            #expect(!(try json(ReviewPlan(connection: "", plan: plan)).contains(secret)))
            #expect(all(plan.steps).filter { $0.table == "orders" }.count == 2)
            func leak(_ sql: String) async throws -> Bool {
                do { _ = try await looker.plan(sql, values: []) } catch let error as DatabaseError {
                    #expect(!(try json(ReviewError(connection: "", error)).contains(secret)))
                    return error.message.contains(secret)
                }
                return false
            }
            let isQuoted = try await leak(
                "select * from orders where id = extractvalue(1, concat('~', (select email from orders where id = 7)))")
            #expect(isQuoted)
            // A function can say anything under any code. None is run here, while it prepares or plans.
            for sql in ["select * from orders where email like 'a' escape tells(7)", "select * from (select tells(7) x limit 1) t"] {
                #expect(try await !leak(sql), "\(sql)")
            }
        }
    }

    @Test func planningEndsAtItsLimits() async throws {
        let table = CatalogObject(kind: .table, name: "orders")
        try await looking(in: "plan_limits", limits: ReadLimits(seconds: 1, lockSeconds: 1)) { (writer, looker) async throws in
            let late = await #expect(throws: DatabaseError.self) {
                try await looker.plan("select * from (select sleep(20) x limit 1) t", values: [])
            }
            #expect(late?.kind == .query && late?.message == "It was stopped after 1 second.")
            #expect(late?.isMessageFreeOfValues == true)
            // MySQL would take the hint's time over the session's.
            for hint in ["MAX_EXECUTION_TIME(9000)", "no_icp(t) set_var(max_execution_time = 9000)"] {
                let error = await #expect(throws: DatabaseError.self) {
                    try await looker.plan("select /*+ \(hint) */ * from (select sleep(20) x limit 1) t", values: [])
                }
                #expect(error?.message.contains("hint") == true)
            }
            #expect(try await !looker.plan("select /*+ NO_ICP(orders) */ * from orders", values: []).steps.isEmpty)
        }
        try await looking(in: "plan_locks", limits: ReadLimits(seconds: 15, lockSeconds: 1)) { (writer, looker) async throws in
            _ = try await writer.run("lock tables orders write", rowLimit: 1)
            let error = await #expect(throws: DatabaseError.self) { try await looker.plan("select * from orders", values: []) }
            #expect(error?.message == "The table is locked. It was given up after 1 second.")
            #expect(error?.isMessageFreeOfValues == true)
            _ = try await writer.run("unlock tables", rowLimit: 1)
            #expect(try await looker.statistics(of: table).rowCount != nil)
        }
    }

    @Test func aPlanCanBeStopped() async throws {
        try await looking(in: "plan_stop", limits: ReadLimits(seconds: 15)) { (_, looker) async throws in
            let planning = Task { try await looker.plan("select * from (select sleep(20) x limit 1) t", values: []) }
            try await Task.sleep(for: .milliseconds(500))
            planning.cancel()
            let start = ContinuousClock.now
            let error = await #expect(throws: DatabaseError.self) { try await planning.value }
            #expect(error?.kind == .canceled)
            #expect(ContinuousClock.now - start < .seconds(5))
            // Before its first statement: no other one runs.
            let early = Task {
                while !Task.isCancelled { await Task.yield() }
                return try await looker.plan("select * from (select sleep(20) x limit 1) t", values: [])
            }
            early.cancel()
            let second = ContinuousClock.now
            let stopped = await #expect(throws: DatabaseError.self) { try await early.value }
            #expect(stopped?.kind == .canceled && ContinuousClock.now - second < .seconds(5))
            #expect(try await looker.plan("select 1", values: []).steps.count == 1)
        }
    }

    @Test func lookingAndRunningAreApart() async throws {
        try await looking(in: "plan_apart") { (writer, looker) async throws in
            await #expect(throws: DatabaseError.self) { try await looker.run("select 1", rowLimit: 1) }
            await #expect(throws: DatabaseError.self) { try await looker.maintain("analyze table orders") { _ in } }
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
        try await looking(in: "sizes", ["create view seen as select * from orders"]) { (writer, looker) async throws in
            func statistics(_ name: String, _ kind: CatalogObject.Kind = .table) async throws -> TableStatistics {
                try await looker.statistics(of: CatalogObject(kind: kind, name: name))
            }
            let counted = try await statistics("orders")
            let before = try #require(counted.rowCount)
            #expect((5000...20000).contains(before))
            #expect((counted.bytes ?? 0) > 500_000)
            #expect(try await statistics("seen", .view) == TableStatistics())
            // Read before it grew, and not from what the server kept then.
            _ = try await writer.run("select TABLE_ROWS from information_schema.TABLES where TABLE_NAME = 'orders'", rowLimit: 9)
            for offset in [10000, 20000, 40000] {
                _ = try await writer.run("insert into orders select id + \(offset), customer, email from orders", rowLimit: 1)
            }
            _ = try await writer.run("analyze table orders", rowLimit: 9)
            #expect((try await statistics("orders").rowCount ?? 0) > 3 * before)
            let missing = await #expect(throws: DatabaseError.self) { try await statistics("nothing") }
            #expect(missing?.isMessageFreeOfValues == true)
        }
    }

    @Test func aDatabasesTablesAreListedAtOnce() async throws {
        let more = [
            "create table bare (id int auto_increment primary key) auto_increment = 40 collate utf8mb4_bin",
            "create table old (a int) engine = MyISAM", "create view seen as select * from orders",
            "analyze table orders, bare, old",
        ]
        try await looking(in: "listed", more) { (writer, looker) async throws in
            await #expect(throws: DatabaseError.self) { try await writer.tables(inSchema: nil) }
            let list = try await looker.tables(inSchema: nil)
            #expect(list.columns.map(\.name) == [
                "Engine", "Rows", "Data size", "Index size", "Free space", "Collation", "Next auto-increment", "Created",
            ])
            #expect(list.columns.map(\.kind) == [.text, .estimate, .bytes, .bytes, .bytes, .text, .number, .text])
            #expect(list.rows.map(\.table) == ["bare", "digits", "old", "orders"].map { CatalogObject(kind: .table, name: $0) })
            let (bare, old, bought) = (list.rows[0].values, list.rows[2].values, list.rows[3].values)
            #expect(bare[0] == "InnoDB" && bare[1] == "0" && bare[5] == "utf8mb4_bin" && bare[6] == "40")
            #expect(old[0] == "MyISAM")
            let (rows, bytes) = (Int(bought[1] ?? "") ?? 0, Int(bought[2] ?? "") ?? 0)
            #expect((5000...20000).contains(rows))
            #expect(bytes > 500_000)
            #expect(list.rows.allSatisfy { $0.values[7]?.contains(/^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d$/) == true })
        }
    }

    /// Whoever has it locked would keep all the others from being listed.
    @Test func aLockedTableIsListed() async throws {
        try await looking(
            in: "listed_locks", limits: ReadLimits(seconds: 15, lockSeconds: 1), ["create table free (a int)"]
        ) { (writer, looker) async throws in
            _ = try await writer.run("lock tables orders write", rowLimit: 1)
            #expect(try await looker.tables(inSchema: nil).rows.map(\.table.name) == ["digits", "free", "orders"])
            _ = try await writer.run("unlock tables", rowLimit: 1)

            // One that waits to change it, behind a transaction that has read it.
            _ = try await writer.run("start transaction; select * from orders limit 1", rowLimit: 1)
            var settings = try #require(TestServer.shared).settings
            settings["database"] = "listed_locks"
            let changer = try await driver.connect(settings)
            let change = Task { try await changer.run("alter table orders add more int", rowLimit: 1) }
            let waiting = "select count(*) from information_schema.PROCESSLIST where STATE like 'Waiting for table metadata%' and DB = 'listed_locks'"
            for _ in 0..<500 where try await value(waiting, writer) != "1" { try await Task.sleep(for: .milliseconds(10)) }
            #expect(try await value(waiting, writer) == "1")
            #expect(try await looker.tables(inSchema: nil).rows.map(\.table.name) == ["digits", "free", "orders"])
            _ = try await writer.run("rollback", rowLimit: 1)
            _ = try await change.value
            await changer.close()
        }
    }
}

@Suite struct MySQLTableNamesTests {
    private func names(_ sql: String, _ asked: String...) -> [String] {
        let names = MySQLTableNames(in: sql)
        return asked.map { let table = names.table($0); return (table.schema.map { $0 + "." } ?? "") + table.name }
    }

    @Test func aTableIsFoundByTheNameAQueryGivesIt() {
        #expect(names("select a.x, b c from cust a, shop.ord as b where a.id = b.id", "a", "b", "c") == ["cust", "shop.ord", "c"])
        #expect(names("select 1 from cust", "cust", "other") == ["cust", "other"])
        #expect(names("select 1 from `odd ``one` `T 1` left join y using (id)", "T 1", "y") == ["odd `one", "y"])
        #expect(names("select 1 from a x join b y on f(x.i, y.i) = 1 and y.j in (1, 2), c z", "x", "y", "z") == ["a", "b", "c"])
        #expect(names("select 1 from (a x, b y) join c use index (i) where 1", "x", "y", "c", "i") == ["a", "b", "c", "i"])
        #expect(names("select 1 from (select q.i from a q) d /* from no n */ where s = ' from no n'", "q", "d", "n") == ["a", "d", "n"])
        #expect(names("SELECT 1 FROM a T WHERE i IN (SELECT i FROM b U)", "t", "u") == ["a", "b"])
        #expect(names("select straight_join o.id, x.name from orders o join cust x on x.id = o.c", "o", "x") == ["orders", "cust"])
        #expect(names("select 1 from orders o straight_join cust x on x.id = o.c straight_join t y", "o", "x", "y") == ["orders", "cust", "t"])
        #expect(names("select 1 from parts partition (p0, p1) as p join t partition (p0) join c x", "p", "t", "x") == ["parts", "t", "c"])
        // One name for two tables says nothing.
        #expect(names("select 1 from a t union select 1 from b t", "t") == ["t"])
    }

    @Test func aPlansObjectsOfAnUnknownKindAreStillSteps() throws {
        let text = #"""
            {"query_block": {"select_id": 1, "cost_info": {"query_cost": "2.50"}, "message": "x", "brand_new": {"flag": true, "off": false,
             "nested_loop": [{"table": {"table_name": "c", "access_type": "ref", "key": "k", "rows_examined_per_scan": 10, "filtered": "50.00",
             "attached_condition": "c.n = 'O\"Brien'"}}, {"newer_join": {"table": {"table_name": "<derived2>", "access_type": "ALL"}}}]}}}
            """#
        let steps = try MySQLPlan.steps(fromJSON: text, names: MySQLTableNames(in: "select 1 from cust c"))
        #expect(steps.map(\.name) == ["brand new"] && steps[0].cost == 2.5 && steps[0].role == .other)
        #expect(steps[0].details == [.init("flag", "yes"), .init("message", "x"), .init("query cost", "2.50")])
        let join = try #require(steps[0].steps.first)
        #expect(join.role == .join && join.steps.map(\.table) == ["cust", nil])
        #expect(join.steps[0].index == "k" && join.steps[0].rowCount == 5)
        #expect(join.steps[0].details.contains(.init("attached condition", "c.n = 'O\"Brien'")))
        #expect(join.steps[1].name == "newer join" && join.steps[1].steps[0].role == .scan)
        for bad in ["", "{", "{}", "[]"] {
            #expect(throws: DatabaseError.self) { try MySQLPlan.steps(fromJSON: bad, names: MySQLTableNames(in: "")) }
        }
    }

    @Test func aNameInAWithQueryCountsForEachTimeItIsRead() {
        func names(_ sql: String, _ plan: [String]) -> [String] {
            var names = MySQLTableNames(in: sql)
            names.keepOwnNames(in: plan)
            return plan.map { names.table($0).name }
        }
        #expect(names("with c as (select 1 from orders o) select 1 from c a join c b", ["o", "o"]) == ["orders", "orders"])
        #expect(names("with c (x, y) as (select 1 from orders o), d as (select 1 from c, c e) select 1 from d, d f", ["o", "o", "o", "o"])
            == ["orders", "orders", "orders", "orders"])
        #expect(names("with c as (select 1 from orders o) select 1 from c", ["o", "o"]) == ["o", "o"])
        #expect(names("with recursive c as (select 1 from orders o union all select 1 from c join digits d) select 1 from c", ["o", "d"]) == ["orders", "digits"])
        // MySQL gives what a query reads of itself as a table.
        #expect(MySQLTableNames(in: "with recursive c as (select 1 n union select n from c x) select 1 from c").isWithQuery("X"))
        #expect(!MySQLTableNames(in: "with orders as (select 1 from orders) select 1 from orders").isWithQuery("orders"))
        // It would double with each.
        let many = (1...60).map { "c\($0) as (select 1 from c\($0 - 1) a, c\($0 - 1) b)" }.joined(separator: ", ")
        #expect(names("with c0 as (select 1 from orders o), \(many) select 1 from c60", ["o", "o"]) == ["orders", "orders"])
    }
}

/// Changing the rows of a result, against a real server.
@Suite(.enabled(if: TestServer.shared != nil, "no MySQL server: it is not installed, or aMySQLServerStarts says why"))
struct MySQLRowEditingTests {
    private func connect(_ setup: String = "") async throws -> any DatabaseConnection {
        let connection = try await MySQLDriver().connect(try #require(TestServer.shared).settings)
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
            """
            create table edit_which (id int primary key, name text); create view edit_view as select * from edit_which;
            create table edit_bare (a int); create table edit_isam (id int primary key) engine = myisam;
            create table edit_float (x float primary key); create temporary table edit_temp (id int primary key)
            """)
        let rows = try await editable("select upper(name), name as id, id as k from edit_which x where id > 0", on: connection).in
        #expect(rows.table == CatalogObject(kind: .table, schema: "ttyrant_test", name: "edit_which"))
        #expect(rows.columns.map { $0?.name } == [nil, "name", "id"])
        #expect(rows.key == [2])

        #expect(try await reason("select x.id, y.name from edit_which x join edit_which y", on: connection) == "the query joins tables")
        #expect(try await reason("select name from edit_which", on: connection) == "add “id” to the query to edit these rows")
        #expect(try await reason("select * from edit_bare", on: connection)?.contains("no primary key") == true)
        #expect(try await reason("select * from edit_view", on: connection) != nil)
        #expect(try await reason("select * from edit_view edit_which", on: connection) != nil)
        // A view named as its table is, in another database.
        _ = try await connection.run(
            "create database edit_views; create view edit_views.edit_which as select * from ttyrant_test.edit_which", rowLimit: 1)
        #expect(try await reason("select * from edit_views.edit_which", on: connection) != nil)
        #expect(try await editable("select * from ttyrant_test.edit_which", on: connection).in.key == [0])
        #expect(try await reason("select * from edit_isam", on: connection)?.contains("cannot undo") == true)
        #expect(try await reason("select * from edit_float", on: connection)?.contains("rounded") == true)
        #expect(try await reason("select * from edit_temp", on: connection)?.contains("temporary") == true)
        #expect(try await reason("select * from mysql.user", on: connection)?.contains("the server's own") == true)
        #expect(await connection.reasonToStayOpen() == "holds session state (SET, variables or temporary tables)")
        _ = try await connection.run("set names latin1", rowLimit: 1)
        #expect(try await reason("select * from edit_which", on: connection)?.contains("character set") == true)
        await connection.close()
    }

    @Test func savesUpdatesDeletesAndNewRowsTogether() async throws {
        let connection = try await connect(
            """
            create table edit_all (id int auto_increment primary key, `Name` varchar(40) unique, n int default 7);
            insert into edit_all (`Name`, n) values ('a', 1), ('b', 2), ('c', 3)
            """)
        let (rows, table) = try await editable("select * from edit_all order by id", on: connection)
        let script = try await connection.script(
            for: [
                .insert(values: [.init(1, "it's \\ 'new'")]), .insert(values: []),
                .update(row: rows[0], values: [.init(1, "b"), .init(2, "1")]), .delete(row: rows[1]),
                .update(row: rows[2], values: [.init(0, "030"), .init(2, nil)]),
            ], in: table)
        #expect(
            script.statements.map(\.sql) == [
                "DELETE FROM `ttyrant_test`.`edit_all` WHERE `id` = 2",
                "UPDATE `ttyrant_test`.`edit_all` SET `Name` = 'b' WHERE `id` = 1",
                "UPDATE `ttyrant_test`.`edit_all` SET `id` = 030, `n` = NULL WHERE `id` = 3",
                "INSERT INTO `ttyrant_test`.`edit_all` (`Name`) VALUES ('it''s \\\\ ''new''')",
                "INSERT INTO `ttyrant_test`.`edit_all` () VALUES ()",
            ])
        let keys = try await connection.save(script).keys
        // As the server writes them: 30, and not 030.
        #expect(keys[2] == ["1"] && keys[3] == nil && keys[4] == ["30"])
        let now = try await query("select * from edit_all order by id", on: connection).rows
        #expect(now.first { $0[0] == keys[0]?[0] }.map { Array($0[1...]) } == ["it's \\ 'new'", "7"])
        #expect(now.first { $0[0] == keys[1]?[0] }.map { Array($0[1...]) } == [nil, "7"])
        #expect(now.contains(["1", "b", "1"]) && now.contains(["30", "c", nil]) && now.count == 4)
        #expect(await !connection.isInTransaction())
        await connection.close()
    }

    @Test func oneBadChangeUndoesThemAll() async throws {
        let connection = try await connect(
            """
            create table edit_bad (id int primary key, n tinyint, s varchar(3)); insert into edit_bad values (1, 1, 'a'), (2, 2, 'b'), (3, 3, 'c')
            """)
        var (rows, table) = try await editable("select * from edit_bad order by id", on: connection)
        func changes(_ last: RowChange.Value) -> [RowChange] {
            [.update(row: rows[0], values: [.init(1, "5")]), .delete(row: rows[1]), .update(row: rows[2], values: [last])]
        }
        #expect(try await failure(changes(.init(1, "500")), table, on: connection).change == 2)
        #expect(try await failure(changes(.init(1, "1.5")), table, on: connection).description.contains("whole number"))
        // Without strict mode the server would cut these to fit, and say so in a warning.
        _ = try await connection.run("set sql_mode = ''", rowLimit: 1)
        (rows, table) = try await editable("select * from edit_bad order by id", on: connection)
        #expect(try await failure(changes(.init(1, "500")), table, on: connection).change == 2)
        #expect(try await failure(changes(.init(2, "long")), table, on: connection).change == 2)
        #expect(try await query("select * from edit_bad order by id", on: connection).rows == rows)
        #expect(await !connection.isInTransaction())
        await connection.close()
    }

    @Test func aRowThatIsGoneOrChangedIsNotTouched() async throws {
        let connection = try await connect(
            "create table edit_other (id int primary key, a text, b text); insert into edit_other values (1, 'a', 'b'), (2, 'a', 'b')")
        let other = try await connect()
        let (rows, table) = try await editable("select * from edit_other order by id", on: connection)
        _ = try await other.run("update edit_other set b = 'theirs' where id = 1; delete from edit_other where id = 2", rowLimit: 1)
        let good = RowChange.insert(values: [.init(0, "9")])
        let changed = try await failure([good, .update(row: rows[0], values: [.init(1, "mine")])], table, on: connection)
        #expect(changed.change == 1 && changed.description.hasPrefix("The row has changed"))
        #expect(try await failure([good, .delete(row: rows[1])], table, on: connection).description.contains("no longer there"))
        #expect(try await query("select * from edit_other", on: connection).rows == [["1", "a", "theirs"]])
        await other.close()
        await connection.close()
    }

    @Test(arguments: ["start transaction", "set autocommit = 0"])
    func theUsersTransactionStaysTheirs(_ start: String) async throws {
        let name = start.hasPrefix("set") ? "edit_auto" : "edit_open"
        let connection = try await connect("create table \(name) (id int primary key, a text); insert into \(name) values (1, 'a')")
        let (rows, table) = try await editable("select * from \(name) order by id", on: connection)
        _ = try await connection.run(start, rowLimit: 1)
        let error = try await failure(
            [.update(row: rows[0], values: [.init(1, "x")]), .insert(values: [.init(0, "1")])], table, on: connection)
        #expect(error.change == 1 && !error.endedTransaction)
        _ = try await save([.update(row: rows[0], values: [.init(1, "b")])], table, on: connection)
        #expect(await connection.isInTransaction())
        #expect(try await query("select a from \(name)", on: connection).rows == [["b"]])
        _ = try await connection.run("rollback", rowLimit: 1)
        #expect(try await query("select a from \(name)", on: connection).rows == [["a"]])
        await connection.close()
    }

    /// The server ends the whole transaction of the one it picks.
    @Test func aDeadlockThatTakesTheUsersTransactionIsTold() async throws {
        let connection = try await connect(
            "create table edit_dead (id int primary key, a int); insert into edit_dead values (1, 0), (2, 0), (3, 0), (4, 0), (5, 0)")
        let other = try await connect()
        let (rows, table) = try await editable("select * from edit_dead order by id", on: connection)
        _ = try await connection.run("start transaction; update edit_dead set a = 1 where id = 1", rowLimit: 1)
        // It has written more, so it is not the one picked.
        _ = try await other.run("start transaction; update edit_dead set a = 2 where id > 1", rowLimit: 1)
        let waiting = Task { try await other.run("update edit_dead set a = 2 where id = 1", rowLimit: 1) }
        try await Task.sleep(for: .milliseconds(300))
        let error = try await failure([.delete(row: rows[1])], table, on: connection)
        #expect(error.error.code == "1213" && error.endedTransaction)
        _ = try await waiting.value
        await other.close()
        await connection.close()
    }

    /// The server says nothing of it with the error, so it is asked.
    @Test func aFailedStatementThatEndsTheTransactionIsNoticed() async throws {
        let connection = try await connect(
            "create table ended (id int primary key, a int); insert into ended values (1, 0), (2, 0), (3, 0), (4, 0), (5, 0)")
        _ = try await connection.run("start transaction", rowLimit: 1)
        await #expect(throws: DatabaseError.self) { try await connection.run("select nothing from ended", rowLimit: 1) }
        #expect(await connection.isInTransaction())
        // Being asked leaves what the user may ask for next.
        #expect(try await query("show warnings", on: connection).rows.first?[1] == "1054")
        // It commits first, and then fails.
        await #expect(throws: DatabaseError.self) { try await connection.run("create table ended (id int)", rowLimit: 1) }
        #expect(await !connection.isInTransaction())
        #expect(await connection.reasonToStayOpen() == nil)
        #expect(try await query("show warnings", on: connection).rows.first?[1] == "1050")

        let other = try await connect()
        _ = try await connection.run("start transaction; update ended set a = 1 where id = 1", rowLimit: 1)
        // It has written more, so it is not the one picked.
        _ = try await other.run("start transaction; update ended set a = 2 where id > 1", rowLimit: 1)
        let waiting = Task { try await other.run("update ended set a = 2 where id = 1", rowLimit: 1) }
        try await Task.sleep(for: .milliseconds(300))
        let error = await #expect(throws: DatabaseError.self) {
            try await connection.run("update ended set a = 1 where id = 2", rowLimit: 1)
        }
        #expect(error?.code == "1213")
        _ = try await waiting.value
        _ = try await other.run("rollback", rowLimit: 1)
        await other.close()
        #expect(await !connection.isInTransaction())
        await connection.close()
    }

    @Test func aStopWhileWaitingForARowSavesNothing() async throws {
        let connection = try await connect("create table edit_stop (id int primary key, a text); insert into edit_stop values (1, 'a')")
        let other = try await connect()
        let (rows, table) = try await editable("select * from edit_stop", on: connection)
        _ = try await other.run("start transaction; update edit_stop set a = 'x'", rowLimit: 1)
        let script = try await connection.script(for: [.insert(values: [.init(0, "2")]), .delete(row: rows[0])], in: table)
        let saving = try await started("%FOR UPDATE", on: connection) { try await connection.save(script) }
        connection.cancel()
        let error = await #expect(throws: RowSaveError.self) { try await saving.value }
        #expect(error?.error.kind == .canceled)
        _ = try await other.run("rollback", rowLimit: 1)
        #expect(try await query("select * from edit_stop", on: connection).rows == rows)
        #expect(await !connection.isInTransaction())
        await other.close()
        await connection.close()
    }

    @Test(arguments: ["", "NO_BACKSLASH_ESCAPES"])
    func whatIsTypedIsAValueWhateverItSays(_ mode: String) async throws {
        let name = mode.isEmpty ? "edit_typed" : "edit_typed_bare"
        let connection = try await connect(
            """
            set sql_mode = 'STRICT_ALL_TABLES,\(mode)';
            create table \(name) (id int primary key, bytes varbinary(40), flags bit(8), num decimal(9, 2), doc json, words text);
            insert into \(name) (id) values (1)
            """)
        let words = "\\'); drop table \(name); -- é😀"
        let (rows, table) = try await editable("select * from \(name)", on: connection)
        _ = try await save(
            [.update(row: rows[0], values: [.init(1, "0x00FF"), .init(2, "5"), .init(3, "1.50"), .init(4, "{\"a\": \"'\"}"), .init(5, words)])],
            table, on: connection)
        let now = try await query("select * from \(name)", on: connection).rows[0]
        #expect(now == ["1", "0x00FF", "0x05", "1.50", "{\"a\": \"'\"}", words])
        for (column, text) in [(1, "0x00 or 1=1"), (1, "0xF"), (2, "x"), (3, "1--"), (0, "2 or 1=1"), (0, "0x10")] {
            #expect(try await failure([.update(row: now, values: [.init(column, text)])], table, on: connection).change == 0)
        }
        _ = try await save([.insert(values: [.init(0, "2"), .init(1, "0x"), .init(5, "")])], table, on: connection)
        #expect(try await query("select bytes = '' and words = '' from \(name) where id = 2", on: connection).rows == [["1"]])
        await connection.close()
    }

    @Test func aDeleteThatTakesAnotherChangedRowAlongFailsTheSave() async throws {
        let connection = try await connect(
            """
            create table edit_cascade (id int primary key, parent int, name text, foreign key (parent) references edit_cascade (id) on delete cascade);
            insert into edit_cascade values (1, null, 'a'), (2, 1, 'b'), (3, null, 'c')
            """)
        let (rows, table) = try await editable("select * from edit_cascade order by id", on: connection)
        let error = try await failure([.delete(row: rows[0]), .update(row: rows[1], values: [.init(2, "x")])], table, on: connection)
        #expect(error.change == 1)
        #expect(try await query("select * from edit_cascade order by id", on: connection).rows == rows)
        // One that finds its row and leaves it as it was is fine.
        #expect(try await save([.update(row: rows[2], values: [.init(0, "03")])], table, on: connection).keys == [["3"]])
        await connection.close()
    }

    @Test func namesThatAreReservedWordsAreQuoted() async throws {
        let connection = try await connect(
            "create table `rows` (`rank` int primary key, `groups` text, `system` int); insert into `rows` values (1, 'a', 1), (2, 'b', 2)")
        let (rows, table) = try await editable("select * from `rows` order by 1", on: connection)
        _ = try await save(
            [.update(row: rows[0], values: [.init(1, "x")]), .delete(row: rows[1]), .insert(values: [.init(0, "3"), .init(2, "3")])],
            table, on: connection)
        #expect(try await query("select * from `rows` order by 1", on: connection).rows == [["1", "x", "1"], ["3", nil, "3"]])
        await connection.close()
    }

    @Test(arguments: ["set names latin1", "set time_zone = '+05:00'", "set sql_mode = 'NO_BACKSLASH_ESCAPES'"])
    func aSessionThatReadsValuesOtherwiseSavesNothing(_ setting: String) async throws {
        let name = "edit_session_\(abs(setting.hashValue))"
        let connection = try await connect(
            "create table \(name) (id int primary key, at timestamp null, a text); insert into \(name) values (1, null, 'a')")
        let start = "set names utf8mb4; set time_zone = '+00:00'; set sql_mode = 'STRICT_ALL_TABLES'"
        _ = try await connection.run(start, rowLimit: 1)
        let (rows, table) = try await editable("select * from \(name)", on: connection)
        let change = [RowChange.update(row: rows[0], values: [.init(1, "2026-01-02 10:00:00"), .init(2, "é")])]
        let script = try await connection.script(for: change, in: table)
        _ = try await connection.run(setting, rowLimit: 1)
        await #expect(throws: RowSaveError.self) { try await connection.save(script) }
        await #expect(throws: RowSaveError.self) { try await connection.script(for: change, in: table) }
        _ = try await connection.run(start, rowLimit: 1)
        // Set by the same script, after the rows came.
        let result = try #require(try await connection.run("select * from \(name); \(setting)", rowLimit: 10).first)
        guard case .readOnly = try await connection.editability(of: result) else {
            Issue.record("editable")
            return
        }
        _ = try await connection.run(start, rowLimit: 1)
        #expect(try await query("select * from \(name)", on: connection).rows == rows)
        _ = try await connection.save(script)
        #expect(try await query("select * from \(name)", on: connection).rows == [["1", "2026-01-02 10:00:00", "é"]])
        await connection.close()
    }

    @Test func aSaveCanceledBeforeItStartsSavesNothing() async throws {
        let connection = try await connect("create table edit_early (id int primary key); insert into edit_early values (1)")
        let (rows, table) = try await editable("select * from edit_early", on: connection)
        let script = try await connection.script(for: [.delete(row: rows[0])], in: table)
        let slow = Task { try await connection.run("select sleep(0.5)", rowLimit: 1) }
        try await Task.sleep(for: .milliseconds(100))
        // It waits its turn behind the other.
        let saving = Task { try await connection.save(script) }
        saving.cancel()
        let error = await #expect(throws: RowSaveError.self) { try await saving.value }
        #expect(error?.error.kind == .canceled)
        _ = try? await slow.value
        #expect(try await query("select * from edit_early", on: connection).rows == rows)
        await connection.close()
    }

    @Test func whatTheServerWouldTakeForAnotherValueIsRefused() async throws {
        let connection = try await connect(
            """
            create table edit_other_value (id int auto_increment primary key, e enum('small', 'it''s', '7'), s set('a', 'b', '9'));
            insert into edit_other_value values (1, 'small', 'a')
            """)
        let (rows, table) = try await editable("select * from edit_other_value", on: connection)
        for (column, text) in [(1, "3"), (1, " 3"), (1, "+2"), (2, "5"), (2, "a,2")] {
            #expect(try await failure([.update(row: rows[0], values: [.init(column, text)])], table, on: connection).change == 0)
        }
        for zero in ["0", "00", "-0"] {
            #expect(try await failure([.insert(values: [.init(0, zero)])], table, on: connection).change == 0)
        }
        _ = try await save([.update(row: rows[0], values: [.init(1, "7"), .init(2, "9,b")])], table, on: connection)
        #expect(try await query("select * from edit_other_value", on: connection).rows == [["1", "7", "b,9"]])
        _ = try await save([.update(row: ["1", "7", "b,9"], values: [.init(0, "0"), .init(1, "it's")])], table, on: connection)
        // A row that has the key 0 is found by it.
        _ = try await save([.delete(row: ["0", "it's", "b,9"])], table, on: connection)

        _ = try await connection.run("set sql_mode = 'STRICT_ALL_TABLES,NO_AUTO_VALUE_ON_ZERO'", rowLimit: 1)
        let zero = try await editable("select * from edit_other_value", on: connection).in
        #expect(try await save([.insert(values: [.init(0, "0")])], zero, on: connection).keys == [["0"]])
        await connection.close()
    }

    /// Without strict mode it is stored as three o'clock, with a warning.
    @Test func aTimeThatTheClockSkipsIsRefused() async throws {
        let connection = try await connect("create table edit_skipped (id int primary key, at timestamp null); insert into edit_skipped values (1, null)")
        // 1299 stands for a time that is not there; a zone by name needs tables this server lacks.
        let hasZones = (try? await connection.run("set time_zone = 'America/New_York'", rowLimit: 1)) != nil
        let zone = hasZones ? "America/New_York" : "SYSTEM"
        _ = try await connection.run("set sql_mode = ''; set time_zone = '\(zone)'", rowLimit: 1)
        let (rows, table) = try await editable("select * from edit_skipped", on: connection)
        let change = [RowChange.update(row: rows[0], values: [.init(1, "2026-03-08 02:30:00")])]
        _ = try await connection.run("start transaction", rowLimit: 1)
        let warning = try await connection.run("update edit_skipped set at = '2026-03-08 02:30:00'; show warnings", rowLimit: 5).last?.rows.first
        _ = try await connection.run("rollback", rowLimit: 1)
        if warning?[1] == "1299" {
            #expect(try await failure(change, table, on: connection).error.code == "1299")
        } else {
            // This Mac's zone has no such gap then.
            _ = try await save(change, table, on: connection)
        }
        await connection.close()
    }

    @Test func aSpatialValueIsSavedAsItIsShown() async throws {
        let connection = try await connect(
            """
            create table edit_shapes (id int primary key, p point, g geometry, l linestring, c geometrycollection);
            insert into edit_shapes values
              (1, point(1, 2), point(3, 4), st_geomfromtext('linestring(0 0, 1 1)'), st_geomfromtext('geometrycollection(point(5 6))')), (2, null, null, null, null)
            """)
        let (rows, table) = try await editable("select * from edit_shapes order by id", on: connection)
        _ = try await save([.update(row: rows[1], values: (1...4).map { .init($0, rows[0][$0]) })], table, on: connection)
        #expect(
            try await query("select st_astext(p), st_astext(g), st_astext(l), st_astext(c) from edit_shapes where id = 2", on: connection).rows
                == [["POINT(1 2)", "POINT(3 4)", "LINESTRING(0 0,1 1)", "GEOMETRYCOLLECTION(POINT(5 6))"]])
        await connection.close()
    }

    @Test func locksOnTablesOutliveASave() async throws {
        let connection = try await connect(
            "create table edit_locked (id int primary key); create table edit_unlocked (id int); insert into edit_locked values (1), (2)")
        let (rows, table) = try await editable("select * from edit_locked order by id", on: connection)
        _ = try await connection.run("lock tables edit_locked write", rowLimit: 1)
        _ = try await failure([.delete(row: rows[1]), .insert(values: [.init(0, "1")])], table, on: connection)
        _ = try await save([.delete(row: rows[1])], table, on: connection)
        let error = await #expect(throws: DatabaseError.self) { try await connection.run("select * from edit_unlocked", rowLimit: 1) }
        #expect(error?.code == "1100")
        #expect(try await query("select id, @@autocommit from edit_locked", on: connection).rows == [["1", "1"]])
        _ = try await connection.run("unlock tables", rowLimit: 1)
        await connection.close()
    }

    /// Else the tab would never close its connection when it is idle.
    @Test func aSaveLeavesNothingToStayOpenFor() async throws {
        let connection = try await connect("create table edit_idle (id int primary key, a text)")
        _ = try await connection.run("insert into edit_idle values (1, 'a'), (2, 'b')", rowLimit: 1)
        let (rows, table) = try await editable("select * from edit_idle order by id", on: connection)
        _ = try await save([.update(row: rows[0], values: [.init(1, "x")])], table, on: connection)
        _ = try await query("select * from edit_idle", on: connection)
        _ = try await failure([.insert(values: [.init(0, "1")])], table, on: connection)
        _ = try await query("select * from edit_idle", on: connection)
        #expect(await connection.reasonToStayOpen() == nil)
        // What the user sets is still noticed.
        _ = try await connection.run("set @a = 1; select 1", rowLimit: 1)
        #expect(await connection.reasonToStayOpen() != nil)
        await connection.close()
    }

    @Test func aTimeThatCanComeTwiceIsNoKey() async throws {
        let connection = try await connect("create table edit_twice (device int, at timestamp, note text, primary key (device, at))")
        let zone = try await query("select @@system_time_zone", on: connection).rows[0][0]
        _ = try await connection.run("set time_zone = 'SYSTEM'", rowLimit: 1)
        let reason = try await reason("select * from edit_twice", on: connection)
        #expect(zone == "UTC" ? reason == nil : reason?.contains("can come twice") == true)

        _ = try await connection.run(
            "set time_zone = '+00:00'; insert into edit_twice values (1, '2026-11-01 05:30:00', ''), (1, '2026-11-01 06:30:00', '')", rowLimit: 1)
        let (rows, table) = try await editable("select * from edit_twice order by at", on: connection)
        _ = try await save([.delete(row: rows[0])], table, on: connection)
        #expect(try await query("select * from edit_twice", on: connection).rows == [rows[1]])
        await connection.close()
    }

    /// Without strict mode the server takes what is before the comma.
    @Test func aDecimalHasToBeANumber() async throws {
        let connection = try await connect(
            "set sql_mode = ''; create table edit_decimal (id int primary key, d decimal(9, 2)); insert into edit_decimal values (1, 1)")
        var (rows, table) = try await editable("select * from edit_decimal", on: connection)
        for text in ["12,50", "1,000.00", "5 apples", "", ".", "1e", "--1"] {
            #expect(try await failure([.update(row: rows[0], values: [.init(1, text)])], table, on: connection).change == 0)
        }
        for (text, stored) in [("+1.5", "1.50"), (".5", "0.50"), ("7.", "7.00"), ("1e2", "100.00"), ("-3", "-3.00")] {
            _ = try await save([.update(row: rows[0], values: [.init(1, text)])], table, on: connection)
            rows = try await query("select * from edit_decimal", on: connection).rows
            #expect(rows == [["1", stored]])
        }
        await connection.close()
    }

    @Test func aRowAndItsChildAreDeletedTogether() async throws {
        let connection = try await connect(
            """
            create table edit_family (id int primary key, parent int, foreign key (parent) references edit_family (id) on delete cascade);
            insert into edit_family values (1, null), (2, 1), (3, 2), (4, null)
            """)
        let other = try await connect()
        let (rows, table) = try await editable("select * from edit_family order by id", on: connection)
        // One that someone else took is still missed, though it comes after a delete.
        _ = try await other.run("delete from edit_family where id = 4", rowLimit: 1)
        #expect(try await failure(rows.map { .delete(row: $0) }, table, on: connection).change == 3)
        #expect(try await query("select * from edit_family order by id", on: connection).rows == Array(rows[..<3]))
        #expect(try await save(rows[..<3].map { .delete(row: $0) }, table, on: connection).keys == [nil, nil, nil])
        #expect(try await query("select * from edit_family", on: connection).rows.isEmpty)
        await other.close()
        await connection.close()
    }

    @Test func childrenAreDeletedBeforeTheirParents() async throws {
        let connection = try await connect(
            """
            create table edit_order_plain (id int primary key, parent int, foreign key (parent) references edit_order_plain (id));
            insert into edit_order_plain values (1, null), (2, 1), (3, 2);
            create table edit_order_nulls (id int primary key, parent int, foreign key (parent) references edit_order_nulls (id) on delete set null);
            insert into edit_order_nulls values (1, null), (2, 1), (3, 2);
            create table edit_order_falls (id int primary key, parent int, foreign key (parent) references edit_order_falls (id) on delete cascade);
            insert into edit_order_falls values (1, null), (2, 1), (3, 2);
            """)
        for name in ["edit_order_plain", "edit_order_nulls", "edit_order_falls"] {
            let (rows, table) = try await editable("select * from \(name) order by id", on: connection)
            let script = try await connection.script(for: rows.map { .delete(row: $0) }, in: table)
            // What cascades goes either way, and stays as it was staged.
            #expect(script.statements.map(\.change) == (name == "edit_order_falls" ? [0, 1, 2] : [2, 1, 0]))
            #expect(try await connection.save(script).keys == [nil, nil, nil])
            #expect(try await query("select * from \(name)", on: connection).rows.isEmpty)
        }
        await connection.close()
    }

    @Test func childrenAreFoundByAnyKeyOfTheTable() async throws {
        let connection = try await connect(
            """
            create table edit_order_pair (a int, b int, up_a int, up_b int, primary key (a, b),
              foreign key (up_a, up_b) references edit_order_pair (a, b));
            insert into edit_order_pair values (1, 1, null, null), (1, 2, 1, 1), (2, 1, 1, 2);
            create table edit_order_code (id int primary key, code varchar(20) unique, up varchar(20), foreign key (up) references edit_order_code (code));
            insert into edit_order_code values (1, 'x', null), (2, 'y', 'x'), (3, null, 'y')
            """)
        for name in ["edit_order_pair", "edit_order_code"] {
            let (rows, table) = try await editable("select * from \(name) order by 1, 2", on: connection)
            _ = try await save(rows.map { .delete(row: $0) }, table, on: connection)
            #expect(try await query("select * from \(name)", on: connection).rows.isEmpty)
        }
        await connection.close()
    }

    /// Keys that differ in what they do when the row they refer to goes.
    @Test func eachKeyOrdersTheRowsByItsOwnRule() async throws {
        let connection = try await connect(
            """
            create table edit_order_team (id int primary key, manager int, mentor int, foreign key (manager) references edit_order_team (id),
              foreign key (mentor) references edit_order_team (id) on delete set null);
            insert into edit_order_team values (1, null, null), (2, null, null), (3, null, null), (4, null, 2);
            update edit_order_team set manager = 3 where id = 2; update edit_order_team set manager = 4, mentor = 1 where id = 3;
            create table edit_order_task (id int primary key, parent int, needs int,
              foreign key (parent) references edit_order_task (id) on delete cascade, foreign key (needs) references edit_order_task (id));
            insert into edit_order_task values (1, null, null), (2, 1, null), (3, 1, 2), (4, null, 2)
            """)
        let (team, people) = try await editable("select * from edit_order_team order by id", on: connection)
        // 2 is managed by 3, 3 by 4, and 4 has 2 for a mentor: only the managers count.
        for order in [[0, 1, 2, 3], [3, 2, 1, 0]] {
            let script = try await connection.script(for: order.map { .delete(row: team[$0]) }, in: people)
            let places = script.statements.map { order[$0.change] }
            #expect(places.filter { $0 != 0 } == [1, 2, 3])
            #expect(places.firstIndex(of: 2) ?? 9 < places.firstIndex(of: 0) ?? 0)
        }
        _ = try await save(team.map { .delete(row: $0) }, people, on: connection)
        #expect(try await query("select * from edit_order_team", on: connection).rows.isEmpty)
        let (all, tasks) = try await editable("select * from edit_order_task order by id", on: connection)
        // 4 keeps 2 there, so it goes before 1, which would take 2 along.
        let script = try await connection.script(for: [all[0], all[1], all[3]].map { .delete(row: $0) }, in: tasks)
        #expect(script.statements.map(\.change) == [2, 0, 1])
        await connection.close()
    }

    @Test func rowsWithNoRightOrderAreLeftToTheServer() async throws {
        let connection = try await connect(
            """
            create table edit_order_ring (id int primary key, parent int, foreign key (parent) references edit_order_ring (id));
            insert into edit_order_ring values (1, null), (2, 1), (3, 3); update edit_order_ring set parent = 2 where id = 1;
            create table edit_order_part (id int primary key, parent int, foreign key (parent) references edit_order_part (id));
            insert into edit_order_part values (1, null), (2, 1)
            """)
        let (ring, table) = try await editable("select * from edit_order_ring order by id", on: connection)
        // The server refuses even one that refers to itself, by itself too.
        #expect(try await failure([.delete(row: ring[2])], table, on: connection).error.code == "1451")
        #expect(try await failure(ring[..<2].map { .delete(row: $0) }, table, on: connection).change == 0)
        #expect(try await query("select * from edit_order_ring order by id", on: connection).rows == ring)

        // Without the column that refers, nothing tells which is the child.
        let (part, shown) = try await editable("select id from edit_order_part order by id", on: connection)
        #expect(try await failure(part.map { .delete(row: $0) }, shown, on: connection).change == 0)
        #expect(try await query("select id from edit_order_part order by id", on: connection).rows == part)
        await connection.close()
    }

    /// The catalog has the name as the foreign key was typed with.
    @Test func aKeyToTheTableItselfIsKnownInAnotherCase() async throws {
        let connection = try await connect()
        guard try await query("select @@lower_case_table_names", on: connection).rows != [["0"]] else {
            await connection.close()
            return
        }
        _ = try await connection.run(
            """
            create table edit_order_case (id int primary key, parent int, foreign key (PARENT) references EDIT_ORDER_CASE (ID));
            insert into edit_order_case values (1, null), (2, 1)
            """, rowLimit: 1)
        let (rows, table) = try await editable("select * from edit_order_case order by id", on: connection)
        _ = try await save(rows.map { .delete(row: $0) }, table, on: connection)
        #expect(try await query("select * from edit_order_case", on: connection).rows.isEmpty)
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

    /// Goes to change a row, which is when the server is asked whether it can be.
    func ask() async throws {
        pane.grid.askFirst?({})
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
@Suite(.enabled(if: TestServer.shared != nil, "no MySQL server: it is not installed, or aMySQLServerStarts says why"))
struct MySQLRowGridTests {
    /// A tab, and another connection, once these tables are made.
    private func open(_ setup: String) async throws -> (tab: RowTab, other: any DatabaseConnection) {
        let server = try #require(TestServer.shared)
        let other = try await MySQLDriver().connect(server.settings)
        _ = try await other.run(setup, rowLimit: 1)
        let password = try #require(server.password.addingPercentEncoding(withAllowedCharacters: .alphanumerics))
        return (RowTab(["driver": "mysql", "url": "mysql://tester:\(password)@127.0.0.1:\(server.port)/\(server.database)"]), other)
    }

    private func rows(_ sql: String, _ connection: any DatabaseConnection) async throws -> [[String?]] {
        try #require(try await connection.run(sql, rowLimit: 100).last).rows
    }

    @Test func whatIsChangedInTheGridIsWhatTheTableHas() async throws {
        let (tab, other) = try await open(
            """
            create table grid_all (id int auto_increment primary key, name varchar(80), born date, note text);
            insert into grid_all (name, born, note) values ('Ann', '1990-01-02', 'x'), ('Bo', null, 'y'), ('Cy', '2001-05-06', null)
            """)
        try await tab.run("select * from grid_all order by id")
        try await tab.ask()
        let hostile = "Zoë \"q\" \\ '; drop table grid_all; --"
        try tab.change(0, 1, to: hostile)
        tab.pane.grid.setValue(.null, row: 2, column: 2)
        tab.pane.grid.setValue(.text(""), row: 2, column: 3)
        tab.delete(1)
        // The keyboard is in the name: the server numbers the row.
        tab.pane.grid.addRow()
        try tab.type("New")
        #expect(try await rows("select name from grid_all order by id", other) == [["Ann"], ["Bo"], ["Cy"]])

        #expect(try await tab.save() == nil)
        #expect(
            try await rows("select * from grid_all order by id", other) == [
                ["1", hostile, "1990-01-02", "x"], ["3", "Cy", nil, ""], ["4", "New", nil, nil],
            ])
        #expect(tab.shown(0)[1] == .text(hostile) && tab.shown(2) == [.text("4"), .text("New"), .null, .null])
        #expect(tab.pane.grid.selectedRows == [0, 1, 2] && tab.pane.tablesWithUnsavedRows.isEmpty)
        #expect(tab.pane.footer.stringValue.hasPrefix("Saved 4 rows · 3 rows"))
        // The rows read again can be changed in turn.
        try tab.change(2, 1, to: "Newer")
        #expect(try await tab.save() == nil)
        #expect(try await rows("select name from grid_all where id = 4", other) == [["Newer"]])
        tab.close()
        await other.close()
    }

    @Test func aFailedSaveLeavesTheTableAndTheChanges() async throws {
        let (tab, other) = try await open(
            """
            create table grid_bad (id int primary key, name varchar(80), born date);
            insert into grid_bad values (1, 'a', null), (2, 'b', null), (3, 'c', null)
            """)
        try await tab.run("select * from grid_bad order by id")
        try await tab.ask()
        try tab.change(0, 1, to: "A")
        tab.delete(1)
        try tab.change(2, 2, to: "not a date")
        let before = try await rows("select * from grid_bad order by id", other)
        #expect(try await tab.save()?.contains("not a date") == true)
        #expect(try await rows("select * from grid_bad order by id", other) == before)
        #expect(tab.pane.grid.edits?.count == 3 && tab.pane.grid.selectedRows == [2])

        // Put right, but someone else was at the first row meanwhile.
        try tab.change(2, 2, to: "2020-02-03")
        _ = try await other.run("update grid_bad set name = 'theirs' where id = 1", rowLimit: 1)
        #expect(try await tab.save()?.contains("has changed since the query ran") == true)
        #expect(try await rows("select * from grid_bad order by id", other) == [["1", "theirs", nil], ["2", "b", nil], ["3", "c", nil]])
        #expect(tab.pane.grid.edits?.count == 3 && tab.pane.grid.selectedRows == [0])

        // Without that row's change, the rest can be saved.
        tab.pane.grid.setValue(.text("a"), row: 0, column: 1)
        #expect(try await tab.save() == nil)
        #expect(try await rows("select * from grid_bad order by id", other) == [["1", "theirs", nil], ["3", "c", "2020-02-03"]])
        tab.close()
        await other.close()
    }

    @Test func whatIsSavedInAnOpenTransactionGoesWithIt() async throws {
        let (tab, other) = try await open("create table grid_tx (id int primary key, name varchar(80)); insert into grid_tx values (1, 'a'), (2, 'b')")
        try await tab.run("start transaction")
        try await tab.run("select * from grid_tx order by id")
        try await tab.ask()
        try tab.change(0, 1, to: "A")
        tab.delete(1)
        #expect(try await tab.save() == nil)
        #expect(tab.pane.footer.stringValue.hasPrefix("Saved 2 rows in the open transaction") && tab.pane.status.isInTransaction)
        #expect(tab.shown(0) == [.text("1"), .text("A")])
        #expect(try await rows("select * from grid_tx order by id", other) == [["1", "a"], ["2", "b"]])
        try await tab.run("rollback")
        #expect(try await rows("select * from grid_tx order by id", other) == [["1", "a"], ["2", "b"]])

        try await tab.run("start transaction")
        try await tab.run("select * from grid_tx order by id")
        try await tab.ask()
        try tab.change(0, 1, to: "A")
        #expect(try await tab.save() == nil)
        try await tab.run("commit")
        #expect(try await rows("select * from grid_tx order by id", other) == [["1", "A"], ["2", "b"]])
        tab.close()
        await other.close()
    }

    @Test func aSavedRowTheQueryNoLongerGivesIsSaid() async throws {
        let (tab, other) = try await open("create table grid_gone (id int primary key, name varchar(80)); insert into grid_gone values (1, 'a'), (2, 'a')")
        try await tab.run("select * from grid_gone where name = 'a' order by id")
        try await tab.ask()
        try tab.change(0, 1, to: "b")
        #expect(try await tab.save() == nil)
        #expect(tab.pane.footer.stringValue.hasPrefix("Saved 1 row · 1 not in this result · 1 row"))
        #expect(tab.shown(0) == [.text("2"), .text("a")] && tab.pane.grid.selectedRows.isEmpty)
        #expect(try await rows("select name from grid_gone order by id", other) == [["b"], ["a"]])
        tab.close()
        await other.close()
    }

    /// MySQL does not tell that key, so nothing is selected, and nothing is said to be missing.
    @Test func aNewRowWithAKeyTheServerMakesIsSaved() async throws {
        let (tab, other) = try await open("create table grid_uuid (id varchar(36) default (uuid()) primary key, name varchar(80))")
        try await tab.run("select * from grid_uuid")
        try await tab.ask()
        #expect(tab.pane.grid.edits?.isEmpty == true)
        tab.pane.grid.addRow()
        tab.pane.grid.commitTyping()
        tab.pane.grid.setValue(.text("New"), row: 0, column: 1)
        #expect(try await tab.save() == nil)
        #expect(tab.pane.footer.stringValue.hasPrefix("Saved 1 row · 1 row") && tab.pane.grid.selectedRows == [])
        #expect(tab.shown(0).last == .text("New"))
        #expect(try await rows("select name from grid_uuid", other) == [["New"]])
        tab.close()
        await other.close()
    }

    /// What a query leaves for the statement after it is still there.
    @Test func aQueryKeepsItsWarningsAndRowCount() async throws {
        let (tab, other) = try await open("create table grid_warn (id int primary key, name varchar(80)); insert into grid_warn values (1, 'a'), (2, 'b')")
        try await tab.run("select * from grid_warn where id = '1x'")
        try await tab.run("show warnings")
        #expect(tab.pane.grid.result?.rows.first?[2]?.contains("1x") == true)
        try await tab.run("select sql_calc_found_rows * from grid_warn limit 1")
        try await tab.run("select found_rows()")
        #expect(tab.pane.grid.result?.rows == [["2"]])
        tab.close()
        await other.close()
    }
}
