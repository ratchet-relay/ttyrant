import CFreeTDS
import Darwin
import Foundation
import Synchronization
import Testing

@testable import DatabaseDriver
@testable import SQLServerDriver

/// Servers to test against, which someone else runs: there is none for macOS, so CI runs these
/// tests on Linux. `TTYRANT_TEST_SQLSERVER` names them, as `127.0.0.1:14322,127.0.0.1:14325`,
/// and `TTYRANT_TEST_SQLSERVER_PASSWORD` is the password of `sa`. Without them these tests are skipped,
/// unless `TTYRANT_TEST_SQLSERVER_REQUIRED` is set. CONTRIBUTING.md says how to start them.
enum Servers {
    static let environment = ProcessInfo.processInfo.environment
    static let all = (environment["TTYRANT_TEST_SQLSERVER"] ?? "").split(separator: ",").map(String.init)
    /// One whose certificate is for `localhost` and `sql.example.test`, and the file of its authority.
    static let certified = environment["TTYRANT_TEST_SQLSERVER_TLS"]
    static let authority = environment["TTYRANT_TEST_SQLSERVER_CA"]
    /// An Azure SQL database that knows the account `az` is signed in as: `name.database.windows.net/database`.
    static let azure = environment["TTYRANT_TEST_AZURE_SQL"]
    static var isRequired: Bool { environment["TTYRANT_TEST_SQLSERVER_REQUIRED"] != nil }

    static func settings(_ server: String) -> ConnectionSettings {
        let parts = server.split(separator: ":").map(String.init)
        return ConnectionSettings([
            "host": parts[0], "port": parts.count > 1 ? parts[1] : "1433", "user": "sa",
            "password": environment["TTYRANT_TEST_SQLSERVER_PASSWORD"] ?? "", "encrypt": "trust",
        ])
    }
}

@Test(.enabled(if: Servers.isRequired || !Servers.all.isEmpty, "SQL Server was not tested: TTYRANT_TEST_SQLSERVER names no server"))
func aSQLServerIsThere() async throws {
    #expect(!Servers.all.isEmpty, "TTYRANT_TEST_SQLSERVER_REQUIRED is set, but TTYRANT_TEST_SQLSERVER names no server")
    for server in Servers.all { await (try SQLServerDriver().connect(Servers.settings(server))).close() }
}

/// Passes one connection on to a server, until it is told to go silent without closing it.
final class SilencingProxy: Sendable {
    let port: UInt16
    private let listener: Int32
    private let isSilent = Mutex(false)
    /// Whether it does not even read what is sent.
    private let isBlocked = Mutex(false)
    private let holds = Mutex(false)
    private let near = Mutex<Int32>(-1)
    /// Whether it has been sent something that it does not pass on.
    var isHolding: Bool { holds.withLock { $0 } }

    init(to server: ConnectionSettings) throws {
        func address(_ port: UInt16) -> sockaddr_in {
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = port.bigEndian
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            return address
        }
        func with(_ address: inout sockaddr_in, _ body: (UnsafeMutablePointer<sockaddr>, inout socklen_t) -> Int32) -> Int32 {
            var size = socklen_t(MemoryLayout<sockaddr_in>.size)
            return withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, &size) } }
        }
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        var own = address(0), target = address(try #require(UInt16(server["port"] ?? "")))
        try #require(with(&own) { bind(listener, $0, $1) } == 0 && listen(listener, 1) == 0)
        try #require(with(&own) { getsockname(listener, $0, &$1) } == 0)
        self.listener = listener
        port = UInt16(bigEndian: own.sin_port)
        let far = socket(AF_INET, SOCK_STREAM, 0)
        try #require(with(&target) { connect(far, $0, $1) } == 0)
        Thread.detachNewThread { [self] in
            let near = accept(listener, nil, nil)
            self.near.withLock { $0 = near }
            for (from, to) in [(near, far), (far, near)] {
                Thread.detachNewThread { [self] in
                    var buffer = [UInt8](repeating: 0, count: 65536)
                    while case let count = read(from, &buffer, buffer.count), count > 0 {
                        while isBlocked.withLock({ $0 }) {
                            holds.withLock { $0 = true }
                            usleep(50_000)
                        }
                        if isSilent.withLock({ $0 }) { continue }
                        guard write(to, buffer, count) == count else { break }
                    }
                    shutdown(to, SHUT_RDWR)
                }
            }
        }
    }

    func silence() { isSilent.withLock { $0 = true } }
    /// Ends the connection on the driver's side.
    func hangUp() { shutdown(near.withLock { $0 }, SHUT_RDWR) }
    func block() { isBlocked.withLock { $0 = true } }
    func unblock() { isBlocked.withLock { $0 = false } }
    func close() {
        isBlocked.withLock { $0 = false }
        Darwin.close(listener)
    }
}

@Suite(.enabled(if: !Servers.all.isEmpty, "SQL Server was not tested: TTYRANT_TEST_SQLSERVER names no server"))
struct SQLServerDriverTests {
    private func connect(_ server: String, _ change: (inout ConnectionSettings) -> Void = { _ in }) async throws -> any DatabaseConnection {
        var settings = Servers.settings(server)
        change(&settings)
        return try await SQLServerDriver().connect(settings)
    }

    private func failure(_ connection: any DatabaseConnection, _ sql: String, rowLimit: Int = 100) async -> DatabaseError? {
        do {
            _ = try await connection.run(sql, rowLimit: rowLimit)
            return nil
        } catch { return error as? DatabaseError }
    }

    /// Starts a script and returns once the server is at its `waitfor`. A stop sent earlier can come before what
    /// the script does first.
    private func waiting(_ server: String, _ connection: any DatabaseConnection, _ sql: String) async throws -> Task<DatabaseError?, Never> {
        let id = try #require(try await connection.run("select @@spid", rowLimit: 1).first?.rows.first?.first ?? nil)
        let looker = try await connect(server)
        let task = Task { await failure(connection, sql) }
        let start = ContinuousClock.now
        var isWaiting = false
        while !isWaiting, ContinuousClock.now - start < .seconds(30) {
            isWaiting = try await looker.run(
                "select count(*) from sys.dm_exec_requests where session_id = \(id) and wait_type = 'WAITFOR'", rowLimit: 1
            ).first?.rows == [["1"]]
            if !isWaiting { try await Task.sleep(for: .milliseconds(10)) }
        }
        await looker.close()
        try #require(isWaiting, "The script never got to its waitfor.")
        return task
    }

    /// More than the network holds. So a server that is past it has had all before it read by the driver, which
    /// drops what it has not read when it is stopped.
    private let flood = "select replicate(cast('x' as varchar(max)), 20000000)"

    /// Endless, near enough.
    private let many = "select a.object_id, b.name from sys.all_columns a cross join sys.all_columns b"

    /// More than fits on its way, and yet soon read.
    private let some = "select top 300000 a.object_id from sys.all_columns a cross join sys.all_columns b"

    @Test(arguments: Servers.all) func aConnectionSaysWhereItIs(_ server: String) async throws {
        let connection = try await connect(server)
        #expect(connection.summary.hasPrefix("sa@\(server)/master, SQL Server 20"))
        #expect(connection.place?.login == "sa@\(server)" && connection.place?.product.hasPrefix("SQL Server 20") == true)
        #expect(connection.database == "master")
        #expect(try await connection.databases().contains("tempdb"))
        _ = try await connection.run("use tempdb", rowLimit: 1)
        #expect(await connection.currentDatabase() == "tempdb")
        await connection.close()
        #expect(await failure(connection, "select 1")?.kind == .connection)
    }

    /// A name without brackets is taken as it is written, and every word that is refused as one gets them.
    @Test(arguments: Servers.all) func aNameWithoutBracketsIsTaken(_ server: String) async throws {
        let connection = try await connect(server)
        let dialect = SQLDialect.sqlServer
        let words = dialect.unreservedKeywords.union(dialect.typeNames).union(dialect.functions).union(dialect.tableFunctions)
            .union(["CustomerID", "Order", "Order Details", "é", "a]b", "_a1", "#a"])
        // An alias of a column, a name of a table and one of a column.
        let columns = words.sorted().map { "\(dialect.identifier($0)) int" }.joined(separator: ", ")
        _ = try await connection.run("declare @t table (\(columns)); select a.CustomerID from @t a", rowLimit: 1)
        await connection.close()
    }

    @Test(arguments: Servers.all) func aScriptsTransactionStarts(_ server: String) async throws {
        let connection = try await connect(server)
        let script = TableScript(
            statements: ["create table #a (a int)", "insert #a values (1)"], isAtomic: true, start: SQLDialect.sqlServer.transactionStart)
        _ = try await connection.run(script.sql, rowLimit: 1)
        #expect(try await connection.run("select @@trancount, count(*) from #a", rowLimit: 1).last?.rows == [["0", "1"]])
        let wrong = TableScript(statements: ["create table #b (a int)", "select nope from #a"], isAtomic: true, start: script.start)
        let position = try #require(await failure(connection, wrong.sql)?.position)
        #expect(try #require(wrong.statement(at: position)) == (1, 8))
        await connection.close()
    }

