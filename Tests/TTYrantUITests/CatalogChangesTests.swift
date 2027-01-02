import AppKit
import DatabaseDriver
import Foundation
import MySQLDriver
import os
import PostgresDriver
import SQLServerDriver
import Testing
import TTYrantKit
@testable import TTYrantUI

@Suite struct CatalogChangesParsingTests {
    private func changes(_ sql: String, on database: String? = "app", _ driver: any DatabaseDriver) -> CatalogChanges {
        CatalogChanges(sql: sql, database: database, driver: driver)
    }

    private func expect(
        _ sql: String, on database: String? = "app", _ driver: any DatabaseDriver, _ databases: Set<String>,
        list: Bool = false, _ location: SourceLocation = #_sourceLocation
    ) {
        let found = changes(sql, on: database, driver)
        #expect(found.databases == databases, sourceLocation: location)
        #expect(found.listOfDatabases == list, sourceLocation: location)
    }

    @Test(arguments: [PostgresDriver() as any DatabaseDriver, MySQLDriver()])
    func onlyStatementsThatChangeTheTreeCount(_ driver: any DatabaseDriver) {
        for sql in ["create table t (id int)", "ALTER TABLE t ADD x int", "drop view v", "-- why\n /* not */ Drop table t;"] {
            expect(sql, driver, ["app"])
        }
        expect("select 1; create table t (id int); select 2", driver, ["app"])
        for sql in [
            "", "select 1", "insert into t values ('; drop table t')", "-- drop table t\nselect 1",
            "/* ; create table t */ select 1", "update t set created = 1", "truncate t",
        ] {
            #expect(changes(sql, driver).isEmpty)
        }
        expect("create database x", driver, [], list: true)
        expect("DROP DATABASE IF EXISTS x; create table t (id int)", driver, ["app"], list: true)
    }

    @Test func aRoutineMadeAfterADelimiterLineCounts() {
        let driver = MySQLDriver()
        expect("delimiter //\ncreate procedure p() begin select 1; end //\ndelimiter ;", driver, ["app"])
        expect("delimiter //\ncreate database shop//", driver, [], list: true)
        expect("delimiter //\nuse shop//\ncreate table t (id int)//", driver, ["shop"])
        #expect(changes("delimiter //\nselect 1//", driver).isEmpty)
    }

