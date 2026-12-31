import CFreeTDS
import DatabaseDriver
import Foundation
import Testing

@testable import SQLServerDriver

/// What needs no server, so that CI runs it too.
@Suite struct SQLServerBatchTests {
    private func texts(_ sql: String) -> [String] {
        SQLServerBatch.batches(in: sql).map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    @Test func aScriptIsSplitAtGo() {
        #expect(texts("select 1\nGO\nselect 2\n  go -- done\nselect 3\r\nGo\r\n") == ["select 1", "select 2", "select 3"])
        #expect(texts("GO\nGO\n-- nothing\nGO") == [])
        #expect(texts("") == [])
        #expect(texts("select 1 go\ngoto x\ngo;\ngone") == ["select 1 go\ngoto x\ngo;\ngone"])
    }

    @Test func goHasACount() {
        #expect(SQLServerBatch.batches(in: "insert t default values\nGO 5\nselect 1\nGO 0").map(\.count) == [5, 0])
        #expect(texts("select 1\nGO x\nGO 99999999999999999999") == ["select 1\nGO x\nGO 99999999999999999999"])
    }

    @Test(arguments: [
        "select 'a\nGO\nb'", "select 1 /* a\nGO\n/* b */\nGO\n*/", "select 1 as [a\nGO\nb]", "select 1 as \"a\nGO\nb\"",
        "select 'it''s\nGO\n'", "select 1 as [a]]\nGO\n]",
    ])
    func goInAStringOrACommentIsText(_ sql: String) {
        #expect(texts(sql) == [sql])
    }

    @Test func aBatchKnowsWhereItStarts() {
        // Code points: the elephant is one.
        let batches = SQLServerBatch.batches(in: "select '🐘'\nGO\nselect 2")
        #expect(batches.map(\.offset) == [0, 13])
    }

    @Test func aLineBecomesAPosition() throws {
        let batch = try #require(SQLServerBatch.batches(in: "select 1\r\n  select * from [Nope] where x = x\nselect 3").first)
        func at(_ line: Int, _ message: String) -> String? {
            batch.position(line: line, message: message).map { String(String.UnicodeScalarView(batch.text.unicodeScalars.dropFirst($0 - 1).prefix(6))) }
        }
        #expect(at(2, "Invalid object name 'dbo.nope'.") == "Nope] ")
        // There twice, and not at all: the start of the line.
        #expect(at(2, "Invalid column name 'x'.") == "select")
        #expect(at(3, "Something else.") == "select")
        // A statement of several lines is said to be on its first.
        #expect(at(1, "Invalid object name 'nope'.") == "Nope] ")
        #expect(at(9, "Something else.") == nil)
        #expect(at(0, "Something else.") == nil)
    }

    @Test func whatABatchDoesIsReadFromItsWords() throws {
        func batch(_ sql: String) throws -> SQLServerBatch { try #require(SQLServerBatch.batches(in: sql).first) }
        for sql in ["select 1", "with a as (select 1 x) select * from a", "select 1 union all select 2", "select (select 1), 'delete'",
            "select case when x = 1 then 2 end from t inner merge join u on 1 = 1 option (merge join, use hint('x'))"] {
            #expect(try batch(sql).isOneQuery, "\(sql)")
        }
        #expect(try !batch("select 1 select 2").isOneQuery && batch("select 1 select 2").onlyReads)
        for sql in ["select 1 delete t", "select * into #t from u", "declare @x int select @x", "with a as (select 1 x) delete a",
            "select 1; disable trigger r on t", "select 1 close c", "select 1 deallocate c", "select 1; merge t using u on 1 = 1 when matched then delete",
            "select 1 add signature to p by certificate c", "select 1 end conversation @h", "select 1delete t", "select €1exec p", "select 1 a\u{A0}delete t"] {
            #expect(try !batch(sql).onlyReads, "\(sql)")
        }
        #expect(try !batch("update t set x = 1 where y = 'tran'").mayLeaveSomething)
        #expect(try batch("sp_who").mayChangeSession && batch("select 1 commit").mayChangeSession && !batch("select 1").mayChangeSession)
        #expect(try batch("create or alter proc p as select 1").makesModule && batch("alter view v as select 1").makesModule)
        #expect(try !batch("create table #t (i int) exec procedure_x").makesModule)
        #expect(try batch("create table #t (i int)").mayLeaveSomething && batch("set xact_abort on").mayLeaveSomething)
        #expect(try !batch("declare @x int set @x = 1").mayLeaveSomething)
        for sql in ["create table [#t] (i int)", "select 1 a into \"#t\"", "open symmetric key k decryption by password = 'x'", "declare c cursor for select 1"] {
            #expect(try batch(sql).mayLeaveSomething, "\(sql)")
        }
        #expect(try !batch("select [a#], '#t' from [t]").mayLeaveSomething)
        for sql in ["exec sp_setapprole 'r', 'x'", "open master key decryption by password = 'x'"] { #expect(try batch(sql).mayLeaveSomething, "\(sql)") }
        for sql in ["insert t values (1)", "with a as (select 1 x) update a set x = 2", "receive top (5) * from q", "merge t using u on 1 = 1 when matched then delete"] {
            #expect(try batch(sql).mayReturnWhatItChanges, "\(sql)")
        }
        #expect(try !batch("select * from a inner merge join b on 1 = 1").mayReturnWhatItChanges)
        #expect(try batch("-- a\nselect 1 delete t").startsWithQuery && !batch("with a as (select 1 x) delete a").startsWithQuery)
        for sql in ["exec p", "p", "dbo.p 1", "[dbo].[p]", "-- x\n[p] 1", "insert #t exec p", "declare @x int execute p @x"] {
            #expect(try batch(sql).runsProcedure && batch(sql).mayChangeSession, "\(sql)")
        }
        for sql in ["select [p]", "with a as (select 1 x) select * from a", "delete t", "disable trigger r on t", "create proc p as exec q"] {
            #expect(try !batch(sql).runsProcedure, "\(sql)")
        }
    }

    /// As the server itself was seen to read them.
    @Test func aNumberEndsWhereTheServerSaysSo() throws {
        func words(_ sql: String) throws -> [String] { try #require(SQLServerBatch.batches(in: sql).first).words.map(\.text) }
        #expect(try words("1delete 1.5delete .5delete 1edelete 1e-5delete") == ["1", "delete", "1.5", "delete", ".5", "delete", "1e", "delete", "1e-5", "delete"])
        #expect(try words("0xdelete 1execute $1execute €1execute $delete a1delete #1") == ["0xde", "lete", "1e", "xecute", "$1", "execute", "€1", "execute", "$delete", "a1delete", "#1"])
        #expect(try words("a\u{A0}b\u{3000}c€d é") == ["a", "b", "c", "d", "é"])
    }

    @Test(arguments: [
        "select 1commit", "select $1commit", "select 1 a\u{A0}commit", "select 1 add signature to p by certificate c", "select 1 commit", "select 1; exec p", "select * into t from u", "delete t", "select 1\nGO\nselect 2", "p", "",
        "select next value for s", "select * from openrowset('x', 'y', 'z')", "with a as (select 1 x) update a set x = 2",
        "select 1 rollback begin tran", "select 1\nGO 2", "/* select */ drop table t", "select 1 set implicit_transactions off",
        "[dbo].[purge] with recompile", "\"purge\" with recompile", "-- a\n..[purge] with recompile", ". .[purge] select",
        "select * from a\nselect * from b", "with a as (select 1 x) select * from a select 2", "select 1; merge t using u on 1 = 1 when matched then delete",
    ])
    func whatCouldChangeSomethingIsNotExported(_ sql: String) {
        #expect(SQLServerBatch.refusal(toRead: sql) != nil)
    }

    @Test(arguments: [
        "select 'commit', [exec], \"delete\" from t -- drop", "with a as (select 1 x) select * from a;",
        "select commit_date, next from t with (nolock) option (recompile)",
        "select enable, disable from a inner merge join b on 1 = 1", "select 1 option (merge join, use hint('x'))", "select 1 option (use plan N'x', merge union)",
        "(select 1) union all (select 2)", "select 1 union (select 2) except select 3",
    ])
    func aQueryIsExported(_ sql: String) {
        #expect(SQLServerBatch.refusal(toRead: sql) == nil)
    }
}

@Suite struct SQLServerResultsTests {
    /// A loop's counts are put together past the first hundred, but nothing with rows or a message is.
    @Test func manyCountsBecomeOne() {
        func count(_ rows: Int) -> QueryResult { QueryResult(status: "\(rows)", rowsAffected: rows) }
        var gathered = SQLServerConnection.Gathered()
        for _ in 0..<100_000 { gathered.add(count(2)) }
        #expect(gathered.results.count == 100)
        #expect(gathered.results[98] == count(2))
        #expect(gathered.results[99].status == "199802 rows affected in 99901 statements" && gathered.results[99].rowsAffected == 199_802)
        gathered.add(QueryResult(columns: [.init(name: "a", typeName: "int")], rows: [["1"]]))
        gathered.add(count(1))
        #expect(gathered.results.count == 102 && gathered.results[101] == count(1))
        gathered.add(count(4))
        #expect(gathered.results.count == 102 && gathered.results[101].status == "5 rows affected in 2 statements")
        var told = count(3)
        told.messages = [ServerMessage(text: "a")]
        gathered.add(told)
        #expect(gathered.results.count == 103 && gathered.results[102] == told)
    }

    /// What is left out takes no memory, and the last error is known, as it can be why the session ended.
    @Test func onlySoManyMessagesAreHeard() {
        func message(_ severity: Int32, _ number: Int32) -> Said.Message { .init(number: number, severity: severity, text: "", procedure: "", line: 1) }
        let said = Said()
        for number in 1...1500 { said.hear(severity: 0) { message(0, Int32(number)) } }
        #expect(said.takeMessages().count == 1000 && said.messagesLeftOut == 500 && !said.takeFailure())
        for number in 1...1001 { said.hear(severity: 16) { message(16, Int32(number)) } }
        #expect(said.takeMessages().map(\.number) == Array(1...1000) && said.errorsLeftOut == 1 && said.lastError?.number == 1001)
        #expect(said.takeFailure() && !said.takeFailure())
        said.startBatch()
        said.hear(severity: 0) { message(0, 1) }
        #expect(said.takeMessages().isEmpty && said.messagesLeftOut == 501 && said.lastError == nil)
        said.forget()
        said.hear(severity: 0) { message(0, 1) }
        #expect(said.takeMessages().count == 1 && said.messagesLeftOut == 0)

        var gathered = SQLServerConnection.Gathered()
        gathered.sayWhatIsLeftOut(messages: 1, errors: 1)
        var told = QueryResult(status: "Done")
        told.messages = [ServerMessage(text: "a")]
        gathered.add(told)
        gathered.sayWhatIsLeftOut(messages: 500, errors: 1)
        #expect(gathered.results[0].messages.map(\.text) == [
            "a", "Only the first 1,000 messages are kept. 500 more were left out.", "Only the first 1,000 errors are kept. 1 more was left out.",
        ])
    }

    /// At each place there is, in front of what `DatabaseError.place` counts there.
    @Test func aMessageIsPutInItsPlace() {
        var rows = QueryResult(columns: [.init(name: "a", typeName: "int")])
        rows.messages = [ServerMessage(text: "a"), ServerMessage(text: "b")]
        rows.messagesBefore = 1
        func order(_ place: Int) -> [String] {
            var gathered = SQLServerConnection.Gathered()
            gathered.add(QueryResult(status: "one", rowsAffected: 1))
            gathered.add(rows)
            #expect(gathered.size == 4)
            gathered.insert(ServerMessage(text: "new"), at: place)
            return gathered.results.flatMap { result in
                let said = result.messages.map(\.text)
                return said.prefix(result.messagesBefore) + [result.columns.isEmpty ? "one" : "rows"] + said.dropFirst(result.messagesBefore)
            }
        }
        for place in 0...4 {
            var all = ["one", "a", "rows", "b"]
            all.insert("new", at: place)
            #expect(order(place) == all, "\(place)")
        }
        var none = SQLServerConnection.Gathered()
        none.insert(ServerMessage(text: "new"), at: 0)
        #expect(none.results.map { $0.messages.map(\.text) } == [["new"]])
    }
}

@Suite struct SQLServerValueTests {
    @Test func daysAreTheServersOwn() {
        #expect(SQLServerValue.date(0) == "1900-01-01")
        #expect(SQLServerValue.date(-693_595) == "0001-01-01")
        #expect(SQLServerValue.date(2_958_463) == "9999-12-31")
        #expect(SQLServerValue.date(36_582) == "2000-02-28" && SQLServerValue.date(36_583) == "2000-02-29" && SQLServerValue.date(36_584) == "2000-03-01")
        #expect(SQLServerValue.date(58) == "1900-02-28" && SQLServerValue.date(59) == "1900-03-01")
    }

    @Test func aTimeKeepsItsDigits() {
        #expect(SQLServerValue.time(1_234_567, digits: 7) == "00:00:00.1234567")
        #expect(SQLServerValue.time(1_234_567, digits: 2) == "00:00:00.12")
        #expect(SQLServerValue.time(SQLServerValue.ticksInDay - 1, digits: 0) == "23:59:59")
    }

    /// With fewer bytes than the type takes it is shown as bytes. Read as the type, it would end the app.
    @Test func aValueCutOffIsNotReadPastItsEnd() {
        let nobody = OpaquePointer(bitPattern: 8)!
        for type in 0...Int32(255) where ![SYBCHAR, SYBVARCHAR, SYBTEXT, SYBNVARCHAR, SYBNTEXT].map({ Int32($0) }).contains(type) {
            #expect(SQLServerValue.text(type, [], 0, nobody) == "0x", "\(type)")
        }
    }

    @Test func anOffsetCanCrossMidnight() {
        func moment(_ hour: Int, _ offset: Int16) -> String {
            var value = DBDATETIMEALL()
            value.time = DBUBIGINT(hour * 3600 * 10_000_000)
            value.offset = offset
            return SQLServerValue.moment(Int32(SYBMSDATETIMEOFFSET), value)
        }
        #expect(moment(1, 120) == "1900-01-01 03:00:00 +02:00")
        #expect(moment(23, 330) == "1900-01-02 04:30:00 +05:30")
        #expect(moment(1, -90) == "1899-12-31 23:30:00 -01:30")
    }
}

@Suite struct SQLServerSettingsTests {
    private let driver = SQLServerDriver()

    private func problem(_ values: [String: String]) -> String? {
        do {
            _ = try SQLServerEndpoint(ConnectionSettings(values))
            return nil
        } catch { return (error as? DatabaseError)?.message }
    }

    @Test func aURLSaysWhere() throws {
        let endpoint = try SQLServerEndpoint(ConnectionSettings(["url": "sqlserver://me:p%40ss@db.example.test:1444/shop?encrypt=strict"]))
        #expect(endpoint.host == "db.example.test" && endpoint.port == 1444 && endpoint.user == "me" && endpoint.password == "p@ss")
        #expect(endpoint.database == "shop" && endpoint.encryption == .strict)
        #expect(try SQLServerEndpoint(ConnectionSettings(["url": "sqlserver://me@h:1433?database=shop"])).database == "shop")
        let plain = try SQLServerEndpoint(ConnectionSettings(["url": "mssql://me@db", "user": "you"]))
        #expect(plain.port == 1433 && plain.user == "you" && plain.encryption == .verify && plain.database == nil)
    }

    @Test func entraNeedsNoUserAndACheckedServer() throws {
        let form = try SQLServerEndpoint(ConnectionSettings([
            "host": "h", "auth": "entra", "tenant": "example.test", "user": "left", "password": "over",
        ]))
        #expect(form.signIn == .entra && form.tenant == "example.test" && form.user.isEmpty && form.password == nil)
        let url = "sqlserver://h/shop?auth=entra&tenant=example.test"
        #expect(try SQLServerEndpoint(ConnectionSettings(["url": url])).signIn == .entra)
        #expect(driver.savable(ConnectionSettings(["url": url]))["url"] == url)
        #expect(try SQLServerEndpoint(ConnectionSettings(["host": "h", "user": "u", "tenant": "left"])).tenant == nil)
        #expect(problem(["host": "h", "auth": "entra", "encrypt": "trust"])?.contains("verified") == true)
        #expect(problem(["host": "h", "auth": "windows"])?.contains("windows") == true)
    }

    @Test func theFormAsksForWhatTheSignInNeeds() {
        func asked(_ values: [String: String]) -> [String] {
            let settings = ConnectionSettings(values)
            return driver.connectionFields.filter { $0.section == .details && settings.meets($0.condition) }.map(\.id)
        }
        #expect(asked([:]) == ["host", "port", "database", "auth", "user", "password"])
        #expect(asked(["auth": "entra"]) == ["host", "port", "database", "auth", "tenant"])
        #expect(driver.connectionFields.allSatisfy { $0.problem(in: ConnectionSettings(["host": "h", "auth": "entra"])) == nil })
    }

    @Test func aPausedDatabaseIsWaitedFor() async throws {
        /// Without a code, no answer in time.
        func connect(refusals: Int, code: Int32?, host: String = "db.database.windows.net", patience: Duration) async throws -> (tries: Int, error: String?) {
            let said = Said()
            if let code {
                said.hear(severity: 14) { .init(number: code, severity: 14, text: "no", procedure: "", line: 1) }
            } else {
                said.hearLibrary(Int32(SYBETIME), "timed out", reason: 0)
            }
            let failure = try SQLServerEndpoint(ConnectionSettings(["host": host, "user": "me"])).failure(said)
            var tries = 0
            do {
                try await SQLServerDriver.waitingForPaused(patience: patience, pause: .milliseconds(10)) {
                    tries += 1
                    if tries <= refusals { throw failure }
                }
                return (tries, nil)
            } catch { return (tries, (error as? DatabaseError).map { ($0.code ?? "none") + ($0.wasWaitedFor ? " waited" : "") }) }
        }
        #expect(try await connect(refusals: 3, code: 40613, patience: .seconds(30)) == (4, nil))
        #expect(try await connect(refusals: 3, code: nil, patience: .seconds(30)) == (4, nil))
        #expect(try await connect(refusals: 3, code: nil, host: "db.example.test", patience: .seconds(30)) == (1, "none"))
        #expect(try await connect(refusals: 3, code: 18456, patience: .seconds(30)) == (1, "18456"))
        let given = try await connect(refusals: .max, code: 40613, patience: .milliseconds(100))
        #expect(given.tries > 1 && given.error == "40613 waited")
    }

    @Test func whatIsWrongIsSaid() {
        #expect(problem(["host": "h"])?.contains("user") == true)
        #expect(problem(["user": "u"])?.contains("host") == true)
        #expect(problem(["host": "h", "user": "u", "port": "70000"])?.contains("70000") == true)
        #expect(problem(["host": #"h\SQLEXPRESS"#, "user": "u"])?.contains("port") == true)
        #expect(problem(["host": "h", "user": "u", "encrypt": "off"])?.contains("encrypt") == true)
        #expect(problem(["host": "h", "user": "u", "ca-file": "/nonexistent.pem"])?.contains("/nonexistent.pem") == true)
        #expect(problem(["host": "h", "user": "u", "ca-file": "/nonexistent.pem", "encrypt": "trust"]) == nil)
        #expect(problem(["url": "postgres://h", "user": "u"]) != nil)
        // As go-mssqldb writes them: the path is an instance.
        #expect(problem(["url": "sqlserver://u@h/SQLEXPRESS?database=shop"])?.contains("instance") == true)
        #expect(problem(["url": "sqlserver://u@h?TrustServerCertificate=true"])?.contains("TrustServerCertificate") == true)
        #expect(problem(["url": "sqlserver://h:1433;user=sa;password=secret"])?.contains("secret") == false)
    }

    @Test func noPasswordIsSaved() {
        let kept = driver.savable(ConnectionSettings(["password": "a", "url": "sqlserver://me:secret@h/d?password=b&encrypt=trust"]))
        #expect(kept["password"] == nil && kept["url"] == "sqlserver://me@h/d?encrypt=trust")
    }

    /// What is not read as it was meant could hold the password anywhere.
    @Test(arguments: [
        "sqlserver://sa:P#ss@h/d", "sqlserver://sa:1#ss@h/d", "sqlserver://sa:P/ss@h/d", "sqlserver://sa:1/ss@h/d", "sqlserver://sa:1?ss@h/d",
        "sqlserver://h:1433;user=sa;password=ss", "sqlserver://h;user=sa;password=ss", "sqlserver://h/d;password=ss",
        "sqlserver://sa@h?database=shop&pwd=ss", "sqlserver://sa@h?accessToken=ss",
    ])
    func aURLThatIsNotUnderstoodIsNotSaved(_ url: String) {
        #expect(driver.savable(ConnectionSettings(["url": url]))["url"] == nil)
    }

    @Test func valuesAreWrittenAsSQL() {
        #expect(driver.literal("0x58", type: "udt") == "0x58")
        #expect(driver.literal("-0.25", type: "float") == "-0.25e0" && driver.literal("-0", type: "real") == "-0e0")
        #expect(driver.literal("1e-07", type: "float") == "1e-07" && driver.literal("-0.25", type: "decimal(9,2)") == "-0.25")
        #expect(driver.literal("2026-05-06 10:00:00.000", type: "datetime") == "'2026-05-06T10:00:00.000'")
        #expect(driver.literal("2026-05-06 10:00:00", type: "datetime2") == "'2026-05-06 10:00:00'")
        #expect(driver.literal("a\\\nb\\\r\nc\\d", type: "nvarchar(9)") == "N'a\\\\\n\nb\\\\\n\r\nc\\d'")
        #expect(driver.literal("a\\\rb\\", type: "varchar(9)") == "'a\\\\\n\rb\\'")
        #expect(Array(driver.literal("x'\u{301}; drop", type: "nvarchar(9)").utf8) == Array("N'x''\u{301}; drop'".utf8))
        #expect(driver.literal(nil, type: "int") == "NULL" && driver.literal("5", type: "int") == "5")
        #expect(driver.literal("0x0A", type: "varbinary(4)") == "0x0A")
        #expect(driver.literal("it's", type: "varchar(9)") == "'it''s'" && driver.literal("é", type: "nvarchar(9)") == "N'é'")
        #expect(driver.dialect.identifier("a]b") == "[a]]b]")
    }

    @Test func theServerIsNamedByItsYear() {
        #expect(SQLServerConnection.product(version: "16.0.4000.1", edition: "3") == "SQL Server 2022")
        #expect(SQLServerConnection.product(version: "12.0.2000.8", edition: "5") == "Azure SQL")
        #expect(SQLServerConnection.product(version: "99.1", edition: "3") == "SQL Server 99.1")
    }

    @Test func aServerThatIsNotThereIsSaid() async throws {
        await #expect { try await driver.connect(ConnectionSettings(["host": "127.0.0.1", "port": "1", "user": "u"])) } throws: { error in
            let error = error as? DatabaseError
            return error?.kind == .connection && error?.message.contains("127.0.0.1:1 could not be reached") == true
        }
    }

    @Test(arguments: [
        ("select 1", true), ("-- why\nwith c as (select 1 a) select a from c", true), ("(select 1)", true), ("update t set a = 1", true),
        ("exec p", true), ("create index i on t (a)", true), ("alter table t add b int", true),
        ("p 1", false), ("[p] 1", false), ("create view v as select 1 a", false), ("create or alter procedure p as select 1", false),
        ("create schema s", false), ("select @@rowcount", false), ("if @@error <> 0 print 'x'", false), ("again: select 1", false),
        ("exec('select @@RowCount')", false), ("exec sp_executesql N'if @@error = 0 print 1'", false), ("exec('select 1')", true), ("-- nothing", false),
    ])
    func theSignalGoesOnlyWhereItChangesNothing(_ sql: String, _ takesIt: Bool) {
        #expect((SQLServerBatch.batches(in: sql).first?.takesSignal ?? false) == takesIt)
    }

    @Test func aModeThatWouldShowTheSignalIsSeen() {
        func changes(_ sql: String) -> Bool? { SQLServerBatch.batches(in: sql).first?.changesWhatIsRun }
        #expect(changes("set showplan_xml on") == true && changes("set nocount on set statistics time, io on") == true && changes("set noexec on") == true)
        #expect(changes("update statistics t") == false && changes("set nocount on") == false)
    }
}