    /// Batches, variables and a procedure: an error is at its own line of the script.
    @Test(arguments: Servers.all) func anErrorInAScriptIsAtItsLine(_ server: String) async throws {
        let connection = try await connect(server)
        let start = "declare @a int = 1\nselect @a\nGO 2\n/* GO\nGO */\ncreate procedure #p @b int as\nbegin\n  select @b\nend\nGO\nexec #p 1\ngo\n"
        #expect(try await connection.run(start, rowLimit: 10).filter { !$0.columns.isEmpty }.count == 3)
        let script = start.replacingOccurrences(of: "#p", with: "#q") + "declare @c int = 2\n\nselect @c,\n  nope from sys.objects\nGO\nselect 2"
        let error = try #require(await failure(connection, script))
        let place = script.unicodeScalars.prefix(try #require(error.position) - 1)
        #expect(String(String.UnicodeScalarView(place)).hasSuffix("select @c,\n  "))
        await connection.close()
    }

    @Test(arguments: Servers.all) func aRefusedSignInSaysWhy(_ server: String) async throws {
        await #expect { try await connect(server) { $0["password"] = "wrong" } } throws: { ($0 as? DatabaseError)?.code == "18456" }
        await #expect { try await connect(server) { $0["database"] = "nosuch" } } throws: { ($0 as? DatabaseError)?.refusesOnlyDatabase == true }
        // The container's certificate is one it signed itself.
        await #expect { try await connect(server) { $0["encrypt"] = nil } } throws: {
            ($0 as? DatabaseError)?.message.contains("certificate was not accepted") == true
        }
    }