    /// T-SQL needs no semicolon, so what changes the list of databases can be anywhere.
    @Test func aDatabaseMadeAnywhereInABatchCounts() {
        let driver = SQLServerDriver()
        for sql in [
            "use master\nGO\ncreate database shop", "set nocount on\ndrop database shop", "if db_id('shop') is null create database shop",
            "use master\nalter database shop modify name = store", "use master\nrestore database shop from disk = 'x'", "create database shop",
        ] { #expect(changes(sql, driver).listOfDatabases, "\(sql)") }
        for sql in ["select 'create database x' -- drop database y", "select [create], database_id from sys.databases", "use shop"] {
            #expect(!changes(sql, driver).listOfDatabases, "\(sql)")
        }
        #expect(!changes("select 1 create database x", PostgresDriver()).listOfDatabases)
    }

    /// Also what changes a database, which `USE` can move away from.
    @Test func aBatchTellsWhichDatabaseItChanged() {
        let driver = SQLServerDriver()
        for sql in [
            "create table t (id int)", "set nocount on\nalter table t add x int", "select 1\nGO\ndrop view v", "exec sp_rename 'dbo.t', 'u'",
            "select id into copy from t", "if 1 = 1 begin create table [t] (id int) end",
        ] { expect(sql, driver, ["app"]) }
        expect("use Shop\nGO\ncreate table t (id int)", driver, ["shop"])
        expect("create table t (id int) use [My Shop] drop table t", driver, ["app", "My Shop"])
        for sql in [
            "", "use shop", "insert into t select 1", "fetch next from c into @id", "select 1 as a into #t", "create table #t (id int)",
            "select 'create table t' -- drop table t", "select [drop], created from t", "update t set a = 1",
        ] { #expect(changes(sql, driver).isEmpty, "\(sql)") }
        expect("create table t (id int)", on: nil, driver, [])
        // A hint is no USE.
        expect("select * from t option (use hint ('FORCE_ORDER')) create table x (id int)", driver, ["app"])
        expect("drop table Archive.dbo.t", driver, ["app", "archive"])
        expect("select * into [Old Shop]..copy from t", driver, ["app", "Old Shop"])
        expect("exec Archive.dbo.sp_rename 't', 'u'", driver, ["app", "archive"])
        #expect(changes("select * from Archive.dbo.t", driver).isEmpty)
    }

    /// Every schema is in the tab's own database, so names before a dot say
    /// nothing about another.
    @Test func postgresChangesOnlyItsOwnDatabase() {
        let driver = PostgresDriver()
        expect(#"create table sales.orders (id int)"#, driver, ["app"])
        expect("create schema sales", driver, ["app"])
        expect(#"drop table "a;b""#, driver, ["app"])
        expect("do $$ begin; drop table t; end $$", driver, [])
    }

    @Test func mySQLNamesOtherDatabases() {
        let driver = MySQLDriver()
        expect("create table other.t (id int)", driver, ["app", "other"])
        expect("rename table a.t to `B ``b`.t", driver, ["app", "a", "B `b"])
        expect("create table other.t (id int)", on: nil, driver, ["other"])
        expect("create table t (id int)", on: nil, driver, [])
        expect("select * from other.t; drop table t", driver, ["app"])
        expect("create schema sales", driver, [], list: true)
    }

    @Test func mySQLFollowsUse() {
        let driver = MySQLDriver()
        expect("use One; create table t (id int); use `Two`; drop table t; use three", driver, ["one", "Two"])
        expect("create table t (id int); use other", driver, ["app"])
        #expect(changes("use other", driver).isEmpty)
    }
}

private final class NoSecrets: SecretStore {
    func secret(_ account: String) -> String? { nil }
    func setSecret(_ value: String?, for account: String) {}
}

/// A server whose tables are seen by other connections once committed.
private final class TableServer: Sendable {
    struct State {
        var databases = ["app": ["orders"], "other": [], "quiet": []]
        /// By database, how often its catalog was read.
        var reads: [String: Int] = [:]
        /// Reading a catalog waits while this is so.
        var isHeld = false
        /// How many of those that wait go on all the same.
        var letsThrough = 0
        /// Reads that hang, each by its database and which of its reads it is. The list's are under "".
        var hung: Set<String> = []
        /// What a tab asks once a run is done waits while this is so.
        var holdsEnd = false
        var isDown = false
    }
    let state = OSAllocatedUnfairLock(initialState: State())
}

/// Knows `create table [database.]name`, `create database` and `drop
/// database`, transactions, and `bad`, which fails.
private struct TableDriver: DatabaseDriver {
    let id = "tables"
    let name = "Tables"
    var hasSchemas: Bool
    let server: TableServer
    var dialect: SQLDialect { hasSchemas ? PostgresDriver().dialect : MySQLDriver().dialect }
    let connectionFields = [ConnectionField(id: "db", label: "Database")]
    let databaseField: String? = "db"
    var capabilities: DriverCapabilities { DriverCapabilities(hasTransactionalDDL: hasSchemas) }

    func connect(_ settings: ConnectionSettings) async throws -> any DatabaseConnection {
        if server.state.withLock({ $0.isDown }) { throw DatabaseError(kind: .connection, message: "down") }
        return Connection(database: settings["db"] ?? "app", driver: self)
    }

    actor Connection: DatabaseConnection {
        nonisolated let summary = "Tables"
        nonisolated let database: String?
        let driver: TableDriver
        var made: [(database: String, table: String)] = []
        var isOpen = false

        init(database: String, driver: TableDriver) {
            self.database = database
            self.driver = driver
        }

        func run(_ sql: String, rowLimit: Int) async throws -> [QueryResult] {
            var results: [QueryResult] = []
            for statement in sql.split(separator: ";") {
                let words = statement.split(separator: " ").map(String.init)
                switch words.first {
                case "begin": isOpen = true
                case "rollback":
                    made = []
                    isOpen = false
                case "commit": isOpen = false
                case "bad": throw DatabaseError(kind: .query, message: "bad", resultsBefore: results)
                case "create" where words[1] == "database": driver.server.state.withLock { $0.databases[words[2]] = [] }
                case "drop" where words[1] == "database": driver.server.state.withLock { $0.databases[words[2]] = nil }
                case "create":
                    let name = words[2].split(separator: ".").map(String.init)
                    made.append((!driver.hasSchemas && name.count == 2 ? name[0] : database ?? "", name[name.count - 1]))
                default: break
                }
                if !isOpen || !driver.capabilities.hasTransactionalDDL {
                    let made = made
                    driver.server.state.withLock { for new in made { $0.databases[new.database]?.append(new.table) } }
                    self.made = []
                }
                results.append(QueryResult(status: "OK"))
            }
            return results
        }
        nonisolated func cancel() {}
        func isInTransaction() async -> Bool {
            while driver.server.state.withLock({ $0.holdsEnd }) { try? await Task.sleep(for: .milliseconds(2)) }
            return isOpen
        }
        func currentSchema() async -> String? { driver.hasSchemas ? "public" : nil }
        func databases() async throws -> [String] {
            let (names, turn) = driver.server.state.withLock { state in
                state.reads["", default: 0] += 1
                return (state.databases.keys.sorted(), state.reads[""] ?? 0)
            }
            await hang("", turn)
            return names
        }
        private func hang(_ name: String, _ turn: Int) async {
            while driver.server.state.withLock({ $0.hung.contains("\(name) \(turn)") }) { try? await Task.sleep(for: .milliseconds(5)) }
        }
        func catalog() async throws -> [CatalogNode] {
            let name = database ?? ""
            let (tables, turn) = driver.server.state.withLock { state in
                state.reads[name, default: 0] += 1
                return (state.databases[name], state.reads[name] ?? 0)
            }
            guard let tables else { throw DatabaseError(kind: .query, message: "no database \(name)") }
            while driver.server.state.withLock({ state in
                guard state.isHeld else { return false }
                guard state.letsThrough > 0 else { return true }
                state.letsThrough -= 1
                return false
            }) { try? await Task.sleep(for: .milliseconds(5)) }
            await hang(name, turn)
            let nodes = tables.map { CatalogNode(name: $0, kind: "table") }
            return driver.hasSchemas ? [CatalogNode(name: "public", kind: "schema", children: nodes)] : nodes
        }
        func describe(_ table: CatalogObject) async throws -> TableDescription { TableDescription(columns: []) }
        func ddl(for object: CatalogObject) async throws -> String { "" }
        func close() async {}
    }
}

@MainActor
@Suite struct CatalogChangesTests {
    private let server = TableServer()

    private func waitFor(_ condition: () -> Bool, _ location: SourceLocation = #_sourceLocation) async {
        await waitUntil(condition)
        #expect(condition(), sourceLocation: location)
    }

    /// Long enough for a reread that should not come to have come.
    private func pause() async { try? await Task.sleep(for: .milliseconds(100)) }

    /// A store with the trees of `app` and `other` showing, and `quiet` off.
    private func store(hasSchemas: Bool) async -> ConnectionStore {
        let driver = TableDriver(hasSchemas: hasSchemas, server: server)
        let store = ConnectionStore(registry: DriverRegistry([driver]), secrets: NoSecrets(), fileURL: nil)
        store.save(SavedConnection(id: "s", name: "S", driver: "tables", values: ["db": "app"]))
        store.connect("s")
        await waitFor { databases(store) != nil }
        for name in ["app", "other"] {
            store.loadCatalog("s", database: name)
            await waitFor { tables(store, name) != nil }
        }
        return store
    }

    private func databases(_ store: ConnectionStore) -> [String]? {
        if case .connected(_, let databases, _) = store.state("s") { databases } else { nil }
    }

    private func tables(_ store: ConnectionStore, _ database: String) -> [String]? {
        guard case .loaded(let nodes)? = store.catalog("s", database: database) else { return nil }
        return nodes.flatMap { $0.kind == "schema" ? $0.children : [$0] }.map(\.name)
    }

    private func reads(_ database: String) -> Int { server.state.withLock { $0.reads[database] ?? 0 } }

    private func pane(_ store: ConnectionStore) -> QueryPane {
        QueryPane(settings: ["connection": "s"], appearance: Appearance(), connections: store)
    }

    private func run(_ sql: String, in pane: QueryPane) async {
        (pane.keyView as? NSTextView)?.string = sql
        pane.runAll()
        await waitFor { !pane.isBusy }
    }

    @Test(arguments: [true, false])
    func aTableMadeInATabShows(hasSchemas: Bool) async {
        let store = await store(hasSchemas: hasSchemas)
        let pane = pane(store)
        await run("select 1", in: pane)
        await pause()
        #expect(reads("app") == 1)
        await run("create table lines", in: pane)
        await waitFor { tables(store, "app") == ["orders", "lines"] }
        #expect(reads("other") == 1)
        pane.terminate()
    }

    /// What is committed stays when the tab is closed as soon as its results show.
    @Test(arguments: [true, false])
    func aTableMadeInATabThatClosesAtOnceShows(hasSchemas: Bool) async {
        let store = await store(hasSchemas: hasSchemas)
        let pane = pane(store)
        server.state.withLock { $0.holdsEnd = true }
        (pane.keyView as? NSTextView)?.string = "create table lines"
        pane.runAll()
        await waitFor { pane.footer.stringValue == "OK" || pane.footer.stringValue.hasPrefix("OK ") }
        pane.terminate()
        server.state.withLock { $0.holdsEnd = false }
        await waitFor { tables(store, "app") == ["orders", "lines"] }
    }

    /// The old tree stays up while the new one is read.
    @Test func theTreeIsNotTakenDownMeanwhile() async {
        let store = await store(hasSchemas: true)
        let pane = pane(store)
        server.state.withLock { $0.isHeld = true }
        await run("create table lines", in: pane)
        await waitFor { reads("app") == 2 }
        #expect(tables(store, "app") == ["orders"])
        server.state.withLock { $0.isHeld = false }
        await waitFor { tables(store, "app") == ["orders", "lines"] }
        pane.terminate()
    }

    /// A read asked for before the change is not the one that counts.
    @Test func aTableMadeWhileTheTreeIsReadShows() async {
        let store = await store(hasSchemas: true)
        let pane = pane(store)
        store.closeDatabase("s", "app")
        server.state.withLock { $0.isHeld = true }
        store.loadCatalog("s", database: "app")
        await waitFor { reads("app") == 2 }
        await run("create table lines", in: pane)
        await waitFor { reads("app") == 3 }
        server.state.withLock { $0.isHeld = false }
        await waitFor { tables(store, "app") == ["orders", "lines"] }
        await pause()
        #expect(tables(store, "app") == ["orders", "lines"])
        pane.terminate()
    }

    @Test func theDatabaseNamedInTheStatementIsReadAgain() async {
        let store = await store(hasSchemas: false)
        let pane = pane(store)
        await run("create table OTHER.lines; create table other.more; create table quiet.x", in: pane)
        await waitFor { tables(store, "other")?.contains("more") == true }
        // One that is off is not turned on.
        await pause()
        #expect(store.catalog("s", database: "quiet") == nil)
        pane.terminate()
    }

    @Test func aTransactionIsWaitedFor() async {
        let store = await store(hasSchemas: true)
        let pane = pane(store)
        await run("begin; create table lines", in: pane)
        await run("select 1", in: pane)
        await pause()
        #expect(reads("app") == 1)
        await run("commit", in: pane)
        await waitFor { tables(store, "app") == ["orders", "lines"] }

        // Lost with its session, it is not waited for any longer.
        await run("begin; create table gone", in: pane)
        pane.letGoOfConnection()
        let before = reads("app")
        await run("select 1", in: pane)
        await pause()
        #expect(reads("app") == before)
        #expect(tables(store, "app") == ["orders", "lines"])
        pane.terminate()
    }

    /// Without transactional DDL a transaction hides nothing.
    @Test func whereDDLCommitsItselfNothingIsWaitedFor() async {
        let store = await store(hasSchemas: false)
        let pane = pane(store)
        await run("begin; create table lines", in: pane)
        await waitFor { tables(store, "app") == ["orders", "lines"] }
        pane.terminate()
    }

    @Test func whatRanBeforeAnErrorCounts() async {
        let store = await store(hasSchemas: false)
        let pane = pane(store)
        await run("bad; create table never", in: pane)
        await pause()
        #expect(reads("app") == 1)
        await run("create table lines; bad", in: pane)
        await waitFor { tables(store, "app") == ["orders", "lines"] }
        pane.terminate()
    }

    @Test func theListOfDatabasesFollows() async {
        let store = await store(hasSchemas: true)
        let pane = pane(store)
        await run("create database fresh", in: pane)
        await waitFor { databases(store) == ["app", "fresh", "other", "quiet"] }
        #expect(tables(store, "app") == ["orders"] && tables(store, "other") == [])
        await run("drop database other", in: pane)
        await waitFor { databases(store) == ["app", "fresh", "quiet"] }
        #expect(store.catalog("s", database: "other") == nil)
        pane.terminate()
    }

    /// Refresh reads the list and what is open, and closes none of it.
    @Test func refreshKeepsWhatIsOpen() async {
        let store = await store(hasSchemas: true)
        server.state.withLock {
            $0.databases["app"] = ["renamed"]
            $0.databases["fresh"] = []
            $0.isHeld = true
        }
        store.refresh("s")
        #expect(tables(store, "app") == ["orders"] && databases(store) == ["app", "other", "quiet"])
        server.state.withLock { $0.isHeld = false }
        await waitFor { tables(store, "app") == ["renamed"] && databases(store)?.contains("fresh") == true }
        #expect(tables(store, "other") == [] && store.catalog("s", database: "quiet") == nil)

        server.state.withLock { $0.isDown = true }
        store.refresh("s")
        await waitFor { store.state("s") == .failed("down") }
    }

    /// However often it is asked for, one read runs at a time. What it finds
    /// shows when it is done, and one more finds what changed meanwhile.
    @Test func refreshingAgainKeepsTheReadUnderWay() async {
        let store = await store(hasSchemas: true)
        server.state.withLock { ($0.databases["app"], $0.isHeld) = (["first"], true) }
        store.reread("s", database: "app")
        await waitFor { reads("app") == 2 }
        #expect(store.isRereading("s", database: "app") && !store.isRereading("s", database: "other"))
        server.state.withLock { $0.databases["app"] = ["second"] }
        for _ in 0..<5 { store.reread("s", database: "app") }
        await pause()
        #expect(reads("app") == 2 && tables(store, "app") == ["orders"])

        server.state.withLock { $0.isHeld = false }
        await waitFor { tables(store, "app") == ["second"] && !store.isRereading("s", database: "app") }
        await pause()
        #expect(reads("app") == 3)
    }

    /// The one under way is shown even while the next is being read.
    @Test func aSlowReadIsShownBeforeTheNextIsDone() async {
        let store = await store(hasSchemas: true)
        server.state.withLock { ($0.databases["app"], $0.isHeld) = (["first"], true) }
        store.reread("s", database: "app")
        await waitFor { reads("app") == 2 }
        store.reread("s", database: "app")
        server.state.withLock { ($0.databases["app"], $0.letsThrough) = (["second"], 1) }
        await waitFor { reads("app") == 3 }
        #expect(tables(store, "app") == ["first"] && store.isRereading("s", database: "app"))
        server.state.withLock { $0.isHeld = false }
        await waitFor { tables(store, "app") == ["second"] }
    }

    /// A read from before a rename does not put the old name back.
    @Test func aReadFromBeforeARenameIsNotShown() async throws {
        let store = await store(hasSchemas: true)
        server.state.withLock { $0.isHeld = true }
        store.reread("s", database: "app")
        await waitFor { reads("app") == 2 }
        try await store.rename(
            "s", database: "app", CatalogObject(kind: .table, schema: "public", name: "orders"), to: "sales", confirm: { _ in true })
        #expect(tables(store, "app") == ["sales"])
        server.state.withLock { ($0.databases["app"], $0.letsThrough) = (["sales", "more"], 1) }
        await waitFor { reads("app") == 3 }
        #expect(tables(store, "app") == ["sales"])
        server.state.withLock { $0.isHeld = false }
        await waitFor { tables(store, "app") == ["sales", "more"] }
    }

    /// The tree has no such change yet, so what is found meanwhile is news.
    @Test func aReadFromBeforeAnotherChangeIsShown() async throws {
        let store = await store(hasSchemas: true)
        server.state.withLock { ($0.databases["app"], $0.isHeld) = (["first"], true) }
        store.reread("s", database: "app")
        await waitFor { reads("app") == 2 }
        try await store.change("s", database: "app", sql: "create table lines")
        server.state.withLock { $0.letsThrough = 1 }
        await waitFor { reads("app") == 3 }
        #expect(tables(store, "app") == ["first"])
        server.state.withLock { $0.isHeld = false }
        await waitFor { tables(store, "app") == ["first", "lines"] }
    }

    /// One that has taken too long is replaced by the next, and what it finds is dropped.
    @Test func aReadThatHangsIsReplaced() async {
        let store = await store(hasSchemas: true)
        server.state.withLock { ($0.databases["app"], $0.hung) = (["old"], ["app 2"]) }
        store.reread("s", database: "app")
        await waitFor { reads("app") == 2 }
        store.rereadPatience = .zero
        server.state.withLock { $0.databases["app"] = ["new"] }
        store.reread("s", database: "app")
        await waitFor { tables(store, "app") == ["new"] && !store.isRereading("s", database: "app") }
        server.state.withLock { $0.hung = [] }
        await pause()
        #expect(reads("app") == 3 && tables(store, "app") == ["new"])
    }

    @Test func aListThatHangsIsReplaced() async {
        let store = await store(hasSchemas: true)
        let before = reads("")
        server.state.withLock { $0.hung = [" \(before + 1)"] }
        store.refresh("s")
        await waitFor { reads("") == before + 1 }
        store.rereadPatience = .zero
        server.state.withLock { $0.databases["fresh"] = [] }
        store.refresh("s")
        await waitFor { databases(store)?.contains("fresh") == true && !store.isRereadingList("s") }
        server.state.withLock { $0.hung = [] }
        await pause()
        #expect(reads("") == before + 2 && databases(store)?.contains("fresh") == true)
    }

    /// Turned off and on again, it does not wait for a read that hangs.
    @Test func connectingAgainGivesUpOnARead() async {
        let store = await store(hasSchemas: true)
        server.state.withLock { $0.isHeld = true }
        store.refresh("s")
        await waitFor { reads("app") == 2 }
        store.disconnect("s")
        #expect(!store.isRereading("s", database: "app") && !store.isRereadingList("s"))
        store.connect("s")
        await waitFor { databases(store) != nil }
        store.loadCatalog("s", database: "app")
        await waitFor { reads("app") == 3 }
        server.state.withLock { ($0.databases["app"], $0.isHeld) = (["new"], false) }
        await waitFor { tables(store, "app") != nil }
        store.reread("s", database: "app")
        await waitFor { tables(store, "app") == ["new"] && !store.isRereading("s", database: "app") }
    }
}