    @Test(arguments: Servers.all) func valuesComeBackAsText(_ server: String) async throws {
        let connection = try await connect(server)
        let cases: [(sql: String, type: String, text: String?)] = [
            ("cast(N'é🐘日本' as nvarchar(50))", "nvarchar(50)", "é🐘日本"), ("cast('' as varchar(5))", "varchar(5)", ""),
            ("cast(null as int)", "int", nil), ("cast('ab' as char(4))", "char(4)", "ab  "),
            ("cast(0x0aff as varbinary(4))", "varbinary(4)", "0x0AFF"), ("cast(0x as varbinary(4))", "varbinary(4)", "0x"),
            ("cast(-9223372036854775808 as bigint)", "bigint", "-9223372036854775808"), ("cast(255 as tinyint)", "tinyint", "255"),
            ("cast(-5 as smallint)", "smallint", "-5"), ("cast(1 as bit)", "bit", "1"),
            ("cast(0.1 as float)", "float", "0.1"), ("cast(0.1 as real)", "real", "0.1"), ("cast(5 as float)", "float", "5"),
            ("cast(-1.5 as decimal(9,2))", "decimal(9,2)", "-1.50"), ("cast(-922337203685477.5808 as money)", "money", "-922337203685477.5808"),
            ("cast(-0.0001 as smallmoney)", "smallmoney", "-0.0001"),
            ("cast(12345678901234567890123456789012345678 as decimal(38,0))", "decimal(38,0)", "12345678901234567890123456789012345678"),
            ("cast('0001-01-01' as date)", "date", "0001-01-01"), ("cast('23:59:59.5' as time(1))", "time", "23:59:59.5"),
            ("cast('1753-01-01 23:59:59.997' as datetime)", "datetime", "1753-01-01 23:59:59.997"),
            ("cast('2026-01-02 03:04' as smalldatetime)", "smalldatetime", "2026-01-02 03:04:00"),
            ("cast('9999-12-31 23:59:59.9999999' as datetime2)", "datetime2", "9999-12-31 23:59:59.9999999"),
            ("cast('2026-01-02 01:04:05.1234567 +02:00' as datetimeoffset)", "datetimeoffset", "2026-01-02 01:04:05.1234567 +02:00"),
            ("cast('2026-01-01 23:30:00 -05:30' as datetimeoffset(0))", "datetimeoffset", "2026-01-01 23:30:00 -05:30"),
            ("cast('6F9619FF-8B86-D011-B42D-00C04FC964FF' as uniqueidentifier)", "uniqueidentifier", "6F9619FF-8B86-D011-B42D-00C04FC964FF"),
            ("cast('<a>é</a>' as xml)", "xml", "<a>é</a>"), ("cast('/1/' as hierarchyid)", "udt", "0x58"),
        ]
        for value in cases {
            let result = try #require(try await connection.run("select \(value.sql) as v", rowLimit: 5).first)
            #expect(result.columns == [.init(name: "v", typeName: value.type)], "\(value.sql)")
            #expect(result.rows == [[value.text]], "\(value.sql)")
        }
        // Every thousandth as the server itself writes it.
        let times = try #require(try await connection.run(
            "select top 1000 x, convert(varchar(30), x, 121) from (select dateadd(ms, row_number() over (order by (select 1)), cast('2026-05-05' as datetime)) x from sys.all_columns) t",
            rowLimit: 1000).first)
        #expect(times.rows.count == 1000 && times.rows.allSatisfy { $0[0] == $0[1] })
    }

    @Test(arguments: Servers.all) func aLongValueIsNotCut(_ server: String) async throws {
        let connection = try await connect(server)
        let result = try await connection.run("select replicate(cast(N'é' as nvarchar(max)), 3000000)", rowLimit: 1)
        #expect(result.first?.rows.first?.first??.count == 3_000_000)
    }

    @Test(arguments: Servers.all) func aVariantSaysItCannotBeShown(_ server: String) async throws {
        let connection = try await connect(server)
        let result = try await connection.run("select cast(5 as sql_variant)", rowLimit: 1)
        #expect(result.first?.messages.first?.level == .warning)
        await #expect(throws: DatabaseError.self) {
            try await connection.fetch("select cast(5 as sql_variant)", batchSize: 1, limit: nil) { _, _ in true }
        }
    }

    @Test(arguments: Servers.all) func aBatchIsRunWhole(_ server: String) async throws {
        let connection = try await connect(server)
        let results = try await connection.run(
            """
            declare @t table (i int); insert @t values (1), (2);
            print 'hello'
            select i from @t; update @t set i = i where i = 1
            GO
            create procedure #p as begin select 1 as one; select 2 as two; end
            GO
            exec #p
            GO 2
            """, rowLimit: 100)
        #expect(results.map(\.status) == ["2 rows affected", "2 rows", "1 row affected", "1 row", "1 row", "1 row", "1 row"])
        #expect(results.map(\.rowsAffected) == [2, nil, 1, nil, nil, nil, nil])
        #expect(results[0].messages.map(\.text) == ["hello"] && results[0].messagesBefore == 0)
        #expect(await connection.reasonToStayOpen()?.contains("temporary") == true)
        #expect(try await connection.run("print 'only'", rowLimit: 1) == {
            var result = QueryResult(status: "Done")
            result.messages = [ServerMessage(text: "only")]
            result.messagesBefore = 1
            return [result]
        }())
        #expect(try await connection.run("-- nothing", rowLimit: 1).map(\.status) == ["Done"])
    }

    @Test(arguments: Servers.all) func aBatchGoesOnAfterAFailure(_ server: String) async throws {
        let connection = try await connect(server)
        let sql = "select 1\nselect 1/0\nselect 3\nraiserror('second', 16, 1)\nselect 4\nGO\nselect 5"
        let error = try #require(await failure(connection, sql))
        #expect(error.kind == .query && error.code == "8134" && error.position == 10)
        #expect(error.resultsBefore.map(\.rows) == [[["1"]], [["3"]], [["4"]]])
        #expect(error.resultsBefore[1].messages == [ServerMessage(level: .error, text: "second", position: 30)] && error.place == 1)
        let early = try #require(await failure(connection, "print 'a'\nselect 1/0\nprint 'b'\nselect 2\nprint 'c'"))
        #expect(early.place == 1 && early.resultsBefore.flatMap(\.messages).map(\.text) == ["a", "b", "c"])
        // In the second batch, and at the name the message has.
        let later = try #require(await failure(connection, "select 1\nGO\n\nselect *\n  from nosuch"))
        #expect(later.position == 30 && later.resultsBefore.count == 1)
        // A syntax error: nothing of its batch runs.
        let syntax = try #require(await failure(connection, "select 1\nselec 2"))
        #expect(syntax.code == "102" && syntax.position == 16 && syntax.resultsBefore.isEmpty)
        // Rows before the one that fails are kept.
        let half = try #require(await failure(connection, "select cast(v as int) from (values ('1'), ('2'), ('x')) t(v)"))
        #expect(half.resultsBefore.first?.rows == [["1"], ["2"]])
        #expect(try await connection.run("select 6", rowLimit: 1).first?.rows == [["6"]])
    }

    @Test(arguments: Servers.all) func anErrorInAProcedureSaysWhichLine(_ server: String) async throws {
        let connection = try await connect(server)
        _ = try await connection.run("create procedure #q as\nselect 1\nraiserror('oops', 16, 1)", rowLimit: 1)
        let error = try #require(await failure(connection, "exec #q"))
        #expect(error.position == nil && error.detail?.hasSuffix("line 3.") == true)
        let made = try #require(await failure(connection, "create procedure #r as\nselect 1\nselec 2"))
        #expect(made.position == 39)
    }

    @Test(arguments: Servers.all) func theRowLimitStopsTheBatch(_ server: String) async throws {
        let connection = try await connect(server)
        let one = try await connection.run("\(many)\nGO\nselect 7", rowLimit: 10)
        #expect(one.count == 2 && one[0].rows.count == 10 && one[0].isCutShort && !one[0].mayHaveSkippedRest)
        #expect(one[1].rows == [["7"]])
        // What comes after it in the batch may not run, and the next batch, which may count on it, is not sent.
        _ = try await connection.run("create table #t (i int)", rowLimit: 1)
        let two = try await connection.run("\(many); insert #t values (1)\nGO\ninsert #t values (2)", rowLimit: 10)
        #expect(two.count == 1 && two[0].mayHaveSkippedRest)
        #expect(try await connection.run("select count(*) from #t", rowLimit: 1).first?.rows == [["0"]])
        // Exactly the limit is not cut short.
        #expect(try await connection.run("select top 10 name from sys.all_columns", rowLimit: 10).first?.isCutShort == false)
    }

    /// Stopping a batch rolls back the transaction it is in when XACT_ABORT is on.
    @Test(arguments: Servers.all, [false, true]) func theRowLimitKeepsTheTransaction(_ server: String, aborts: Bool) async throws {
        let connection = try await connect(server)
        _ = try await connection.run("create table #t (i int); set xact_abort \(aborts ? "on" : "off")\nGO\nbegin tran; insert #t values (1)", rowLimit: 1)
        #expect(await connection.isInTransaction())
        let result = try await connection.run("\(aborts ? some : many); insert #t values (2)", rowLimit: 5)
        #expect(result[0].isCutShort && result[0].rows.count == 5)
        #expect(await connection.isInTransaction())
        // With it on the batch was read to its end instead.
        #expect(result[0].mayHaveSkippedRest == !aborts)
        #expect(try await connection.run("select count(*) from #t", rowLimit: 1).first?.rows == [[aborts ? "2" : "1"]])
        #expect(await connection.reasonToStayOpen() == "in a transaction")
        // All in one batch, before the driver could ask.
        let whole = try await connection.run("rollback; set xact_abort \(aborts ? "on" : "off"); begin tran; insert #t values (3); select top 300000 a.object_id from sys.all_columns a cross join sys.all_columns b", rowLimit: 5)
        #expect(whole.last?.isCutShort == true)
        #expect(await connection.isInTransaction())
    }

    /// Stopping a DELETE that gives back what it deletes would undo it.
    @Test(arguments: Servers.all) func aChangeThatGivesRowsIsNotUndone(_ server: String) async throws {
        let connection = try await connect(server)
        _ = try await connection.run("select top 200000 a.object_id i into #t from sys.all_columns a cross join sys.all_columns b", rowLimit: 1)
        let result = try await connection.run("delete #t output deleted.*", rowLimit: 5)
        #expect(result[0].rows.count == 5 && result[0].isCutShort && !result[0].mayHaveSkippedRest)
        #expect(try await connection.run("select count(*) from #t", rowLimit: 1).first?.rows == [["0"]])
    }

    @Test(arguments: Servers.all) func aTransactionLeftOpenIsSaid(_ server: String) async throws {
        let connection = try await connect(server)
        let cut = try await connection.run("begin tran; \(many); commit", rowLimit: 5)
        #expect(cut.last?.messages.last?.text.contains("left a transaction open") == true)
        #expect(cut.last?.messages.last?.notice == "Transaction left open")
        #expect(await connection.isInTransaction())
        // One the script does not end is the user's to leave open.
        let open = try await connection.run("rollback\nGO\nbegin tran; \(many)", rowLimit: 5)
        #expect(open.last?.isCutShort == true)
    }

    @Test(arguments: Servers.all) func whyTheServerEndsTheSessionIsKept(_ server: String) async throws {
        let connection = try await connect(server)
        let error = try #require(await failure(connection, "raiserror('fatal reason', 20, 1) with log"))
        #expect(error.kind == .connection && error.message == "fatal reason" && error.code == "50000")
    }

    @Test(arguments: Servers.all) func theUsersSchemaIsTheOnlyOne(_ server: String) async throws {
        let connection = try await connect(server)
        #expect(await connection.currentSchema() == "dbo")
        #expect(try await connection.schemas() == ["dbo"])
        try await connection.setSchema("dbo")
        await #expect(throws: DatabaseError.self) { try await connection.setSchema("sys") }
    }

    /// Stop pressed while the export was still connecting.
    @Test(arguments: Servers.all) func aStopBeforeTheQueryIsKept(_ server: String) async throws {
        let connection = try await connect(server)
        let start = ContinuousClock.now
        for isFetch in [true, false] {
            let task = Task {
                while !Task.isCancelled { await Task.yield() }
                if isFetch {
                    try await connection.fetch("select count_big(*) from sys.all_columns a cross join sys.all_columns b cross join sys.all_columns c", batchSize: 1, limit: nil) { _, _ in true }
                } else {
                    _ = try await connection.run("waitfor delay '00:00:05'", rowLimit: 1)
                }
            }
            task.cancel()
            await #expect { try await task.value } throws: { ($0 as? DatabaseError)?.kind == .canceled }
        }
        #expect(ContinuousClock.now - start < .seconds(3))
        #expect(try await connection.run("select @@trancount", rowLimit: 1).first?.rows == [["0"]])
    }

    /// Literals, loaded in a session that reads dates the other way round.
    @Test(arguments: Servers.all) func literalsComeBackAsTheyWere(_ server: String) async throws {
        let connection = try await connect(server), driver = SQLServerDriver()
        let long = String(repeating: "é", count: 9000)
        let values: [(type: String, values: [String])] = [
            ("float", ["10", "-0.25", "-0", "1e-07", "1.5e+20"]), ("decimal(9,2)", ["10.00", "-0.25"]),
            ("datetime", ["2026-05-06 10:00:00.003", "2026-12-31 00:00:00.000"]), ("smalldatetime", ["2026-05-06 10:00:00"]),
            ("nvarchar(max)", ["abc\\\ndef", "a\\\r\nb\\\n", "x'\u{301}; select 1 --", "it' + N'x\\\ny' + 'z", long + "\\\n" + long,
                "a\\\rb", "a\\\r\r\nb", "\\\\\n\n\\\n\\\n", "\\\r\\\r\n\\", String(repeating: "x\\\n", count: 10_000), String(repeating: "x\\\r\n", count: 10_000), String(repeating: "x\\\r", count: 10_000)]), ("varchar(max)", ["it's\\\nso"]),
        ]
        for (type, texts) in values {
            let rows = texts.enumerated().map { "(\($0.offset), \(driver.literal($0.element, type: type)))" }.joined(separator: ", ")
            let result = try await connection.run(
                "set dateformat dmy; declare @t table (n int, v \(type)); insert @t values \(rows); select v from @t order by n", rowLimit: 100)
            let back = try #require(result.last).rows.map { $0[0].map { Array($0.utf8) } }
            #expect(back == texts.map { Array($0.utf8) }, "\(type)")
        }
    }

    @Test(arguments: Servers.all) func anErrorOfACalledProcedureIsNotPlacedInTheBatch(_ server: String) async throws {
        let connection = try await connect(server)
        _ = try await connection.run("create procedure #p as\nselect 1\nraiserror('oops', 16, 1)", rowLimit: 1)
        let error = try #require(await failure(connection, "create table #t (i int)\n\n\ninsert #t exec #p"))
        #expect(error.position == nil && error.detail?.hasSuffix("line 3.") == true)
    }

    @Test(arguments: Servers.all) func aStopThatRollsBackSaysSo(_ server: String) async throws {
        let connection = try await connect(server)
        _ = try await connection.run("set xact_abort on\nGO\nbegin tran", rowLimit: 1)
        let running = try await waiting(server, connection, "waitfor delay '00:00:20'")
        connection.cancel()
        let error = try #require(await running.value)
        #expect(error.kind == .canceled && error.rolledBackBefore)
        #expect(await !connection.isInTransaction())
    }

    @Test(arguments: Servers.all) func theRowCountIsLeftForTheNextStatement(_ server: String) async throws {
        let connection = try await connect(server)
        _ = try await connection.run("select top 3 name from sys.all_columns", rowLimit: 10)
        #expect(try await connection.run("select @@rowcount", rowLimit: 1).first?.rows == [["3"]])
    }

    /// Reading the session would replace it, and the SET of an UPDATE is no reason to.
    @Test(arguments: Servers.all) func theRowCountOfAnUpdateIsLeft(_ server: String) async throws {
        let connection = try await connect(server)
        _ = try await connection.run("select top 7 object_id i, 0 n into #t from sys.all_columns", rowLimit: 1)
        for sql in [
            "update #t set n = 1", "declare @n int; set @n = 2; update #t set n = @n",
            "merge #t t using (select 1 x) s on 1 = 1 when matched then update set n = 3;",
        ] {
            _ = try await connection.run(sql, rowLimit: 1)
            #expect(try await connection.run("select @@rowcount", rowLimit: 1).first?.rows == [["7"]], "\(sql)")
        }
    }

    @Test(arguments: Servers.all) func aProcedureGivesTheCountsOfItsStatements(_ server: String) async throws {
        let connection = try await connect(server)
        _ = try await connection.run("""
            create table #t (i int)
            GO
            create procedure #none as delete #t where i = 99; return 0
            GO
            create procedure #two as insert #t values (1), (2), (3); select i from #t; insert #t values (4), (5); return 0
            GO
            create procedure #quiet as set nocount on; insert #t values (6); return 0
            """, rowLimit: 1)
        #expect(try await connection.run("exec #none", rowLimit: 5).map(\.status) == ["0 rows affected"])
        #expect(try await connection.run("exec #two", rowLimit: 5).map(\.status) == ["3 rows affected", "3 rows", "2 rows affected"])
        #expect(try await connection.run("exec #quiet", rowLimit: 5).map(\.status) == ["Done"])
        #expect(try await connection.run("exec('insert #t values (7), (8)')", rowLimit: 5).map(\.status) == ["2 rows affected"])
    }

    @Test(arguments: Servers.all) func anErrorInDynamicSQLIsNotPlacedInTheBatch(_ server: String) async throws {
        let connection = try await connect(server)
        for run in ["exec('select 1/0')", "declare @s nvarchar(50) = N'select 1/0'; exec (@s)", "exec sp_executesql N'select 1/0'"] {
            let error = try #require(await failure(connection, "select 1 as first\n\n\(run)"))
            #expect(error.code == "8134" && error.position == nil && error.detail?.hasPrefix("At line 1 ") == true, "\(run)")
        }
    }

    /// The short form of TRANSACTION.
    @Test(arguments: Servers.all) func anIsolationLevelIsKept(_ server: String) async throws {
        let connection = try await connect(server)
        #expect(await connection.reasonToStayOpen() == nil)
        _ = try await connection.run("set tran isolation level serializable", rowLimit: 1)
        #expect(await connection.reasonToStayOpen() != nil)
    }

    @Test(arguments: Servers.all) func aLongTextIsNotCutBesideAnother(_ server: String) async throws {
        let connection = try await connect(server), driver = SQLServerDriver()
        for type in ["varchar(8000)", "text"] {
            for count in [3999, 4000, 4001, 8000] {
                let rows = [String(repeating: "x", count: count), "é"].map { "(\(driver.literal($0, type: type)))" }.joined(separator: ", ")
                let back = try await connection.run("declare @t table (v \(type)); insert @t values \(rows); select max(datalength(v)) from @t", rowLimit: 5)
                #expect(back.last?.rows == [["\(count)"]], "\(type)")
            }
        }
    }

    @Test(arguments: Servers.all) func aRowVersionIsToldFromBytes(_ server: String) async throws {
        let connection = try await connect(server)
        _ = try await connection.run("create table #t (i int, b binary(8), r rowversion); insert #t (i, b) values (1, 0x01)", rowLimit: 1)
        let columns = try #require(try await connection.run("select * from #t", rowLimit: 5).first).columns
        #expect(columns.map(\.typeName) == ["int", "binary(8)", "rowversion"] && columns.map(\.refusesValues) == [false, false, true])
    }

    /// A network that takes what is sent and gives nothing back, as after a VPN is dropped.
    @Test(arguments: Servers.all) func aStopOnASilentNetworkEnds(_ server: String) async throws {
        let proxy = try SilencingProxy(to: Servers.settings(server))
        defer { proxy.close() }
        let connection = try await connect(server) { $0["host"] = "127.0.0.1"; $0["port"] = String(proxy.port) }
        #expect(try await connection.run("select 1", rowLimit: 1).first?.rows == [["1"]])
        let running = try await waiting(server, connection, "waitfor delay '00:00:30'")
        proxy.silence()
        let start = ContinuousClock.now
        connection.cancel()
        // Lost, not only canceled, so that the tab connects again.
        #expect(await running.value?.kind == .connection)
        #expect(ContinuousClock.now - start < .seconds(20))
    }

    /// One that takes nothing more either, while a batch is on its way.
    @Test(arguments: Servers.all) func aStopWhileSendingEnds(_ server: String) async throws {
        let proxy = try SilencingProxy(to: Servers.settings(server))
        defer { proxy.close() }
        let connection = try await connect(server) { $0["host"] = "127.0.0.1"; $0["port"] = String(proxy.port) }
        proxy.block()
        let running = Task { await failure(connection, "select 1 -- " + String(repeating: "x", count: 1_500_000)) }
        while !proxy.isHolding { try await Task.sleep(for: .milliseconds(20)) }
        let start = ContinuousClock.now
        connection.cancel()
        #expect(await running.value?.kind == .connection)
        #expect(ContinuousClock.now - start < .seconds(15))
    }

    /// While the driver looks for where its batches end. Only the connection is told, as by the app's Stop.
    @Test(arguments: Servers.all) func aStopBeforeALargeScriptIsSentCounts(_ server: String) async throws {
        let connection = try #require(try await connect(server) as? SQLServerConnection)
        let script = "waitfor delay '00:00:05' -- " + String(repeating: "x", count: 8_000_000)
        let running = Task { await failure(connection, script) }
        let start = ContinuousClock.now
        while !connection.takesAStop, ContinuousClock.now - start < .seconds(30) { try await Task.sleep(for: .milliseconds(1)) }
        connection.cancel()
        #expect(await running.value?.kind == .canceled)
    }

    /// The server can take a moment to notice that its last connection is closed, and refuses until then (15434).
    private func dropLogin(_ name: String, _ admin: any DatabaseConnection) async throws {
        for _ in 0..<50 {
            guard let error = await failure(admin, "drop login \(name)") else { return }
            guard error.code == "15434" else { throw error }
            try await Task.sleep(for: .milliseconds(100))
        }
        Issue.record("The login \(name) is still in use.")
    }

    @Test(arguments: Servers.all) func theLoginsLanguageIsKept(_ server: String) async throws {
        let admin = try await connect(server)
        let name = "ttyrant_l_\(UUID().uuidString.prefix(8))", password = Servers.settings(server)["password"] ?? ""
        _ = try await admin.run("create login \(name) with password = N'\(password.replacingOccurrences(of: "'", with: "''"))', default_language = British, check_policy = off", rowLimit: 1)
        let connection = try await connect(server) { $0["user"] = name }
        #expect(try await connection.run("select @@language, @@datefirst, month(cast('06/05/2026' as datetime))", rowLimit: 1).first?.rows == [["British", "1", "5"]])
        await connection.close()
        try await dropLogin(name, admin)
    }

    /// Many errors in one batch: where each is, is looked for only when that is shown.
    @Test(arguments: Servers.all) func manyFailuresAreSoonRead(_ server: String) async throws {
        let connection = try await connect(server)
        _ = try await connection.run("create table #t (i int primary key); insert #t values (1)", rowLimit: 1)
        let start = ContinuousClock.now
        let error = try #require(await failure(connection, String(repeating: "insert #t values (1) -- \(String(repeating: "x", count: 300))\n", count: 1200)))
        #expect(error.code == "2627" && error.position == 1)
        // The second is on the second line, after 325 characters.
        #expect(error.resultsBefore.flatMap(\.messages).first { $0.level == .error }?.position == 326)
        // With a look for each it would be minutes.
        #expect(ContinuousClock.now - start < .seconds(30))
    }

    @Test(arguments: Servers.all) func onlySoManyResultsAreKept(_ server: String) async throws {
        let connection = try await connect(server)
        let results = try await connection.run("declare @i int = 0; while @i < 3000 begin select @i as i; set @i += 1 end", rowLimit: 5)
        #expect(results.count == 1000 && results.last?.rows == [["999"]])
        #expect(results.last?.messages.map(\.text) == ["Only the first 1,000 results are kept. 2,000 more were left out."])
        #expect(try await connection.run("select 7", rowLimit: 1).first?.rows == [["7"]])
    }

    @Test(arguments: Servers.all) func onlySoManyMessagesAreKept(_ server: String) async throws {
        let connection = try await connect(server)
        let running = try await waiting(server, connection, """
            declare @i int = 1; while @i <= 3000 begin print concat('row ', @i); set @i += 1 end
            \(flood)
            waitfor delay '00:00:30'
            """)
        connection.cancel()
        let stopped = try #require(await running.value)
        #expect(stopped.kind == .canceled && stopped.resultsBefore.count == 1)
        let said = try #require(stopped.resultsBefore.first).messages
        #expect(said.count == 1001 && said[1000].level == .warning && said[1000].text.hasPrefix("Only the first 1,000 messages are kept.") && said[0].text == "row 1")
        // An error from before the stop is kept, where it came.
        let failing = try await waiting(server, connection, "print 'a'\nselect 1/0\nprint 'b'\n\(flood)\nwaitfor delay '00:00:30'")
        connection.cancel()
        let after = try #require(await failing.value)
        #expect(after.kind == .canceled && after.resultsBefore.flatMap(\.messages).map(\.level) == [.info, .error, .info])
        // The next run counts from the start, and errors by themselves. One after those that are left out still fails it.
        let error = try #require(await failure(connection, """
            declare @i int = 0; while @i < 2500 begin print 'a'; raiserror('no', 16, 1); set @i += 1 end
            select 1 a
            """))
        #expect(error.message == "no" && error.resultsBefore.last?.rows == [["1"]])
        let messages = error.resultsBefore.flatMap(\.messages)
        // The first error is the run's own.
        #expect(messages.count { $0.text == "a" } == 1000 && messages.count { $0.level == .error } == 999)
        #expect(messages.filter { $0.level == .warning }.map(\.text) == ["messages", "errors"].map { "Only the first 1,000 \($0) are kept. 1,500 more were left out." })
        #expect(try await connection.run("print 'b'", rowLimit: 1).first?.messages.map(\.text) == ["b"])
    }

    @Test(arguments: Servers.all) func anInsertLeavesOutWhatTheServerFillsIn(_ server: String) async throws {
        let connection = try await connect(server), driver = SQLServerDriver()
        let name = "ttyrant_c_\(UUID().uuidString.prefix(8))"
        _ = try await connection.run("""
            use tempdb
            GO
            create table dbo.\(name) (Id int identity primary key, qty int, Total as qty * 2, r rowversion,
                a datetime2 generated always as row start, b datetime2 generated always as row end, period for system_time (a, b))
            create table \(name)_from (id int identity, v int); insert \(name)_from values (5)
            """, rowLimit: 1)
        #expect(try await connection.columnsRefusingValues(in: "dbo.[\(name)]") == ["Total", "r", "a", "b"])
        #expect(try await connection.columnsRefusingValues(in: "\(name)_from") == [])
        for none in ["nosuch", "master.dbo.\(name)", "not a 'name'"] { #expect(try await connection.columnsRefusingValues(in: none) == nil, "\(none)") }
        // The identity of another table is a plain number here.
        for (column, id) in [("qty", "1"), ("Id", "40")] {
            let around = try #require(driver.givingIdentities(to: name, columns: [column]))
            _ = try await connection.run("\(around.before)\nGO\ninsert into \(name) (\(column)) values (40);\nGO\n\(around.after)", rowLimit: 1)
            #expect(try await connection.run("select max(Id) from \(name)", rowLimit: 1).first?.rows == [[id]], "\(column)")
        }
        _ = try await connection.run("drop table \(name), \(name)_from", rowLimit: 1)
    }

    /// Where a count is checked before the commit.
    @Test(arguments: Servers.all) func theRowCountIsLeftInATransactionToo(_ server: String) async throws {
        let connection = try await connect(server)
        for sql in ["select top 7 object_id i into #t from sys.all_columns", "begin tran", "delete #t"] { _ = try await connection.run(sql, rowLimit: 1) }
        #expect(try await connection.run("select @@rowcount", rowLimit: 1).first?.rows == [["7"]])
        #expect(await connection.isInTransaction())
        // An error can end it, and that is seen.
        _ = try await connection.run("set xact_abort on", rowLimit: 1)
        #expect(await failure(connection, "insert #t select 1/0")?.rolledBackBefore == true)
        #expect(await !connection.isInTransaction())
    }

    /// Its own COMMIT is past the rows.
    @Test(arguments: Servers.all, ["", "set xact_abort on;"]) func aProcedureRunsToItsEnd(_ server: String, _ setting: String) async throws {
        let connection = try await connect(server)
        _ = try await connection.run("create table #t (i int); insert #t values (1)", rowLimit: 1)
        _ = try await connection.run(
            "create procedure #p as \(setting) begin tran; update #t set i = 2; select top 100000 a.object_id from sys.all_columns a cross join sys.all_columns b; commit", rowLimit: 1)
        let result = try #require(try await connection.run("exec #p", rowLimit: 5).last { !$0.columns.isEmpty })
        #expect(result.rows.count == 5 && result.isCutShort && !result.mayHaveSkippedRest)
        #expect(await !connection.isInTransaction())
        #expect(try await connection.run("select i from #t", rowLimit: 1).first?.rows == [["2"]])
    }

    @Test(arguments: Servers.all, ["xml", "profile"]) func aPlanAfterEachQueryHidesNoTransaction(_ server: String, _ kind: String) async throws {
        let connection = try await connect(server)
        _ = try await connection.run("set statistics \(kind) on", rowLimit: 1)
        _ = try await connection.run("begin tran", rowLimit: 1)
        #expect(await connection.isInTransaction())
        _ = try await connection.run("rollback", rowLimit: 1)
        #expect(await !connection.isInTransaction())
    }

    /// Half of a character: the rows go on, and so do the batches, but no file is written with it.
    @Test(arguments: Servers.all) func aCharacterThatCannotBeConvertedIsSaid(_ server: String) async throws {
        let connection = try await connect(server)
        let half = "select left(N'🐘' collate Latin1_General_CI_AS, 1) a, 1 b union all select N'ok', 2"
        let results = try await connection.run("\(half)\nGO\nselect 3", rowLimit: 10)
        #expect(results.count == 2 && results[0].rows.count == 2 && results[0].rows.last == ["ok", "2"])
        #expect(results[0].messages.first?.level == .warning && results[1].messages.isEmpty)
        await #expect { try await connection.fetch(half, batchSize: 10, limit: nil) { _, _ in true } } throws: {
            ($0 as? DatabaseError)?.message.contains("could not be converted") == true
        }
        #expect(try await connection.run("select 1", rowLimit: 1).first?.rows == [["1"]])
    }

    /// Past its first rows, with an error that is said or caught.
    @Test(arguments: Servers.all) func aQueryThatFailsAfterRows(_ server: String) async throws {
        let connection = try await connect(server)
        let query = "select 10 / (3 - n) from (values (1), (2), (3)) t(n)"
        let error = try #require(await failure(connection, query))
        #expect(error.code == "8134" && error.resultsBefore.first?.rows.count == 2)
        await #expect { try await connection.fetch(query, batchSize: 10, limit: nil) { _, _ in true } } throws: { ($0 as? DatabaseError)?.code == "8134" }
        let caught = try await connection.run("begin try \(query) end try begin catch select 'caught' end catch\nGO\nselect 5", rowLimit: 10)
        #expect(caught.filter { !$0.columns.isEmpty }.map(\.rows.last) == [["10"], ["caught"], ["5"]])
    }

    @Test(arguments: Servers.all) func aQueryIsExportedWithItsGo(_ server: String) async throws {
        let connection = try await connect(server)
        let rows = Mutex<[[String?]]>([])
        for sql in ["select 7 a from sys.schemas where name = 'dbo'\nGO", "\nGO\nselect 7 a from sys.schemas where name = 'dbo'\nGO -- end\n"] {
            try await connection.fetch(sql, batchSize: 5, limit: nil) { _, some in rows.withLock { $0 += some }; return true }
        }
        #expect(rows.withLock { $0 } == [["7"], ["7"]])
        // Its error is placed in the text it came from.
        let text = "GO\nselect nope from sys.schemas\nGO"
        await #expect { try await connection.fetch(text, batchSize: 5, limit: nil) { _, _ in true } } throws: {
            ($0 as? DatabaseError)?.position == 11
        }
    }

    @Test(arguments: Servers.all) func aColumnWithoutANameGetsOne(_ server: String) async throws {
        let connection = try await connect(server)
        let result = try await connection.run("select 1 a, 2, 3 column4, 4", rowLimit: 1)
        #expect(result[0].columns.map(\.name) == ["a", "column2", "column4", "column4_"])
    }

    /// What the export writes for the types of .NET is loaded without a cast.
    @Test(arguments: Servers.all) func typesOfDotNetAreLoadedAsBytes(_ server: String) async throws {
        let connection = try await connect(server), driver = SQLServerDriver()
        for (type, value) in [("hierarchyid", "'/1/2/'"), ("geometry", "geometry::Point(1, 2, 0)"), ("geography", "geography::Point(1, 2, 4326)")] {
            let result = try #require(try await connection.run("select cast(\(value) as \(type)) v", rowLimit: 1).first)
            let bytes = try #require(result.rows[0][0])
            let literal = driver.literal(bytes, type: result.columns[0].typeName)
            let back = try await connection.run("declare @t table (v \(type)); insert @t values (\(literal)), (NULL); select v from @t where v is not null", rowLimit: 1)
            #expect(back.last?.rows == [[bytes]], "\(type)")
        }
    }

    @Test(arguments: Servers.all) func fetchHandsRowsOverInBatches(_ server: String) async throws {
        let connection = try await connect(server)
        let sizes = Mutex<[Int]>([])
        try await connection.fetch("select top 25 name from sys.all_columns", batchSize: 10, limit: nil) { _, rows in
            sizes.withLock { $0.append(rows.count) }
            return true
        }
        #expect(sizes.withLock { $0 } == [10, 10, 5])
        try await connection.fetch(many, batchSize: 10, limit: 15) { _, rows in
            sizes.withLock { $0.append(rows.count) }
            return true
        }
        #expect(sizes.withLock { $0 } == [10, 10, 5, 10, 5])
        #expect(try await connection.run("select @@trancount", rowLimit: 1).first?.rows == [["0"]])
        await #expect(throws: DatabaseError.self) { try await connection.fetch("select 1/0", batchSize: 1, limit: nil) { _, _ in true } }
        let task = Task { try await connection.fetch(many, batchSize: 1000, limit: nil) { _, _ in true } }
        try await Task.sleep(for: .milliseconds(200))
        task.cancel()
        await #expect(throws: (any Error).self) { try await task.value }
        #expect(try await connection.run("select @@trancount", rowLimit: 1).first?.rows == [["0"]])
        // In the user's own transaction the rollback would take that back too.
        _ = try await connection.run("begin tran", rowLimit: 1)
        await #expect(throws: DatabaseError.self) { try await connection.fetch("select 1", batchSize: 1, limit: nil) { _, _ in true } }
        #expect(await connection.isInTransaction())
    }

    /// At random moments: before the batch is sent, while it runs, while rows come and just as it ends.
    @Test(arguments: Servers.all) func aStopNeverReachesTheNextQuery(_ server: String) async throws {
        let times = Int(ProcessInfo.processInfo.environment["TTYRANT_TEST_SQLSERVER_CANCELS"] ?? "") ?? 80
        let connection = try await connect(server)
        let queries = ["select 1", "select top 200 name from sys.all_columns", "waitfor delay '00:00:30'", many, "select 1\nGO 20", "select 1; select 1/0; select top 50 name from sys.all_columns",
            // Ends just when a stop that waited is made.
            "waitfor delay '00:00:00.250'", "waitfor delay '00:00:00.252' select 1"]
        var stopped = 0
        var slowest = Duration.zero
        for turn in 0..<times {
            let sql = queries[turn % queries.count]
            let start = ContinuousClock.now
            let running = Task { await failure(connection, sql, rowLimit: .max) }
            let isShort = turn % queries.count != 2 && turn % queries.count != 3
            try await Task.sleep(for: .microseconds(Int.random(in: 0...(isShort ? 2500 : 20_000))))
            // An endless one is asked again: the first may have come before it ran, when there is nothing to stop.
            let asking = Task {
                repeat {
                    connection.cancel()
                    try? await Task.sleep(for: .milliseconds(20))
                } while !isShort && !Task.isCancelled
            }
            let ended = await running.value
            if ended?.kind == .canceled { stopped += 1 }
            asking.cancel()
            await asking.value
            try #require(ended?.kind != .connection, "stop \(turn) of \(sql) lost the connection after \(ContinuousClock.now - start): \(ended?.message ?? "")")
            slowest = max(slowest, ContinuousClock.now - start)
            let answer = try await connection.run("select \(turn)", rowLimit: 1)
            try #require(answer.first?.rows == [["\(turn)"]], "after \(sql)")
        }
        #expect(stopped > times / 4)
        // The waits are of 30 seconds: none was left to run to its end.
        #expect(slowest < .seconds(20))
        print("The slowest of \(times) stops on \(server) took \(slowest)")
    }

    /// A trigger's rows come from inside the statement, and stopping there would undo it.
    @Test(arguments: Servers.all) func aChangeWhoseTriggerGivesRowsIsKept(_ server: String) async throws {
        let connection = try await connect(server)
        let table = "ttyrant_tr_\(UUID().uuidString.prefix(8))"
        _ = try await connection.run("use tempdb\nGO\ncreate table \(table) (i int)\nGO\ncreate trigger \(table)_t on \(table) after insert as select object_id, name from sys.all_columns", rowLimit: 1)
        let result = try await connection.run("insert \(table) values (1)", rowLimit: 5)
        #expect(result.first?.rows.count == 5 && result.first?.isCutShort == true && result.first?.mayHaveSkippedRest == false)
        // After a query that is stopped nothing has begun.
        let after = try await connection.run("\(many) insert \(table) values (2)", rowLimit: 5)
        #expect(after.count == 1 && after[0].mayHaveSkippedRest)
        #expect(try await connection.run("select i from \(table)", rowLimit: 5).first?.rows == [["1"]])
        _ = try await connection.run("drop table \(table)", rowLimit: 1)
    }

    /// RECEIVE takes what it gives, so a part of it cannot be shown as the whole.
    @Test(arguments: Servers.all) func receivedMessagesAreGone(_ server: String) async throws {
        let connection = try await connect(server)
        let name = "ttyrant_q_\(UUID().uuidString.prefix(8))"
        _ = try await connection.run("create database \(name)\nGO\nalter database \(name) set enable_broker\nGO\nuse \(name)\nGO\ncreate queue q; create service s on queue q ([DEFAULT])", rowLimit: 1)
        _ = try await connection.run("""
            declare @h uniqueidentifier, @i int = 0
            begin dialog @h from service s to service 's' on contract [DEFAULT] with encryption = off
            while @i < 3000 begin send on conversation @h message type [DEFAULT] (replicate(cast('x' as varchar(max)), 200)); set @i += 1 end
            """, rowLimit: 1)
        #expect(try await connection.run("select count(*) from q", rowLimit: 1).first?.rows == [["3000"]])
        let result = try await connection.run("receive * from q", rowLimit: 5)
        #expect(result.first?.rows.count == 5 && result.first?.isCutShort == true)
        #expect(try await connection.run("select count(*) from q", rowLimit: 1).first?.rows == [["0"]])
        _ = try await connection.run("use master\nGO\nalter database \(name) set single_user with rollback immediate; drop database \(name)", rowLimit: 1)
    }

    @Test(arguments: Servers.all) func anExportRunsNoProcedure(_ server: String) async throws {
        let connection = try await connect(server)
        _ = try await connection.run("create table #gone (i int); insert #gone values (1)\nGO\ncreate procedure [#purge] as begin delete #gone; commit; begin tran; select 1 a end", rowLimit: 1)
        for sql in ["[#purge] with recompile", "..[#purge] with recompile"] {
            await #expect(throws: DatabaseError.self) { try await connection.fetch(sql, batchSize: 5, limit: nil) { _, _ in true } }
        }
        #expect(try await connection.run("select i from #gone", rowLimit: 5).first?.rows == [["1"]])
    }

    @Test(arguments: Servers.all) func aVariableGivesNoCount(_ server: String) async throws {
        let connection = try await connect(server)
        let results = try await connection.run("create table #t (i int); delete #t where i = 7\ndeclare @done int = 1; set @done += 1; select @done = 5", rowLimit: 5)
        #expect(results.map(\.status) == ["0 rows affected"])
        let loop = try await connection.run("declare @i int = 0; while @i < 1000 begin insert #t values (@i); set @i += 1 end; select count(*) from #t", rowLimit: 5)
        #expect(loop.count == 101 && loop[99].status == "901 rows affected in 901 statements" && loop[100].rows == [["1000"]])
        #expect(try await connection.run("select * into #copy from #t", rowLimit: 5).map(\.status) == ["1000 rows affected"])
        // Over batches too.
        #expect(try await connection.run("insert #t values (1)\nGO 150", rowLimit: 5).last?.status == "51 rows affected in 51 statements")
    }

    @Test(arguments: Servers.all) func anEmptyResultAfterAFailureIsThere(_ server: String) async throws {
        let connection = try await connect(server)
        _ = try await connection.run("create table #u (i int unique); insert #u values (1)", rowLimit: 1)
        for first in ["insert #u values (1)", "select 1/0", "raiserror('no', 16, 1)"] {
            let error = try #require(await failure(connection, "\(first)\nselect * from #u where i = 99"))
            #expect(error.resultsBefore.map(\.columns.first?.name) == ["i"] && error.resultsBefore.first?.rows.isEmpty == true, "\(first)")
        }
        // The one that failed still gives none.
        #expect(await failure(connection, "select * from #u where 1 / 0 = 1")?.resultsBefore.isEmpty == true)
    }

    @Test(arguments: Servers.all) func aDocumentIsOneValue(_ server: String) async throws {
        let connection = try await connect(server)
        for mode in ["json auto", "xml auto"] {
            let sql = "select name, object_id, column_id from sys.all_columns for \(mode)"
            let result = try #require(try await connection.run(sql, rowLimit: 5).first)
            #expect(result.rows.count == 1 && !result.isCutShort)
            let text = try #require(result.rows[0][0])
            #expect(text.count > 100_000)
            if mode.hasPrefix("json") { #expect((try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [Any])?.count ?? 0 > 1000) }
            for size in [1, 100] {
                let rows = Mutex<[[String?]]>([])
                try await connection.fetch(sql, batchSize: size, limit: nil) { _, some in rows.withLock { $0 += some }; return true }
                #expect(rows.withLock { $0 } == [[text]])
            }
        }
        // 20 MB. When each piece was put after a copy of the rest, this took minutes in a debug build.
        let start = ContinuousClock.now
        let large = try await connection.run("select top 200000 replicate('x', 90) as a from sys.all_columns a cross join sys.all_columns b for json path", rowLimit: 5)
        #expect(large.first?.rows.first?.first??.utf8.count == 200_000 * 99 + 1)
        #expect(ContinuousClock.now - start < .seconds(20))
        #expect(try await connection.run("select 1 a where 1 = 0 for json path", rowLimit: 5).first?.rows.isEmpty == true)
    }

    @Test(arguments: Servers.all) func aCursorGivesOnlyItsColumns(_ server: String) async throws {
        let connection = try await connect(server)
        let result = try await connection.run("declare c cursor for select 7 id, 'x' Note; open c; fetch next from c; deallocate c", rowLimit: 5)
        #expect(result.map { $0.columns.map(\.name) } == [["id", "Note"]] && result[0].rows == [["7", "x"]])
        #expect(try await connection.run("select 1 a, 2 ROWSTAT", rowLimit: 5).first?.columns.map(\.name) == ["a", "ROWSTAT"])
    }

    @Test(arguments: Servers.all) func anIdentityIsLoadedBack(_ server: String) async throws {
        let connection = try await connect(server), driver = SQLServerDriver()
        let name = "ttyrant_id_\(UUID().uuidString.prefix(8))"
        _ = try await connection.run("use tempdb\nGO\ncreate table \(name) (Id int identity, v int); insert \(name) values (5), (6)\nGO\ncreate table \(name)_plain (Id int, v int)", rowLimit: 1)
        let result = try #require(try await connection.run("select Id, v from \(name)", rowLimit: 5).first)
        #expect(result.columns.map(\.isIdentity) == [true, false])
        #expect(try await connection.run("select Id + 0 as Id from \(name)", rowLimit: 5).first?.columns.first?.isIdentity == false)
        for (table, rows) in [("dbo.[\(name)]", 3), ("\(name)_plain", 1)] {
            let around = try #require(driver.givingIdentities(to: table, columns: ["Id"]))
            // The session that goes on afterward numbers its rows again.
            _ = try await connection.run("\(around.before)\nGO\ninsert into \(table) (Id, v) values (40, 7);\nGO\n\(around.after)", rowLimit: 5)
            #expect(try await connection.run("select count(*) from \(table)", rowLimit: 1).first?.rows == [["\(rows)"]])
        }
        _ = try await connection.run("insert \(name) values (8)", rowLimit: 1)
        _ = try await connection.run("drop table \(name), \(name)_plain", rowLimit: 1)
    }

    @Test(arguments: Servers.all) func aMemoryOptimizedTableSaysWhatItNeeds(_ server: String) async throws {
        let connection = try await connect(server)
        let name = "ttyrant_mo_\(UUID().uuidString.prefix(8))"
        _ = try await connection.run("""
            create database \(name)
            GO
            alter database \(name) add filegroup mo contains memory_optimized_data
            alter database \(name) add file (name = 'mo', filename = '/var/opt/mssql/data/\(name)_mo') to filegroup mo
            GO
            use \(name)
            GO
            create table mo (i int not null primary key nonclustered) with (memory_optimized = on, durability = schema_only)
            GO
            insert mo values (1)
            """, rowLimit: 1)
        #expect(try await connection.run("select i from mo", rowLimit: 5).first?.rows == [["1"]])
        await #expect { try await connection.fetch("select i from mo", batchSize: 5, limit: nil) { _, _ in true } } throws: {
            ($0 as? DatabaseError)?.message.contains("WITH (SNAPSHOT)") == true
        }
        let rows = Mutex<[[String?]]>([])
        try await connection.fetch("select i from mo with (snapshot)", batchSize: 5, limit: nil) { _, some in rows.withLock { $0 += some }; return true }
        #expect(rows.withLock { $0 } == [["1"]])
        _ = try await connection.run("use master\nGO\nalter database \(name) set single_user with rollback immediate; drop database \(name)", rowLimit: 1)
    }

    @Test(arguments: Servers.all) func aRoleAndAKeyKeepTheSessionOpen(_ server: String) async throws {
        let connection = try await connect(server)
        #expect(await connection.reasonToStayOpen() == nil)
        // It fails, as there is no such role, and may as well not have.
        _ = await failure(connection, "exec sp_setapprole 'nosuch', 'x'")
        #expect(await connection.reasonToStayOpen()?.contains("application role") == true)
    }

    /// SQL Server 2025 puts off a stop that comes right after its batch.
    @Test(arguments: Servers.all) func aStopRightAwayIsNotLost(_ server: String) async throws {
        let connection = try await connect(server)
        for turn in 0..<16 {
            let running = Task { await failure(connection, "waitfor delay '00:00:30'") }
            let start = ContinuousClock.now
            let asking = Task {
                while !Task.isCancelled {
                    connection.cancel()
                    try? await Task.sleep(for: .microseconds(turn * 125))
                }
            }
            #expect(await running.value?.kind == .canceled)
            asking.cancel()
            await asking.value
            #expect(ContinuousClock.now - start < .seconds(20))
        }
    }

    /// Where the driver cannot have the server say that the batch has begun, it waits a while.
    @Test(arguments: Servers.all) func aStopWithoutASignalIsNotLost(_ server: String) async throws {
        let connection = try await connect(server)
        let running = Task { await failure(connection, "if @@rowcount = -1 print 'no'; waitfor delay '00:00:30'") }
        let start = ContinuousClock.now
        // Sent by then, and sooner than the driver takes it to have begun.
        try await Task.sleep(for: .milliseconds(100))
        connection.cancel()
        #expect(await running.value?.kind == .canceled)
        // Long, for a machine that is busy. A stop that is lost ends the connection or the 30 seconds.
        #expect(ContinuousClock.now - start < .seconds(20))
    }

    /// The proxy holds back both the answer and the stop, until the server is done.
    @Test(arguments: Servers.all) func aStopThatCameTooLateSaysSo(_ server: String) async throws {
        let proxy = try SilencingProxy(to: Servers.settings(server))
        defer { proxy.close() }
        let connection = try await connect(server) { $0["host"] = "127.0.0.1"; $0["port"] = String(proxy.port) }
        _ = try await connection.run("create table #kept (i int)\nGO\nbegin tran", rowLimit: 1)

        let id = try #require(try await connection.run("select @@spid", rowLimit: 1).first?.rows.first?.first ?? nil)
        let looker = try await connect(server)
        func late(_ script: String) async throws -> Result<[QueryResult], any Error> {
            let running = Task { () -> Result<[QueryResult], any Error> in
                do { return .success(try await connection.run(script, rowLimit: 10)) } catch { return .failure(error) }
            }
            func isWaiting() async throws -> Bool {
                try await looker.run("select count(*) from sys.dm_exec_requests where session_id = \(id) and wait_type = 'WAITFOR'", rowLimit: 1).first?.rows == [["1"]]
            }
            while try await !isWaiting() { try await Task.sleep(for: .milliseconds(10)) }
            proxy.block()
            while try await isWaiting() { try await Task.sleep(for: .milliseconds(50)) }
            // For what comes after the wait.
            try await Task.sleep(for: .seconds(1))
            connection.cancel()
            proxy.unblock()
            return await running.value
        }
        let batch = "insert #kept values (1), (2)\nwaitfor delay '00:00:02'\nselect i from #kept order by i"
        let results = try await late(batch).get()
        #expect(results.map(\.rowsAffected).first == 2)
        #expect(results.last?.rows == [["1"], ["2"]])
        #expect(results.flatMap(\.messages).map(\.notice) == ["Stop came too late"])
        #expect(try await connection.run("select count(*) from #kept", rowLimit: 1).first?.rows == [["2"]])

        // The batches after it do not run.
        let script = await #expect(throws: DatabaseError.self) { _ = try await late(batch + "\nGO\ninsert #kept values (9)").get() }
        #expect(script?.kind == .canceled && script?.rolledBackBefore == false)
        #expect(script?.resultsBefore.flatMap(\.messages).map(\.notice) == ["Stop came too late"])
        #expect(try await connection.run("select count(*) from #kept where i = 9", rowLimit: 1).first?.rows == [["0"]])

        // One that ends with an error looks the same as one that was stopped after it. The error is there.
        let failed = await #expect(throws: DatabaseError.self) { _ = try await late("waitfor delay '00:00:02'\nselect 1/0").get() }
        #expect(failed?.kind == .canceled && failed?.resultsBefore.flatMap(\.messages).map(\.level) == [.error])
        #expect(await connection.isInTransaction())
    }

    /// An error before the stop does not make it one that came too late.
    @Test(arguments: Servers.all) func aStopAfterAnErrorIsAStop(_ server: String) async throws {
        let connection = try await connect(server)
        _ = try await connection.run("create procedure #fails as set nocount on; raiserror('x', 16, 1); waitfor delay '00:00:30'", rowLimit: 1)
        for sql in ["exec #fails", "raiserror('x', 16, 1); waitfor delay '00:00:30'"] {
            let running = try await waiting(server, connection, sql)
            connection.cancel()
            let error = try #require(await running.value)
            #expect(error.kind == .canceled)
            let messages = error.resultsBefore.flatMap(\.messages)
            #expect(messages.map(\.text) == ["x"] && messages.allSatisfy { $0.notice == nil }, "\(messages)")
        }
    }

    /// Also when it is asked for in a text that the batch runs.
    @Test(arguments: Servers.all) func theRowCountIsLeftForATextThatIsRun(_ server: String) async throws {
        let connection = try await connect(server)
        for sql in ["exec('select @@rowcount')", "exec sp_executesql N'select @@rowcount'"] {
            _ = try await connection.run("select top 3 name from sys.all_columns", rowLimit: 10)
            #expect(try await connection.run(sql, rowLimit: 1).first?.rows == [["3"]])
        }
    }

    /// What the driver puts before a batch on SQL Server 2025 is not seen.
    @Test(arguments: Servers.all) func theSignalIsNotSeen(_ server: String) async throws {
        let connection = try await connect(server)
        func messages(_ sql: String) async throws -> [String] { try await connection.run(sql, rowLimit: 10).flatMap(\.messages).map(\.text) }
        #expect(try await messages("with c as (select 1 a) select a from c").isEmpty)
        #expect(try await messages("declare @i int").isEmpty)
        #expect(try await messages("print ''") == [" "])
        #expect(try await messages("raiserror('', 0, 1)") == [" "])
        #expect(try await connection.run("declare @i int = 3", rowLimit: 1).map(\.status) == ["Done"])
        #expect(await failure(connection, "select nothing")?.position == 8)
        #expect(await failure(connection, "select 1\nselect 1/0")?.position == 10)
        #expect(try await connection.run("sp_executesql N'select 5'", rowLimit: 1).first?.rows == [["5"]])
        _ = try await connection.run("set showplan_text on", rowLimit: 1)
        let plan = try await connection.run("select 1 a", rowLimit: 100)
        #expect(!plan.flatMap(\.rows).joined().contains { $0?.lowercased().contains("raiserror") == true }, "\(plan)")
        _ = try await connection.run("set showplan_text off", rowLimit: 1)
        _ = try await connection.run("set statistics time on", rowLimit: 1)
        let timed = try await messages("select 1 a")
        _ = try await connection.run("set statistics time off", rowLimit: 1)
        #expect(timed.count { $0.contains("Execution Times") } == 1, "\(timed)")
    }

    @Test(arguments: Servers.all) func manyConnectAtOnce(_ server: String) async throws {
        try await withThrowingTaskGroup(of: Bool.self) { group in
            for number in 0..<24 {
                group.addTask {
                    let connection = try await connect(server)
                    let rows = try await connection.run("select \(number)", rowLimit: 1).first?.rows
                    await connection.close()
                    return rows == [["\(number)"]]
                }
            }
            for try await isRight in group { #expect(isRight) }
        }
    }

    @Test(arguments: Servers.all) func aLostConnectionIsSaid(_ server: String) async throws {
        let connection = try await connect(server), other = try await connect(server)
        let id = try #require(try await connection.run("select @@spid", rowLimit: 1).first?.rows[0][0])
        _ = try await other.run("kill \(id)", rowLimit: 1)
        #expect(await failure(connection, "select 1")?.kind == .connection)
        #expect(await failure(connection, "select 1")?.kind == .connection)
    }
}

/// Needs a server of 2025, for strict encryption, with a certificate of our own.
@Suite(.enabled(if: Servers.certified != nil && Servers.authority != nil, "certificates were not tested: TTYRANT_TEST_SQLSERVER_TLS names no server"))
struct SQLServerCertificateTests {
    private func settings(_ host: String, mode: String?, authority: String?) throws -> ConnectionSettings {
        var settings = Servers.settings(try #require(Servers.certified))
        settings["host"] = host
        settings["encrypt"] = mode
        settings["ca-file"] = authority
        return settings
    }

    /// Nil when it connects.
    private func problem(_ settings: ConnectionSettings) async -> String? {
        do {
            await (try SQLServerDriver().connect(settings)).close()
            return nil
        } catch { return (error as? DatabaseError)?.message ?? "\(error)" }
    }

    @Test(arguments: [nil, "strict"]) func theCertificateIsChecked(_ mode: String?) async throws {
        #expect(await problem(try settings("localhost", mode: mode, authority: Servers.authority)) == nil)
        #expect(await problem(try settings("127.0.0.1", mode: mode, authority: Servers.authority))?.contains("another host than 127.0.0.1") == true)
        #expect(await problem(try settings("localhost", mode: mode, authority: nil))?.contains("not trusted") == true)
    }

    /// With Entra ID, not verifying is no way out.
    @Test func aRefusedCertificateHasAHintThatHelps() throws {
        for auth in ["login", "entra"] {
            var settings = try settings("localhost", mode: nil, authority: nil)
            settings["auth"] = auth
            let endpoint = try SQLServerEndpoint(settings)
            let error = #expect(throws: DatabaseError.self) { dbclose(try endpoint.open(token: auth == "entra" ? "junk" : nil)) }
            #expect(error?.hint?.contains("Give the certificate") == true && error?.hint?.contains("not to verify") == (auth == "login"), "\(String(describing: error))")
        }
    }

    /// It has no Entra ID set up, so it reads the token, whichever way it is encrypted, and says no.
    @Test(arguments: [nil, "strict"]) func aTokenIsRefusedByTheServerItself(_ mode: String?) async throws {
        let endpoint = try SQLServerEndpoint(try settings("localhost", mode: mode, authority: Servers.authority))
        do {
            dbclose(try endpoint.open(token: String(repeating: "junk.", count: 500)))
            Issue.record("it was let in")
        } catch let error as DatabaseError {
            #expect(error.code != nil, "\(error.message)")
        }
    }

    @Test func anUncheckedCertificateIsTaken() async throws {
        #expect(await problem(try settings("127.0.0.1", mode: "trust", authority: nil)) == nil)
    }

    /// Through a tunnel the address is 127.0.0.1, and the certificate has to be for the server's own name.
    @Test(arguments: [nil, "strict"]) func aTunnelIsCheckedAgainstTheRealHost(_ mode: String?) async throws {
        func tunneled(_ host: String) throws -> ConnectionSettings {
            var settings = try settings(host, mode: mode, authority: Servers.authority)
            let port = try #require(settings["port"].flatMap(UInt16.init))
            settings["port"] = nil
            settings["ssh-host"] = "gate.example.test"
            let plan = try SSHTunnelPlan(settings, defaultPort: 1433)
            settings.tunnel = SSHTunnelLease(port: port, output: SSHOutput(), plan: plan) {}
            return settings
        }
        #expect(await problem(try tunneled("sql.example.test")) == nil)
        #expect(await problem(try tunneled("other.example.test"))?.contains("another host than other.example.test") == true)
    }
}

/// Signs in with the token of the real `az`.
@Suite(.enabled(if: Servers.azure != nil, "Azure SQL was not tested: TTYRANT_TEST_AZURE_SQL names no database"))
struct AzureSQLTests {
    @Test(arguments: [nil, "strict"]) func entraSignsIn(_ mode: String?) async throws {
        let parts = try #require(Servers.azure).split(separator: "/").map(String.init)
        var settings = ConnectionSettings(["host": parts[0], "database": parts.count > 1 ? parts[1] : "master", "auth": "entra"])
        settings["encrypt"] = mode
        let connection = try await SQLServerDriver().connect(settings)
        #expect(connection.summary.contains("@\(parts[0])") && connection.summary.hasSuffix("Azure SQL"), "\(connection.summary)")
        #expect(try await connection.run("select 1 + 1", rowLimit: 10).first?.rows == [["2"]])
        // All of them, from `master`, which takes a token of its own.
        #expect(Set(try await connection.databases()).isSuperset(of: ["master", parts.count > 1 ? parts[1] : "master"]))
        await connection.close()
    }
}
