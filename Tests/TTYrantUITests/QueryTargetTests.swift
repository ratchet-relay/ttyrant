import AppKit
import DatabaseDriver
import Foundation
import SQLServerDriver
import Testing
import TTYrantKit
@testable import TTYrantUI

private final class NoSecrets: SecretStore {
    func secret(_ account: String) -> String? { nil }
    func setSecret(_ value: String?, for account: String) {}
}

/// What was asked of the fake server, and what keeps its sessions open.
private final class ServerLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []
    private var why: String?
    var lines: [String] { lock.withLock { entries } }
    /// Without the closes: the menus' own connections close when they like.
    var runs: [String] { lines.filter { $0 != "close" } }
    var reason: String? {
        get { lock.withLock { why } }
        set { lock.withLock { why = newValue } }
    }
    /// How often a session was asked what it would lose.
    private var asks = 0
    var reasonsAsked: Int { lock.withLock { asks } }
    func countReason() { lock.withLock { asks += 1 } }
    /// `hold` runs while this is so, and a session with something to lose does not say so.
    private var held = false
    var isHeld: Bool {
        get { lock.withLock { held } }
        set { lock.withLock { held = newValue } }
    }
    /// A connection is not let in while this is so.
    private var heldConnecting = false
    var isConnectingHeld: Bool {
        get { lock.withLock { heldConnecting } }
        set { lock.withLock { heldConnecting = newValue } }
    }
    /// What listing the databases fails with.
    private var listing: DatabaseError?
    var listingError: DatabaseError? {
        get { lock.withLock { listing } }
        set { lock.withLock { listing = newValue } }
    }
    /// What was dropped, and whether the server answers at all.
    private var goneNames: Set<String> = []
    var gone: Set<String> {
        get { lock.withLock { goneNames } }
        set { lock.withLock { goneNames = newValue } }
    }
    private var down = false
    var isDown: Bool {
        get { lock.withLock { down } }
        set { lock.withLock { down = newValue } }
    }
    func add(_ line: String) { lock.withLock { entries.append(line) } }
    /// Apart from the lines: tabs read catalogs when they like.
    private var catalogs = 0
    var catalogReads: Int { lock.withLock { catalogs } }
    private var opened = 0
    var connections: Int { lock.withLock { opened } }
    private var places: [String] = []
    /// The databases connected to, in order.
    var opens: [String] { lock.withLock { places } }
    func countConnection(to database: String) {
        lock.withLock {
            opened += 1
            places.append(database)
        }
    }
    private var closed = 0
    /// How many connections are open.
    var stillOpen: Int { lock.withLock { opened - closed } }
    func countClose() { lock.withLock { closed += 1 } }
    func countCatalog() { lock.withLock { catalogs += 1 } }
    func clear() { lock.withLock { entries = [] } }
}

/// A server with the databases `app` and `other`, each with the schemas
/// `public`, `sales` and the server's own `sys`. `schema x` and `use x` move
/// the session; anything else is logged with where it ran.
private struct FakeServer: DatabaseDriver {
    let id: String
    var hasSchemas = true
    var capabilities = DriverCapabilities(planning: PlanSupport(parameters: .anyValue))
    let log: ServerLog
    var name: String { id }
    var urlSchemes: [String] { [id] }
    var dialect = SQLDialect(keywords: [])
    let connectionFields = [ConnectionField(id: "db", label: "Database")]
    let databaseField: String? = "db"
    var serverDatabase: String?
    func isSystemSchema(_ name: String) -> Bool { name == "sys" }
    func connect(_ settings: ConnectionSettings) async throws -> any DatabaseConnection {
        log.countConnection(to: settings["db"] ?? "app")
        // Not ended by a cancel, as with a driver that finishes the try it is at.
        while log.isConnectingHeld { try? await Task.sleep(for: .milliseconds(5)) }
        if log.isDown { throw DatabaseError(kind: .connection, message: "no answer") }
        let database = settings["db"] ?? "app"
        if log.gone.contains(database) {
            var error = DatabaseError(kind: .connection, message: "no database \(database)")
            error.refusesOnlyDatabase = true
            throw error
        }
        return Connection(database: database, hasSchemas: hasSchemas, log: log)
    }

    actor Connection: DatabaseConnection {
        nonisolated let summary: String
        nonisolated let place: ServerPlace? = ServerPlace(login: "me@fake", product: "Fake 1")
        var isOpen = false
        nonisolated let database: String?
        let hasSchemas: Bool
        let log: ServerLog
        var now: String
        var schema = "public"
        var path: [String] = []
        var isSession = false

        init(database: String, hasSchemas: Bool, log: ServerLog) {
            self.database = database
            self.hasSchemas = hasSchemas
            self.log = log
            now = database
            summary = "me@fake/\(database), Fake"
        }

        func run(_ sql: String, rowLimit: Int) async throws -> [QueryResult] {
            isSession = true
            let words = sql.split(separator: " ").map(String.init)
            switch words.first {
            case "schema": schema = words[1]
            case "use": now = words[1]
            case "begin": isOpen = true
            case "commit": isOpen = false
            case "gone": throw DatabaseError(kind: .connection, message: "gone")
            case "hold": while log.isHeld { try await Task.sleep(for: .milliseconds(5)) }
            case "print":
                var said = QueryResult(status: "Done")
                said.messages = (1...12).map { ServerMessage(text: "step \($0)") } + [ServerMessage(level: .error, text: "bad")]
                return [said]
            case "both", "fail":
                var rows = QueryResult(columns: [.init(name: "a", typeName: "int")], rows: [["1"]])
                rows.messages = (1...12).map { ServerMessage(text: "step \($0)") } + [ServerMessage(level: .error, text: "bad", position: 3)]
                let results = [rows, QueryResult(status: "2 rows affected", rowsAffected: 2)]
                guard words[0] == "fail" else { return results }
                var error = DatabaseError(kind: .query, message: "oops", position: 1, resultsBefore: results)
                error.place = 1
                throw error
            case "rows": return [QueryResult(columns: [.init(name: "a", typeName: "int")], rows: [["1"]])]
            // A table only `public` has.
            case "orders" where schema != "public":
                while log.isHeld { try await Task.sleep(for: .milliseconds(5)) }
                throw DatabaseError(kind: .query, message: "no orders", position: 1)
            default: log.add("\(sql) @ \(now)\(hasSchemas ? "." + schema : "")")
            }
            return []
        }
        nonisolated func cancel() {}
        func databases() async throws -> [String] {
            if let error = log.listingError { throw error }
            return ["app", "other"].filter { !log.gone.contains($0) }
        }
        func schemas() async throws -> [String] {
            hasSchemas ? ["public", "sales", "sys"].filter { !log.gone.contains($0) } : []
        }
        func currentSchema() async -> String? { hasSchemas ? schema : nil }
        func currentDatabase() async -> String? { now }
        func isInTransaction() async -> Bool { isOpen }
        /// `sales` is looked in after `public`, and nothing after another.
        /// The one of temporary tables is not told.
        func schemaPath() async -> [String]? {
            switch schema {
            case "public": ["public", "sales"]
            case "pg_temp_0": ["sales", "public"]
            default: [schema]
            }
        }
        func restrict(to limits: ReadLimits) async throws {}
        func setSchemas(_ names: [String]) async throws { path = names }
        func plan(_ sql: String, values: [SampleValue]) async throws -> QueryPlan {
            log.add("plan \(sql) @ \(now).\(path.joined(separator: ","))")
            if sql == "advised" {
                return QueryPlan(steps: [.init(.scan, name: "Scan", table: "orders", ownCost: 1, conditions: [.init(column: "a", rowsKept: 1)])])
            }
            return QueryPlan(steps: [.init(.scan, name: "Scan")])
        }
        func statistics(of table: CatalogObject) async throws -> TableStatistics {
            try await withTaskCancellationHandler {
                while log.isHeld { try await Task.sleep(for: .milliseconds(5)) }
            } onCancel: {
                log.add(Thread.isMainThread ? "stopped on main" : "stopped")
            }
            return TableStatistics(rowCount: 1_000_000)
        }
        func indexStatement(for condition: QueryPlan.Step.Condition, on table: CatalogObject) async throws -> PlanAdvice.Index? {
            .init(sql: "create index")
        }
        func setSchema(_ name: String) async throws {
            if name == "denied" { throw DatabaseError(kind: .query, message: "not \(name)", hint: "ask") }
            isSession = true
            guard try await schemas().contains(name) else { throw DatabaseError(kind: .query, message: "no schema \(name)") }
            schema = name
        }
        func reasonToStayOpen() async -> String? {
            let reason = log.reason
            log.countReason()
            while reason != nil, log.isHeld { try? await Task.sleep(for: .milliseconds(5)) }
            return reason
        }
        func catalog() async throws -> [CatalogNode] {
            log.countCatalog()
            let table = CatalogNode(name: "orders", kind: "table")
            return hasSchemas ? try await schemas().map { CatalogNode(name: $0, kind: "schema", children: [table]) } : [table]
        }
        func describe(_ table: CatalogObject) async throws -> TableDescription { TableDescription(columns: []) }
        func ddl(for object: CatalogObject) async throws -> String { "" }
        /// Only a tab's session runs anything or has a schema set; the others just read.
        func close() async {
            log.countClose()
            if isSession { log.add("close") }
        }
    }
}

@MainActor
@Suite struct QueryTargetTests {
    private let log = ServerLog()
    private let store: ConnectionStore
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    init() {
        store = ConnectionStore(
            registry: DriverRegistry([FakeServer(id: "tree", log: log), FakeServer(id: "flat", hasSchemas: false, log: log),
                FakeServer(id: "bare", capabilities: DriverCapabilities(hasCatalog: false), log: log)]),
            secrets: NoSecrets(), fileURL: folder.appendingPathComponent("connections.json"))
        store.save(SavedConnection(id: "t", name: "Tree", driver: "tree", values: ["db": "app"]))
        store.save(SavedConnection(id: "f", name: "Flat", driver: "flat", values: ["db": "app"]))
    }

    private func pane(_ settings: [String: String]) -> QueryPane {
        var appearance = Appearance()
        appearance.databaseAdvisesOnPlans = true
        return QueryPane(settings: settings.merging(["text": "q"]) { $0 + $1 }, appearance: appearance, connections: store)
    }

    /// A macro's query starts where its connection lands, and its menus are read from the server.
    @Test func aMacrosQueryIsGivenAPlace() async {
        let model = MacroEditorModel(id: nil, kind: .query, store: nil, connections: store)
        func wait(for isDone: () -> Bool) async {
            for _ in 0..<400 where !isDone() { try? await Task.sleep(for: .milliseconds(5)) }
            #expect(isDone())
        }
        model.choose(connection: "t")
        await wait { model.query.schema != nil }
        #expect(model.query.database == "app" && model.query.schema == "public")
        #expect(model.places.databases == ["app", "other"] && model.places.schemas == ["public", "sales"])
        #expect(model.place.problem == nil)
        // The names to complete from are read once there is a query, and again for another database.
        var needed: [String?] = []
        model.onNamesNeeded = { [store] id, database in
            needed.append(database)
            if case .connected = store.state(id) { store.loadCatalog(id, database: database) }
        }
        store.connect("t")
        await wait { if case .connected = store.state("t") { true } else { false } }
        #expect(model.completionNames.catalog.isEmpty && needed.isEmpty)
        model.query.text = "select"
        await wait { !model.completionNames.catalog.isEmpty }
        #expect(needed == ["app"] && model.completionNames.schema == "public")
        model.query.schema = "sales"
        #expect(model.completionNames.schema == "sales")
        model.choose(database: "other")
        #expect(needed == ["app", "other"])
        #expect(model.query.schema == nil && model.place.problem != nil)
        await wait { model.query.schema == "public" }
        model.choose(connection: "f")
        await wait { model.query.database != nil }
        #expect(model.query.schema == nil && model.place.problem == nil)
    }

    /// All that a script prints is there to read, where the rows would be.
    @Test func whatIsPrintedTakesTheGridsPlace() async {
        let pane = pane(["connection": "t"])
        #expect(pane.messages.scrollView.isHidden)
        await run("print", in: pane)
        #expect(pane.messages.text == ((1...12).map { "step \($0)" } + ["bad"]).joined(separator: "\n"))
        #expect(!pane.messages.scrollView.isHidden)
        await run("rows", in: pane)
        #expect(pane.messages.scrollView.isHidden && pane.messages.text.isEmpty)
        // An error with no results before it is there in full, with none of the last run's. Under it is one line.
        let height = pane.footer.fittingSize.height
        await run("print", in: pane)
        await run("schema sales", in: pane)
        await run("orders", in: pane)
        #expect(!pane.messages.scrollView.isHidden && pane.messages.text == "no orders\nAt line 1, column 1.")
        #expect(pane.footer.stringValue == "no orders Line 1" && pane.footer.onClick == nil && pane.footer.fittingSize.height == height)
    }

    /// Rows and messages of one run are both there, and an error leads to its place.
    @Test func aRunWithBothSwitchesBetweenThem() async throws {
        let pane = pane(["connection": "t"])
        let editor = try #require(pane.keyView as? NSTextView)
        let list = try #require(pane.messages.scrollView.documentView as? NSTextView)
        func pick(_ segment: Int) {
            pane.viewSwitch.selectedSegment = segment
            _ = pane.viewSwitch.target?.perform(pane.viewSwitch.action, with: pane.viewSwitch)
        }
        func link(at text: String) -> Any? {
            list.textStorage?.attribute(.link, at: (list.string as NSString).range(of: text).location, effectiveRange: nil)
        }
        #expect(pane.viewSwitch.isHidden)
        await run("both", in: pane)
        #expect(!pane.viewSwitch.isHidden && pane.viewSwitch.selectedSegment == 0 && pane.messages.scrollView.isHidden)
        func barHeight() -> CGFloat? { pane.viewSwitch.superview?.superview?.fittingSize.height }
        let height = barHeight()
        pick(1)
        #expect(!pane.messages.scrollView.isHidden && height != nil && barHeight() == height)
        #expect(pane.messages.text == (["1 row"] + (1...12).map { "step \($0)" } + ["bad", "At line 1, column 3.", "2 rows affected"]).joined(separator: "\n"))
        #expect(pane.footer.onClick == nil)
        pick(0)
        #expect(pane.messages.scrollView.isHidden)
        // The line under the grid leads there too.
        pane.footer.onClick?()
        #expect(!pane.messages.scrollView.isHidden && pane.viewSwitch.selectedSegment == 1)

        editor.setSelectedRange(NSRange(location: 0, length: 0))
        #expect(link(at: "step 1") == nil)
        #expect(pane.messages.textView(list, clickedOnLink: try #require(link(at: "bad")), at: 0))
        #expect(editor.selectedRange() == NSRange(location: 2, length: 0))
        // Once the text is another, the place is not known.
        editor.insertText("x", replacementRange: NSRange(location: 0, length: 0))
        #expect(link(at: "bad") == nil && !pane.messages.hasPlaces)

        await run("fail", in: pane)
        #expect(pane.messages.text.hasPrefix("1 row\noops\nAt line 1, column 1.\nstep 1\n") && link(at: "oops") != nil)
        // Without messages there is nothing to switch to, and it is as before.
        pick(1)
        await run("rows", in: pane)
        #expect(pane.viewSwitch.isHidden && pane.messages.scrollView.isHidden && pane.messages.text.isEmpty)
        await run("print", in: pane)
        #expect(pane.viewSwitch.isHidden && !pane.messages.scrollView.isHidden)
    }

    /// An error that is not of a run is there in full too, and loses neither the rows nor itself to a click.
    @Test func anErrorBesidesARunIsReadInFull() async {
        let pane = pane(["connection": "t"])
        await run("rows", in: pane)
        #expect(pane.viewSwitch.isHidden && pane.footer.onClick == nil)
        pane.choose(schema: "denied")
        await waitUntil { !pane.messages.text.isEmpty }
        #expect(pane.messages.text == "not denied\nHint: ask" && !pane.messages.scrollView.isHidden)
        #expect(pane.footer.stringValue == "not denied · Hint: ask" && pane.footer.onClick == nil)
        #expect(!pane.viewSwitch.isHidden && pane.viewSwitch.selectedSegment == 1)
        // Once it works, the error is gone and the rows are back.
        pane.choose(schema: "sales")
        await waitUntil { pane.viewSwitch.isHidden }
        #expect(pane.viewSwitch.isHidden && pane.messages.scrollView.isHidden && pane.messages.text.isEmpty)
        // After the run's own messages, which stay.
        await run("both", in: pane)
        #expect(pane.footer.onClick != nil)
        let said = pane.messages.text
        pane.choose(schema: "denied")
        await waitUntil { pane.messages.text != said }
        #expect(pane.messages.text == said + "\nnot denied\nHint: ask")
        #expect(pane.footer.onClick == nil)
    }

    /// What the last run said is not about the one that starts. Its rows stay until there are new ones.
    @Test func aRunThatStartsTakesTheLastOnesMessagesAway() async {
        let pane = pane(["connection": "t"])
        func hold() async {
            log.isHeld = true
            (pane.keyView as? NSTextView)?.string = "hold"
            pane.run()
            await wait { pane.runSummary?.text.hasPrefix("Running") == true }
            #expect(pane.isBusy && pane.messages.text.isEmpty && pane.footer.stringValue.isEmpty)
        }
        func letGo() async {
            log.isHeld = false
            await settle(pane)
        }
        await run("fail", in: pane)
        pane.footer.onClick?()
        #expect(!pane.messages.scrollView.isHidden)
        // With nothing to run, all of it stays, and so does what is picked.
        let (said, line) = (pane.messages.text, pane.footer.stringValue)
        await run("  ", in: pane)
        #expect(said.contains("oops") && pane.messages.text == said && pane.footer.stringValue == line)
        #expect(!pane.messages.scrollView.isHidden && !pane.viewSwitch.isHidden)

        await hold()
        #expect(pane.messages.scrollView.isHidden && pane.viewSwitch.isHidden)
        #expect(!pane.grid.scrollView.isHidden && (pane.grid.scrollView.documentView as? NSTableView)?.numberOfRows == 1)
        await letGo()

        // Without rows to go back to, the messages' place is only emptied. The next ones are there as ever.
        await run("print", in: pane)
        await hold()
        #expect(!pane.messages.scrollView.isHidden && pane.viewSwitch.isHidden)
        await letGo()
        #expect(pane.messages.scrollView.isHidden)

        // An error that was not of a run goes too.
        await run("rows", in: pane)
        pane.choose(schema: "denied")
        await wait { !pane.messages.text.isEmpty }
        await settle(pane)
        await hold()
        #expect(pane.messages.scrollView.isHidden && (pane.grid.scrollView.documentView as? NSTableView)?.numberOfRows == 1)
        await letGo()
        pane.terminate()
    }

    /// Why a plan may not be the tab's own is first in the line, and in full with the messages, beside the plan.
    @Test func whatAPlanDoesNotSeeIsReadInFull() async {
        let pane = pane(["connection": "t"])
        await run("rows", in: pane)
        pane.explain()
        await settle(pane)
        #expect(pane.viewSwitch.isHidden && pane.footer.stringValue.hasPrefix("Estimated by the server"))
        log.reason = "in a transaction"
        pane.explain()
        await settle(pane)
        #expect(pane.footer.stringValue.hasPrefix("Does not see this tab's transaction · Estimated"))
        #expect(!pane.viewSwitch.isHidden && pane.messages.scrollView.isHidden)
        pane.footer.onClick?()
        #expect(!pane.messages.scrollView.isHidden && pane.messages.text == PlanText.unseenNote("in a transaction"))
        // The next run is not beside a plan.
        await run("rows", in: pane)
        #expect(pane.viewSwitch.isHidden && pane.messages.scrollView.isHidden)
    }

    /// A key that did nothing says why in red, as an error does, and runs nothing.
    @Test func whyNothingRanIsRed() async {
        let store = ConnectionStore(
            registry: DriverRegistry([FakeServer(id: "tsql", log: log, dialect: .sqlServer)]),
            secrets: NoSecrets(), fileURL: folder.appendingPathComponent("tsql.json"))
        store.save(SavedConnection(id: "s", name: "S", driver: "tsql", values: ["db": "app"]))
        let pane = QueryPane(settings: ["connection": "s", "text": "q"], appearance: Appearance(), connections: store)
        func isRed() -> Bool {
            pane.footer.attributedStringValue.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == .systemRed
        }
        await run("a;", in: pane)
        #expect(log.runs == ["a; @ app.public"] && !isRed())
        await run("select 1\nselect 2", in: pane)
        #expect(pane.footer.stringValue == "Nothing ran. Please highlight the query to run." && isRed())
        pane.explain()
        await settle(pane)
        #expect(pane.footer.stringValue == "Nothing to explain. Please highlight the query to run." && isRed())
        #expect(log.runs == ["a; @ app.public"])
        await run("b;", in: pane)
        #expect(log.runs == ["a; @ app.public", "b; @ app.public"] && !isRed())
    }

    /// Another login can have another schema, and one kept from before would fail every run.
    @Test func aSchemaThatCannotBeSetIsNotKept() async {
        let store = ConnectionStore(
            registry: DriverRegistry([FakeServer(id: "own", capabilities: DriverCapabilities(canSetSchema: false), log: log)]),
            secrets: NoSecrets(), fileURL: folder.appendingPathComponent("own.json"))
        store.save(SavedConnection(id: "o", name: "Own", driver: "own", values: ["db": "app"]))
        let pane = QueryPane(settings: ["connection": "o", "schema": "gone", "text": "q"], appearance: Appearance(), connections: store)
        await run("a", in: pane)
        #expect(log.runs == ["a @ app.public"])
        await run("schema sales", in: pane)
        #expect(pane.schemaPicker.titleOfSelectedItem == "sales" && pane.savedSettings?["schema"] == nil)
        pane.choose(schema: "public")
        await run("b", in: pane)
        #expect(log.runs == ["a @ app.public", "b @ app.sales"])
    }

    private func settle(_ pane: QueryPane) async {
        await waitUntil { !pane.isBusy }
        #expect(!pane.isBusy)
    }

    private func run(_ sql: String, in pane: QueryPane) async {
        (pane.keyView as? NSTextView)?.string = sql
        pane.run()
        await settle(pane)
    }

    private func wait(for condition: () -> Bool) async {
        await waitUntil(condition)
        #expect(condition())
    }

    @Test func theEditorCompletesFromWhatThePanelHasReadOfItsDatabase() async throws {
        let pane = pane(["connection": "t", "database": "other", "schema": "sales"])
        let editor = try #require(pane.keyView as? CodeTextView)
        #expect(editor.names?.catalog.isEmpty == true)
        store.connect("t")
        await wait { if case .connected = store.state("t") { true } else { false } }
        store.loadCatalog("t", database: "app")
        await wait { if case .loaded = store.catalog("t", database: "app") { true } else { false } }
        // Another database's names are not this tab's.
        #expect(editor.names?.catalog.isEmpty == true)
        store.loadCatalog("t", database: "other")
        await wait { if case .loaded = store.catalog("t", database: "other") { true } else { false } }
        let names = try #require(editor.names)
        #expect(names.catalog.map(\.name) == ["public", "sales", "sys"])
        #expect(names.schema == "sales")
        #expect(names.isSystemSchema("sys"))
        #expect(log.runs.isEmpty)
    }

    @Test func aTabReadsItsOwnNamesAfterARunWhenThePanelHasNone() async throws {
        let pane = pane(["connection": "t"])
        let editor = try #require(pane.keyView as? CodeTextView)
        func hasNames() -> Bool { editor.names?.catalog.isEmpty == false }
        #expect(!hasNames())
        #expect(log.catalogReads == 0)
        await run("q", in: pane)
        await wait { hasNames() }
        await run("q", in: pane)
        #expect(log.catalogReads == 1)
        // What it changes is read again, and the old names do until then.
        await run("create table t (id int)", in: pane)
        #expect(hasNames())
        await wait { log.catalogReads == 2 }
        // Another database has names of its own.
        pane.choose(database: "other")
        await settle(pane)
        #expect(!hasNames())
        await run("q", in: pane)
        await wait { hasNames() }
        #expect(log.catalogReads == 3)
        // The panel was not turned on by any of it.
        #expect(store.catalog("t", database: "app") == nil)
        pane.terminate()
    }

    /// One login for all of its runs, and none for typing.
    @Test func aDatabaseWithoutACatalogIsNotConnectedToForNames() async throws {
        store.save(SavedConnection(id: "b", name: "Bare", driver: "bare", values: ["db": "app"]))
        let pane = pane(["connection": "b"])
        let editor = try #require(pane.keyView as? CodeTextView)
        editor.insertText("q", replacementRange: NSRange(location: 0, length: 0))
        for _ in 0..<2 { await run("q", in: pane) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(log.connections == 1 && log.catalogReads == 0)
        pane.terminate()

        // Nor by the panel, which a run and an editor of a macro have show where they are.
        let panel = ConnectionsPanelModel(store: store)
        panel.reveal("b", database: "app", named: [], current: nil)
        let names = EditorNames(connection: "b", database: "app", store: store)
        names.onNeeded = { panel.reveal($0, database: $1, named: [], current: nil) }
        names.read(for: EditorAssistance())
        try await Task.sleep(for: .milliseconds(100))
        #expect(log.connections == 1 && store.catalog("b", database: "app") == nil)
        // Opened by hand, it says why there is nothing, without signing in for that.
        store.connect("b")
        await wait { if case .connected = store.state("b") { true } else { false } }
        let before = log.connections
        store.loadCatalog("b", database: "app")
        #expect(store.catalog("b", database: "app") == .unavailable("bare databases cannot be browsed yet."))
        #expect(log.connections == before)
        // As a note, not as something that failed and can be tried again.
        panel.show("b/app", under: ["b", "b/app"])
        #expect(panel.rows.contains { if case .notReadable = $0.content { true } else { false } })
        #expect(!panel.rows.contains { if case .readingFailed = $0.content { true } else { false } })
        // Nor does reading again, by hand or after a change, try to: that would fail, in a login for each database.
        let reads = log.catalogReads
        store.refresh("b")
        var changes = CatalogChanges()
        changes.databases = ["app"]
        store.reread("b", changes)
        try await Task.sleep(for: .milliseconds(100))
        #expect(store.catalog("b", database: "app") == .unavailable("bare databases cannot be browsed yet."))
        #expect(log.catalogReads == reads && log.connections <= before + 1)
    }

    @Test func aTabLeavesReadingToThePanelAndReadsForAURL() async throws {
        store.connect("t")
        await wait { if case .connected = store.state("t") { true } else { false } }
        store.loadCatalog("t", database: "app")
        await wait { if case .loaded = store.catalog("t", database: "app") { true } else { false } }
        let known = pane(["connection": "t"])
        await run("q", in: known)
        #expect(log.catalogReads == 1)
        known.terminate()

        let url = pane(["url": "tree://somewhere"])
        let editor = try #require(url.keyView as? CodeTextView)
        await run("schema sales", in: url)
        await wait { editor.names?.catalog.isEmpty == false }
        #expect(editor.names?.schema == "sales")
        url.terminate()
    }

    @Test func aTabRunsInTheSchemaItWasOpenedOnAndSaysSo() async throws {
        let pane = pane(["connection": "t", "database": "other", "schema": "sales"])
        #expect(pane.connectionPicker.titleOfSelectedItem == "Tree")
        #expect(pane.databasePicker.titleOfSelectedItem == "other")
        #expect(pane.schemaPicker.titleOfSelectedItem == "sales")
        await run("q", in: pane)
        #expect(log.runs == ["q @ other.sales"])
        // Again on the connection made after an idle one was closed.
        pane.letGoOfConnection()
        await run("q", in: pane)
        #expect(log.runs.last == "q @ other.sales")
        // And in the tab a relaunch makes.
        let saved = try #require(pane.savedSettings)
        #expect(saved["database"] == "other" && saved["schema"] == "sales")
        pane.terminate()
    }

    @Test func withNothingChosenTheBarShowsWhereTheServerPutIt() async {
        let pane = pane(["connection": "t"])
        #expect(pane.databasePicker.titleOfSelectedItem == "app")
        #expect(pane.schemaPicker.titleOfSelectedItem == "Default schema")
        await run("q", in: pane)
        #expect(pane.schemaPicker.titleOfSelectedItem == "public")
        // Shown, not chosen: the server may put it elsewhere another day.
        #expect(pane.savedSettings?["schema"] == nil && pane.savedSettings?["database"] == nil)
        pane.terminate()
    }

    @Test func choosingASchemaKeepsTheSessionAndChoosingADatabaseDoesNot() async {
        let pane = pane(["connection": "t"])
        await run("q", in: pane)
        pane.choose(schema: "sales")
        await settle(pane)
        await run("q", in: pane)
        #expect(log.runs == ["q @ app.public", "q @ app.sales"])

        pane.choose(database: "other")
        await settle(pane)
        #expect(pane.title == "Tree · other")
        await wait { pane.schemaPicker.titleOfSelectedItem == "public" }
        await run("q", in: pane)
        #expect(log.runs.last == "q @ other.public")
        #expect(store.isLive("t", database: "other") && !store.isLive("t", database: "app"))
        pane.terminate()
    }

    @Test func aRunThatFailsIsMarkedWithWhatTheDatabaseSaid() async throws {
        let pane = pane(["connection": "t", "schema": "sales"])
        let editor = try #require(pane.keyView as? CodeTextView)
        await run("orders where 1", in: pane)
        #expect(editor.problems.shown == [
            CodeProblem(range: NSRange(location: 0, length: 6), message: "no orders", version: editor.version)
        ])
        pane.terminate()
    }

    /// Where the error is in the text as it is now, nothing says.
    @Test func aRunThatFailsIsNotMarkedInATextEditedWhileItRan() async throws {
        let pane = pane(["connection": "t", "schema": "sales"])
        let editor = try #require(pane.keyView as? CodeTextView)
        editor.string = "orders where 1"
        pane.run()
        editor.insertText(" and 2", replacementRange: NSRange(location: 14, length: 0))
        await settle(pane)
        #expect(editor.problems.shown.isEmpty && editor.drawn(.underlineStyle, at: 0) == nil)
        #expect(log.runs.isEmpty)
        // The next run is of the text as it is.
        pane.run()
        await settle(pane)
        #expect(editor.string == "orders where 1 and 2")
        #expect(editor.problems.shown.map(\.range) == [NSRange(location: 0, length: 6)])
        pane.terminate()
    }

    /// The red line under a name that was not found goes once it no longer
    /// says anything: the tab runs elsewhere, or the same text runs again.
    @Test func anErrorsMarkGoesWithTheErrorItMarked() async throws {
        let pane = pane(["connection": "t", "schema": "sales"])
        let editor = try #require(pane.keyView as? NSTextView)
        func isMarked() -> Bool { editor.drawn(.underlineStyle, at: 0) != nil }
        await run("orders", in: pane)
        #expect(isMarked())
        pane.choose(schema: "public")
        await settle(pane)
        #expect(!isMarked())

        await run("schema sales", in: pane)
        await run("orders", in: pane)
        #expect(isMarked())
        // As when the table has been made since, by somebody else.
        pane.choose(schema: "gone")
        await settle(pane)
        #expect(isMarked())
        log.isHeld = true
        pane.run()
        await wait { !isMarked() }
        log.isHeld = false
        await settle(pane)
        #expect(isMarked())
        pane.terminate()
    }

    @Test func withoutASelectionTheStatementAtTheCursorRunsAndFlashes() async throws {
        let pane = pane(["connection": "t"])
        let editor = try #require(pane.keyView as? CodeTextView)
        editor.string = "a;\nb 1;\nc;"
        func flashed() -> NSRange? {
            var range = NSRange()
            for at in 0..<(editor.string as NSString).length
            where editor.layoutManager?.temporaryAttribute(.backgroundColor, atCharacterIndex: at, longestEffectiveRange: &range,
                in: NSRange(location: 0, length: (editor.string as NSString).length)) != nil { return range }
            return nil
        }
        editor.setSelectedRange(NSRange(location: 7, length: 0))
        pane.run()
        await wait { flashed() == NSRange(location: 3, length: 4) }
        #expect(editor.selectedRange() == NSRange(location: 7, length: 0))
        await settle(pane)
        await editor.flashing?.value
        #expect(flashed() == nil)

        editor.setSelectedRange(NSRange(location: 0, length: 7))
        pane.run()
        await settle(pane)
        #expect(flashed() == nil)
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        pane.runAll()
        await settle(pane)
        #expect(flashed() == nil)
        #expect(log.runs == ["b 1; @ app.public", "a;\nb 1; @ app.public", "a;\nb 1;\nc; @ app.public"])

        // An edit takes the flash away with it.
        pane.run()
        await wait { flashed() != nil }
        editor.insertText("x", replacementRange: NSRange(location: 0, length: 0))
        #expect(flashed() == nil)
        await settle(pane)
        pane.terminate()
    }

    @Test func whereARoutineEndsUnclearlyOnlyASelectionRuns() async throws {
        let pane = pane(["connection": "t"])
        let editor = try #require(pane.keyView as? CodeTextView)
        editor.string = "create procedure p() begin a; end; drop table t"
        editor.setSelectedRange(NSRange(location: 40, length: 0))
        pane.run()
        await settle(pane)
        #expect(log.runs.isEmpty && pane.footer.stringValue.hasPrefix("Nothing ran: where the routine"))
        editor.setSelectedRange(NSRange(location: 0, length: 34))
        pane.run()
        await settle(pane)
        #expect(log.runs == ["create procedure p() begin a; end; @ app.public"])
        pane.terminate()
    }

    @Test func aSchemaThatIsNotThereRunsNothing() async {
        let gone = pane(["connection": "t", "schema": "gone"])
        await run("q", in: gone)
        #expect(log.lines == ["close"])
        let open = pane(["connection": "t"])
        await run("q", in: open)
        open.choose(schema: "gone")
        await settle(open)
        #expect(open.schemaPicker.titleOfSelectedItem == "public")
        open.terminate()
    }

    @Test func aSessionWithSomethingToLoseIsClosedOnlyWhenTheUserSaysSo() async {
        let pane = pane(["connection": "t"])
        var asked = 0
        pane.confirm = { _, _, _ in
            asked += 1
            return false
        }
        await run("q", in: pane)
        log.reason = "in a transaction"
        pane.choose(database: "other")
        await settle(pane)
        pane.choose(connection: "f")
        await settle(pane)
        #expect(asked == 2 && log.lines == ["q @ app.public"])
        #expect(pane.databasePicker.titleOfSelectedItem == "app" && pane.savedConnectionID == "t")
        pane.choose(schema: "sales")
        await settle(pane)
        #expect(asked == 2)
        pane.confirm = { _, _, _ in
            asked += 1
            return true
        }
        pane.choose(database: "other")
        await settle(pane)
        #expect(asked == 3 && pane.databasePicker.titleOfSelectedItem == "other")
        pane.terminate()
    }

    @Test func theAppGoesOnWhileATabAsksAboutItsSession() async {
        let pane = pane(["connection": "t"])
        await run("q", in: pane)
        log.reason = "in a transaction"
        var goesOn = false
        pane.confirm = { [unowned pane] _, _, _ in
            goesOn = mainQueueGoesOn()
            #expect(pane.isBusy)
            return false
        }
        let moves: [@MainActor (QueryPane) -> Void] = [{ $0.choose(database: "other") }, { $0.choose(connection: "f") }]
        for move in moves {
            goesOn = false
            for _ in 0..<20 where !goesOn {
                move(pane)
                await settle(pane)
            }
            #expect(goesOn)
        }
        #expect(pane.databasePicker.titleOfSelectedItem == "app" && pane.savedConnectionID == "t")
        #expect(log.lines == ["q @ app.public"])
        pane.terminate()
    }

    /// Nothing is left to ask about once the Connections panel has closed it.
    @Test func aSessionClosedBeforeTheQuestionIsNotAskedAbout() async {
        let pane = pane(["connection": "t"])
        await run("q", in: pane)
        log.reason = "in a transaction"
        var asked = 0
        pane.confirm = { _, _, _ in
            asked += 1
            return false
        }
        log.isHeld = true
        let before = log.reasonsAsked
        pane.choose(database: "other")
        await wait { log.reasonsAsked > before }
        pane.letGoOfConnection()
        log.isHeld = false
        await settle(pane)
        #expect(asked == 0 && pane.databasePicker.titleOfSelectedItem == "other")
        pane.terminate()
    }

    /// `SET search_path` and `USE` in the SQL move the tab with the session.
    @Test func theBarFollowsWhatTheSQLDid() async {
        let pane = pane(["connection": "t"])
        await run("schema sales", in: pane)
        #expect(pane.schemaPicker.titleOfSelectedItem == "sales" && pane.savedSettings?["schema"] == "sales")
        await run("use other", in: pane)
        #expect(pane.databasePicker.titleOfSelectedItem == "other" && pane.title == "Tree · other")
        #expect(store.isLive("t", database: "other") && !store.isLive("t", database: "app"))
        // On the same session: nothing was closed.
        await run("q", in: pane)
        #expect(log.lines == ["q @ other.sales"])
        pane.terminate()
        #expect(!store.isLive("t"))
    }

    @Test func theDriverSaysWhichMenusThereAre() async {
        let flat = pane(["connection": "f"])
        #expect(!flat.databasePicker.isHidden && flat.schemaPicker.isHidden)
        flat.choose(connection: "t")
        await settle(flat)
        #expect(!flat.schemaPicker.isHidden && flat.title == "Tree")
        await run("q", in: flat)
        #expect(log.runs == ["q @ app.public"])
        flat.terminate()
    }

    /// A new tab offers the saved connections and nothing else.
    @Test func aBlankTabRunsNothingUntilAConnectionIsChosen() async {
        let pane = pane([:])
        #expect(pane.connectionPicker.titleOfSelectedItem == "Choose a connection")
        #expect(pane.connectionPicker.itemArray.filter(\.isEnabled).map(\.title) == ["Tree", "Flat"])
        #expect(pane.databasePicker.isHidden && pane.schemaPicker.isHidden)
        pane.run()
        #expect(!pane.isBusy && log.lines.isEmpty)
        pane.choose(connection: "t")
        await settle(pane)
        #expect(pane.title == "Tree" && pane.savedSettings?["connection"] == "t")
        await run("q", in: pane)
        #expect(log.runs == ["q @ app.public"])
        pane.terminate()
    }

    @Test func aURLTabHasTheMenusOnceConnected() async throws {
        let pane = pane(["url": "tree://host", "driver": "tree"])
        #expect(pane.databasePicker.isHidden && pane.schemaPicker.isHidden)
        #expect(pane.connectionPicker.titleOfSelectedItem == "Choose a connection")
        await run("q", in: pane)
        #expect(!pane.databasePicker.isHidden && pane.schemaPicker.titleOfSelectedItem == "public")
        pane.choose(database: "other")
        await settle(pane)
        await run("q", in: pane)
        #expect(log.runs.last == "q @ other.public")
        #expect(pane.savedSettings?["url"] == "tree://host" && pane.savedSettings?["database"] == "other")
        #expect(pane.settingsForAnotherTab?["database"] == "other")
        pane.terminate()
        #expect(self.pane(["driver": "tree"]).settingsForAnotherTab == nil)
    }

    @Test func aMenuListsWhatTheServerHasButItsOwn() async {
        let pane = pane(["connection": "t"])
        pane.schemaPicker.onOpen?()
        await wait { pane.schemaPicker.itemTitles.contains("sales") }
        #expect(pane.schemaPicker.itemTitles == ["public", "sales"])
        pane.databasePicker.onOpen?()
        await wait { pane.databasePicker.itemTitles == ["app", "other"] }
        #expect(pane.databasePicker.titleOfSelectedItem == "app")
    }

    /// A list that could not be read is not a list of one.
    @Test func aListThatCannotBeReadIsKeptAndSaysWhy() async {
        let pane = pane(["connection": "t"])
        pane.databasePicker.onOpen?()
        await wait { pane.databasePicker.itemTitles == ["app", "other"] }
        log.listingError = DatabaseError(kind: .connection, message: "no answer")
        pane.databasePicker.onOpen?()
        await wait { pane.databasePicker.itemTitles.last == "no answer" }
        #expect(pane.databasePicker.itemTitles.starts(with: ["app", "other"]))
        store.connect("t")
        await wait { store.state("t") == .failed("no answer") }
        let model = MacroEditorModel(id: nil, kind: .query, store: nil, connections: store)
        model.choose(connection: "t")
        await wait { model.places.problem == "no answer" }
        #expect(model.places.databases == nil)
        // Not allowed to list them: the one it is on is still there.
        log.listingError = DatabaseError(kind: .query, message: "denied")
        pane.databasePicker.onOpen?()
        await wait { pane.databasePicker.itemTitles == ["app"] }
        store.connect("t")
        await wait { store.state("t") == .connected(summary: "me@fake/app, Fake", databases: ["app"], current: "app") }
        pane.terminate()
    }

    @Test func aNewQueryTabStartsWhereTheUserIs() throws {
        let app = AppDelegate()
        let controller = TerminalWindowController(app: app)
        defer { controller.window?.close() }
        controller.newTab(directory: nil)
        app.connections.save(SavedConnection(id: "p", name: "P", driver: "postgres", values: ["dbname": "app"]))
        #expect(controller.newQueryTabHere().savedConnectionID == nil)
        controller.newQueryTab(connection: "p", database: "other", schema: "sales")
        let beside = controller.newQueryTabHere()
        #expect(beside.savedConnectionID == "p" && beside.database == "other" && beside.schema == "sales")
        #expect(!beside.isEdited)

        // A blank tab says nowhere: the panel's row does, while it shows.
        controller.newQueryTab()
        controller.connectionsModel.selected = "p"
        if controller.layout.isShowing(TerminalWindowController.connectionsPanel) {
            controller.togglePanel(TerminalWindowController.connectionsPanel)
        }
        #expect(controller.newQueryTabHere().savedConnectionID == nil)
        controller.togglePanel(TerminalWindowController.connectionsPanel)
        #expect(controller.newQueryTabHere().savedConnectionID == "p")
    }

    @Test func inANarrowPaneTheWidestMenuGivesWayFirst() {
        #expect(RowView.widest([170, 60, 220], in: 500) == .greatestFiniteMagnitude)
        #expect(RowView.widest([170, 60, 220], in: 260) == 100)
        #expect(RowView.widest([170, 60, 220], in: 360) == 150)
        #expect(RowView.widest([], in: 0) == .greatestFiniteMagnitude)
    }

    @Test func aPlanLooksWhereTheTabsSessionDoes() async {
        func explain(_ pane: QueryPane) async -> String? {
            log.clear()
            pane.explain()
            await settle(pane)
            return log.runs.last
        }
        let pane = pane(["connection": "t"])
        // The first one connects the tab, and looks where that session does.
        #expect(await explain(pane) == "plan q @ app.public,sales")
        await run("q", in: pane)
        #expect(await explain(pane) == "plan q @ app.public,sales")
        await run("schema sales", in: pane)
        (pane.keyView as? NSTextView)?.string = "q"
        #expect(await explain(pane) == "plan q @ app.sales")
        await run("schema pg_temp_0", in: pane)
        (pane.keyView as? NSTextView)?.string = "q"
        #expect(await explain(pane) == "plan q @ app.sales,public")

        // The session was on the server the connection was for before, and moves.
        let other = self.pane(["connection": "t"])
        await run("q", in: other)
        store.save(SavedConnection(id: "t", name: "Tree", driver: "tree", values: ["db": "other"]))
        #expect(await explain(other) == "plan q @ other.public,sales")
        #expect(other.status.place == "other · me@fake · Fake 1")
        #expect(store.isLive("t", database: "other"))
    }

    @Test func explainConnectsTheTabAsARunDoes() async {
        let pane = pane(["connection": "t"])
        #expect(!store.isLive("t"))
        pane.explain()
        await settle(pane)
        #expect(store.isLive("t", database: "app") && pane.status == QueryStatus(place: "app · me@fake · Fake 1", isConnected: true))
        // The tab's own, and the plan's.
        #expect(log.runs == ["plan q @ app.public,sales"] && log.connections == 2)
        // The next plan and the next run are on the session there is.
        pane.explain()
        await settle(pane)
        #expect(log.connections == 3 && store.live["t"] == ["app": 1])
        await run("begin", in: pane)
        #expect(pane.isInTransaction && store.live["t"] == ["app": 1] && !log.lines.contains("close"))
        pane.letGoOfConnection()
        #expect(!store.isLive("t") && !pane.status.isConnected)
        pane.terminate()
    }

    @Test func aPlanShowsBeforeItsAdvice() async {
        let pane = pane(["connection": "t"])
        (pane.keyView as? NSTextView)?.string = "advised"
        func hasAdvice() -> Bool { pane.planPane.graphView.graph.nodes.contains { $0.advice != nil } }
        log.isHeld = true
        pane.explain()
        await settle(pane)
        #expect(pane.planPane.graphView.graph.nodes.count == 1 && !hasAdvice())
        log.isHeld = false
        await pane.advising?.value
        #expect(hasAdvice())
        // Turned off in Settings, what is being worked out stops, and the next plan has none.
        log.isHeld = true
        pane.explain()
        await settle(pane)
        let unwanted = pane.advising
        pane.apply(Appearance())
        await unwanted?.value
        #expect(unwanted != nil && log.lines.contains("stopped") && !hasAdvice())
        log.isHeld = false
        pane.explain()
        await settle(pane)
        await pane.advising?.value
        #expect(pane.planPane.graphView.graph.nodes.count == 1 && !hasAdvice())
        #expect(log.stillOpen == 1)
        var advises = Appearance()
        advises.databaseAdvisesOnPlans = true
        pane.apply(advises)
        // Closing the tab stops it, and the plan is left as it is.
        log.isHeld = true
        pane.explain()
        await settle(pane)
        let advising = pane.advising
        pane.terminate()
        await advising?.value
        #expect(pane.planPane.graphView.graph.nodes.count == 1 && !hasAdvice())
        log.isHeld = false
    }

    /// A database is dropped once what that gives is done, and nothing may be connected to it then.
    @Test func lettingGoClosesTheConnectionForAdviceToo() async throws {
        let pane = pane(["connection": "t"])
        (pane.keyView as? NSTextView)?.string = "advised"
        log.isHeld = true
        pane.explain()
        await settle(pane)
        #expect(log.stillOpen == 2)
        try await store.dropDatabase("t", named: "app")
        await wait { log.stillOpen == 0 }
        let stopped = try #require(log.lines.firstIndex(of: "stopped")), dropped = try #require(log.lines.firstIndex { $0.lowercased().hasPrefix("drop") })
        #expect(stopped < dropped)
        // A driver waits for the server there, which would hold up the app.
        #expect(log.lines.contains("stopped") && !log.lines.contains("stopped on main"))
        #expect(pane.planPane.graphView.graph.nodes.count == 1)
        log.isHeld = false
        pane.terminate()
    }

    /// The plan still shows then, and its advice has a connection of its own.
    @Test(arguments: [false, true]) func adviceGoesOnWhenTheTabMoves(toAnotherConnection: Bool) async throws {
        let pane = pane(["connection": "t"])
        (pane.keyView as? NSTextView)?.string = "advised"
        func hasAdvice() -> Bool { pane.planPane.graphView.graph.nodes.contains { $0.advice != nil } }
        func move() async {
            if toAnotherConnection { pane.choose(connection: "f") } else { pane.choose(database: "other") }
            await wait { toAnotherConnection ? pane.savedConnectionID == "f" : pane.database == "other" }
            await settle(pane)
        }
        log.isHeld = true
        pane.explain()
        await settle(pane)
        await move()
        // What happens to where it is now does not matter to it.
        if toAnotherConnection { store.disconnect("f") } else { store.closeDatabase("t", "other") }
        log.isHeld = false
        await pane.advising?.value
        #expect(hasAdvice() && !log.lines.contains("stopped"))

        // Dropping the first database stops it, and waits for that.
        pane.choose(connection: "t")
        await settle(pane)
        pane.choose(database: "app")
        await settle(pane)
        log.isHeld = true
        pane.explain()
        await settle(pane)
        await move()
        try await store.dropDatabase("t", named: "app")
        let stopped = try #require(log.lines.firstIndex(of: "stopped")), dropped = try #require(log.lines.firstIndex { $0.lowercased().hasPrefix("drop") })
        #expect(stopped < dropped && !hasAdvice())
        log.isHeld = false
        pane.terminate()
    }

    /// The tab can be pointed elsewhere while its plan still shows.
    @Test func adviceOpensWhereItsPlanWasMade() async throws {
        let app = AppDelegate(connections: store)
        let controller = TerminalWindowController(app: app)
        defer { controller.window?.close() }
        let pane = controller.newQueryTab(connection: "t", database: "app", text: "q")
        pane.explain()
        await settle(pane)
        pane.choose(database: "other")
        await wait { pane.database == "other" }
        #expect(pane.database == "other")
        pane.planPane.onOpenSQL?("create index")
        let opened = try #require(controller.activePane as? QueryPane)
        #expect(opened !== pane && opened.savedConnectionID == "t" && opened.database == "app")
        #expect((opened.keyView as? NSTextView)?.string == "create index")
    }

    /// The rows under the connection, and not only its lamp.
    @Test func explainOpensTheDatabaseInTheConnectionsPanel() async {
        let app = AppDelegate(connections: store)
        let controller = TerminalWindowController(app: app)
        defer { controller.window?.close() }
        let pane = controller.newQueryTab(connection: "t", text: "q")
        func rows() -> [String] { controller.connectionsModel.rows.map(\.id) }
        #expect(!rows().contains("t/app"))
        pane.explain()
        await settle(pane)
        await wait { rows().contains("t/app/public") && controller.connectionsModel.expanded.contains("t/app/public") }
        // Turned off while a plan is made, it stays off.
        log.isConnectingHeld = true
        pane.explain()
        await wait { pane.runSummary?.text.hasPrefix("Planning") == true }
        store.disconnect("t")
        log.isConnectingHeld = false
        await settle(pane)
        #expect(store.state("t") == .disconnected && !rows().contains("t/app"))
    }

    /// Nothing was sent, so what the last run brought is still there.
    @Test(arguments: [false, true]) func aCancelWhileItConnectsKeepsTheRows(explains: Bool) async {
        let pane = pane(["connection": "t"])
        await run("rows", in: pane)
        let card = pane.card
        pane.letGoOfConnection()
        log.isConnectingHeld = true
        if explains { pane.explain() } else { pane.run() }
        await wait { pane.runSummary?.text.hasPrefix("Connecting") == true }
        pane.cancel()
        log.isConnectingHeld = false
        await settle(pane)
        #expect(pane.grid.result?.rows.count == 1 && pane.footer.stringValue == "Canceled.")
        #expect(explains ? pane.card.state == card.state && pane.card.lines == card.lines : pane.card.state == "Canceled")
        pane.terminate()
    }

    /// The card is about the last run, and a plan is none.
    @Test func explainLeavesWhatTheLastRunCameTo() async {
        let pane = pane(["connection": "t"])
        await run("rows", in: pane)
        let card = pane.card
        pane.letGoOfConnection()
        log.isDown = true
        pane.explain()
        await settle(pane)
        #expect(pane.messages.text == "no answer" && pane.card.state == card.state && pane.card.lines == card.lines)
        log.isDown = false
        pane.explain()
        await settle(pane)
        #expect(pane.card.state == card.state && pane.card.lines == card.lines)
        pane.terminate()
    }

    @Test func explainFollowsTheConnectionLine() async throws {
        let pane = pane(["url": "tree://host", "driver": "tree"])
        await run("q", in: pane)
        let field = try #require(Mirror(reflecting: pane).descendant("connectionField") as? NSTextField)
        field.stringValue = "flat://host"
        pane.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        log.clear()
        pane.explain()
        await settle(pane)
        #expect(pane.status.isConnected && log.runs == ["plan q @ app."])
        await waitUntil { log.lines.contains("close") }
        #expect(log.lines.contains("close"))
        pane.terminate()
    }

    /// A run and a plan both move a tab whose connection was edited, and ask first when its session has something to lose.
    @Test(arguments: [false, true], [false, true])
    func aTabAsksBeforeItLeavesItsSessionToFollowItsConnection(explains: Bool, isURL: Bool) async throws {
        let pane = pane(isURL ? ["url": "tree://host", "driver": "tree"] : ["connection": "t"])
        @MainActor final class Asked { var titles: [String] = []; var answer = false }
        let asked = Asked()
        pane.confirm = { title, _, _ in
            asked.titles.append(title)
            return asked.answer
        }
        func start() async {
            log.clear()
            if explains { pane.explain() } else { pane.run() }
            await settle(pane)
        }
        await run("q", in: pane)
        log.reason = "in a transaction"
        // Where it is already, nothing is lost.
        await start()
        #expect(asked.titles.isEmpty && log.runs.count == 1)
        await run("rows", in: pane)
        (pane.keyView as? NSTextView)?.string = "q"

        if isURL {
            let field = try #require(Mirror(reflecting: pane).descendant("connectionField") as? NSTextField)
            field.stringValue = "flat://host"
            pane.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        } else {
            store.save(SavedConnection(id: "t", name: "Tree", driver: "tree", values: ["db": "other"]))
        }
        await start()
        #expect(asked.titles == ["Close this tab's session?"])
        #expect(log.lines.isEmpty && pane.status.isConnected)
        #expect(pane.footer.stringValue == "Canceled." && pane.grid.result?.rows.count == 1)

        asked.answer = true
        await start()
        #expect(asked.titles.count == 2 && log.runs.count == 1 && pane.status.isConnected)
        #expect(log.runs.first?.contains(isURL ? "@ app" : "@ other") == true)
        await wait { log.lines.contains("close") }
        // It has moved, and there is nothing more to ask.
        await start()
        #expect(asked.titles.count == 2 && log.runs.count == 1)
        pane.terminate()
    }

    @Test func aSessionThatDoesNotAnswerDoesNotHoldUpTheMove() async {
        let pane = pane(["connection": "t"])
        var asked = 0
        pane.confirm = { _, _, _ in asked += 1; return false }
        await run("q", in: pane)
        log.reason = "in a transaction"
        log.isHeld = true
        store.save(SavedConnection(id: "t", name: "Tree", driver: "tree", values: ["db": "other"]))
        await run("q", in: pane)
        #expect(asked == 0 && log.runs.last == "q @ other.public")
        log.isHeld = false
        pane.terminate()
    }

    /// Both say the same and leave the tab off.
    @Test func explainThatCannotConnectSaysWhatARunSays() async {
        log.isDown = true
        let ran = pane(["connection": "t"]), explained = pane(["connection": "t"])
        await run("q", in: ran)
        explained.explain()
        await settle(explained)
        #expect(log.connections == 2 && log.runs.isEmpty && !store.isLive("t"))
        #expect(explained.messages.text == "no answer" && explained.messages.text == ran.messages.text)
        #expect(explained.footer.stringValue == ran.footer.stringValue && explained.status == ran.status)
    }

    @Test func cancelWhileExplainConnectsLeavesTheTabOff() async {
        log.isConnectingHeld = true
        let pane = pane(["connection": "t"])
        pane.explain()
        await wait { log.connections == 1 }
        pane.cancel()
        #expect(pane.isBusy)
        log.isConnectingHeld = false
        await settle(pane)
        #expect(log.connections == 1 && log.runs.isEmpty && !store.isLive("t") && !pane.status.isConnected)
        #expect(pane.footer.stringValue.hasPrefix("Canceled"))
        // It works the next time.
        pane.explain()
        await settle(pane)
        #expect(store.isLive("t", database: "app"))
        pane.terminate()
    }

    @Test func aSavedQueryKeepsItsSchema() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let query = SavedQuery(connection: "t", database: "app", name: "orders")
        let prompts = QueryPrompts(
            closing: { _, _ in .cancel }, saveAs: { _, _, _, _ in query }, replace: { _, _ in true }, failed: { _, _ in })
        #expect(pane(["connection": "t", "schema": "sales"]).save(prompts))
        #expect(store.queries.schema(of: query) == "sales")
        // Saved from somewhere else, it keeps the one that means something there.
        #expect(pane(["connection": "f"]).save(prompts))
        #expect(store.queries.schema(of: query) == "sales")
    }

    @Test func aTabSaysWhereItsSessionIs() async {
        let pane = pane(["connection": "t"])
        #expect(pane.status == QueryStatus(place: "Not connected"))
        await run("rows", in: pane)
        #expect(pane.status == QueryStatus(place: "app · me@fake · Fake 1", isConnected: true))
        await run("use other", in: pane)
        #expect(pane.status.place == "other · me@fake · Fake 1")
        await run("gone", in: pane)
        #expect(pane.status == QueryStatus(place: "Not connected"))
        await run("rows", in: pane)
        pane.letGoOfConnection()
        #expect(!pane.status.isConnected && pane.status.place.hasPrefix("Disconnected from the Connections panel"))
    }

    @Test func anOpenTransactionIsSaidUntilItEnds() async {
        let pane = pane(["connection": "t"])
        var marks = 0
        pane.onTitleChange = { marks += 1 }
        await run("begin", in: pane)
        #expect(pane.status.isInTransaction && marks == 1)
        // Neither another run nor one that fails ends it.
        await run("rows", in: pane)
        await run("fail", in: pane)
        #expect(pane.status.isInTransaction && marks == 1)
        await run("commit", in: pane)
        #expect(!pane.status.isInTransaction && marks == 2)
        await run("begin", in: pane)
        await run("gone", in: pane)
        #expect(!pane.isInTransaction)
        await run("begin", in: pane)
        pane.letGoOfConnection()
        #expect(!pane.isInTransaction)
    }

    /// Closing its connection would roll the transaction back.
    @Test func everyWayToCloseAsksAboutAnOpenTransaction() async throws {
        let app = AppDelegate()
        let controller = TerminalWindowController(app: app, docks: [.left: Dock()])
        controller.confirm = { _, _, _ in true }
        defer { controller.window?.close() }
        let window = try #require(controller.window)
        controller.newWorkspace(directory: nil)
        let pane = pane(["connection": "t", "unedited": "true"])
        controller.open(pane)
        let tab = try #require(controller.layout.selected)
        let workspace = try #require(controller.layout.workspace(controller.layout.selectedWorkspace))
        func asksOfTransaction() -> Bool { controller.activeWork.contains(.transaction(tab: pane.title)) }
        await run("begin", in: pane)
        #expect(asksOfTransaction())

        // Its text is asked about after the transaction, if the user goes on.
        controller.queryPrompts.closing = { _, _ in .cancel }
        var asked: [String] = []
        var details: [String] = []
        controller.confirm = { question, detail, _ in
            asked.append(question)
            details.append(detail)
            return false
        }
        controller.closeActivePane()
        controller.tabBar(controller.tabBar, close: tab.id)
        controller.closeSelectedWorkspace()
        #expect(!controller.windowShouldClose(window))
        #expect(asked == ["Close this pane?", "Close this tab?", "Close \(workspace.title)?", "Close this window?"])
        #expect(details.allSatisfy { $0.contains("A transaction is open in “\(pane.title)”.") })
        #expect(controller.activePane === pane && pane.isInTransaction)

        // While a query runs in it, both are said.
        log.isHeld = true
        (pane.keyView as? NSTextView)?.string = "hold"
        pane.run()
        #expect(pane.isBusy && controller.activeWork.filter { $0 == .query || $0 == .transaction(tab: pane.title) }.count == 2)
        controller.closeActivePane()
        #expect(details.last?.hasPrefix("A query is running. A transaction is open in “\(pane.title)”.") == true)
        log.isHeld = false
        await settle(pane)

        // Committed, there is nothing to ask about.
        await run("commit", in: pane)
        #expect(!asksOfTransaction())
        await run("begin", in: pane)
        controller.confirm = { _, _, _ in true }
        controller.queryPrompts.closing = { _, _ in .dontSave }
        controller.closeActivePane()
        #expect(controller.pane(tab.activePane) == nil)
    }

    /// The line under the grid is empty while a run waits, and then has what it came to.
    @Test func onlyTheStatusBarCountsARun() async {
        let pane = pane(["connection": "t"])
        await run("rows", in: pane)
        let (said, height) = (pane.footer.stringValue, pane.footer.fittingSize.height)
        #expect(pane.runSummary == nil && pane.untilNextSummary == nil && !said.isEmpty)
        log.isHeld = true
        (pane.keyView as? NSTextView)?.string = "hold"
        pane.run()
        // Not at once: there may be nothing to run.
        #expect(pane.footer.stringValue == said)
        await wait { pane.footer.stringValue.isEmpty }
        #expect(pane.footer.onClick == nil && pane.footer.fittingSize.height == height)
        await wait { pane.runSummary?.text.hasPrefix("Running · ") == true }
        #expect(pane.runSummary?.kind == .running && pane.runSummary?.text.wholeMatch(of: /Running · [1-9].*s/) != nil)
        #expect(pane.untilNextSummary.map { $0 > 0 && $0 <= 1 } == true)
        #expect(pane.isWaiting && pane.footer.stringValue.isEmpty)
        log.isHeld = false
        await settle(pane)
        #expect(pane.runSummary == nil && !pane.isWaiting)
        #expect(pane.footer.stringValue.hasPrefix("Nothing came back"))
        pane.terminate()
    }

    /// Soon, at first without a time, and not later when what it waits on changes.
    @Test func aWaitIsShownBeforeItsFirstSecond() {
        func text(_ elapsed: Int, _ waited: Int) -> String? {
            QueryPane.summary(of: "Running…", after: .milliseconds(elapsed), waited: .milliseconds(waited))?.text
        }
        #expect(text(199, 199) == nil)
        #expect(text(200, 200) == "Running" && text(0, 900) == "Running" && text(999, 999) == "Running")
        #expect(text(1_000, 1_000) == "Running · 1s" && text(65_000, 70_000) == "Running · 1m 5s")
    }

    @Test func anotherResultPickedDuringARunLeavesTheLineEmpty() async {
        let pane = pane(["connection": "t"])
        await run("both", in: pane)
        func pick(_ index: Int) {
            pane.resultPicker.selectItem(at: index)
            pane.resultPicker.sendAction(pane.resultPicker.action, to: pane.resultPicker.target)
        }
        #expect(pane.resultPicker.numberOfItems == 2)
        log.isHeld = true
        (pane.keyView as? NSTextView)?.string = "hold"
        pane.run()
        await wait { pane.footer.stringValue.isEmpty }
        pick(1)
        #expect(pane.isWaiting && pane.footer.stringValue.isEmpty)
        log.isHeld = false
        await settle(pane)
        #expect(pane.footer.stringValue.hasPrefix("Nothing came back"))
        // With nothing running, the line is about the one picked.
        await run("both", in: pane)
        pick(1)
        #expect(pane.footer.stringValue.contains("2 rows affected"))
        pane.terminate()
    }

    /// The pane itself says nothing of it, and it is still in view.
    @Test func aQueryThatRunsBesideTheActivePaneIsInTheStatusBar() async throws {
        let app = AppDelegate()
        let controller = TerminalWindowController(app: app, docks: [.left: Dock()])
        controller.confirm = { _, _, _ in true }
        defer { controller.window?.close() }
        let query = pane(["connection": "t"]), other = pane(["connection": "f"])
        controller.open(query)
        controller.split(.horizontal)
        #expect(controller.activePane is TerminalPane)
        log.isHeld = true
        (query.keyView as? NSTextView)?.string = "hold"
        query.run()
        // Counted by the bar's own clock.
        await wait { controller.statusBar.shownCommand?.hasPrefix("Running · ") == true }
        #expect(controller.statusBar.shownQuery == nil)
        // Not from another tab.
        controller.open(other)
        #expect(controller.statusBar.shownCommand == nil && !controller.isCounting)
        log.isHeld = false
        await settle(query)
    }

    @Test func theLineSaysTheErrorAfterAWait() async {
        let pane = pane(["connection": "t", "schema": "sales"])
        await run("rows", in: pane)
        log.isHeld = true
        (pane.keyView as? NSTextView)?.string = "orders"
        pane.run()
        await wait { pane.footer.stringValue.isEmpty }
        log.isHeld = false
        await settle(pane)
        #expect(pane.footer.stringValue.hasPrefix("no orders"))
        pane.terminate()
    }

    /// From the key press the tab is busy, and what runs is the text as it was.
    @Test func aTabIsBusyWhileItsTextIsRead() async throws {
        let pane = pane(["connection": "t"])
        let editor = try #require(pane.keyView as? CodeTextView)
        editor.string = "a"
        pane.run()
        #expect(pane.isBusy && pane.isWaiting)
        editor.string = "b"
        pane.run()
        pane.explain()
        await settle(pane)
        #expect(log.runs == ["a @ app.public"])
        // No flash of a statement that is not there anymore.
        #expect(editor.flashing == nil)
        pane.terminate()
    }

    @Test func cancelWhileTheTextIsReadSendsNothing() async {
        let pane = pane(["connection": "t"])
        for start in [pane.run, pane.runAll, pane.explain] {
            start()
            #expect(pane.isBusy)
            pane.cancel()
            #expect(!pane.isBusy && !pane.isWaiting && pane.footer.stringValue == "Canceled.")
        }
        #expect(log.connections == 0)
        // The next run is its own: what was canceled does not end it or send anything.
        await run("b", in: pane)
        // Its connection, and maybe by now the one that reads the names to complete from.
        #expect(log.runs == ["b @ app.public"] && (1...2).contains(log.connections))
        // Turned off in the Connections panel.
        pane.run()
        pane.letGoOfConnection()
        #expect(!pane.isBusy && !pane.status.isConnected)
        await run("c", in: pane)
        #expect(log.runs == ["b @ app.public", "c @ app.public"])
        pane.terminate()
    }

    @Test func aTabClosedWhileItsTextIsReadSendsNothing() async {
        let pane = pane(["connection": "t"])
        pane.run()
        pane.terminate()
        #expect(!pane.isBusy)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(log.lines.isEmpty && log.connections == 0)
    }

    /// With nothing to run, the line goes on saying what it did.
    @Test func aTabWithNothingToRunKeepsItsLine() async {
        let pane = pane(["connection": "t"])
        await run("rows", in: pane)
        let said = pane.footer.stringValue
        await run("  ", in: pane)
        #expect(pane.footer.stringValue == said)
        pane.terminate()
    }

    @Test func aWindowThatClosesDuringARunStopsCounting() async {
        let app = AppDelegate()
        let controller = TerminalWindowController(app: app, docks: [.left: Dock()])
        controller.confirm = { _, _, _ in true }
        let pane = pane(["connection": "t"])
        controller.open(pane)
        await run("begin", in: pane)
        log.isHeld = true
        (pane.keyView as? NSTextView)?.string = "hold"
        pane.run()
        await wait { pane.runSummary?.text.hasPrefix("Running") == true }
        #expect(controller.isCounting)
        controller.window?.close()
        #expect(!controller.isCounting)
        log.isHeld = false
        await settle(pane)
        #expect(!controller.isCounting)
    }

    @Test func theStatusBarFollowsThePaneWithTheKeyboard() async throws {
        let app = AppDelegate()
        let controller = TerminalWindowController(app: app, docks: [.left: Dock()])
        controller.confirm = { _, _, _ in true }
        defer { controller.window?.close() }
        let bar = controller.statusBar
        let first = pane(["connection": "t"]), second = pane(["connection": "f"])
        controller.open(first)
        let firstID = try #require(controller.layout.selected?.activePane)
        #expect(bar.shownQuery?.place == "Not connected" && bar.shownPath == nil)
        await run("begin", in: first)
        #expect(bar.shownQuery == first.status && bar.shownQuery?.isInTransaction == true)

        // A terminal beside it has the bar as ever, and the tab keeps the mark.
        controller.split(.horizontal)
        #expect(controller.activePane is TerminalPane && bar.shownQuery == nil)
        func marks() -> [Bool] { controller.workspacesModel.items.flatMap(\.tabs).map(\.hasTransaction) }
        #expect(marks() == [true])
        controller.show(firstID)
        #expect(bar.shownQuery == first.status)

        // What a query out of view does is not in the bar.
        controller.open(second)
        #expect(bar.shownQuery?.place == "Not connected" && marks() == [true, false])
        await run("commit", in: first)
        #expect(bar.shownQuery?.place == "Not connected" && marks() == [false, false])
        log.isHeld = true
        (first.keyView as? NSTextView)?.string = "hold"
        first.run()
        await wait { first.runSummary?.text.hasPrefix("Running") == true }
        #expect(bar.shownCommand == nil)
        controller.show(firstID)
        #expect(bar.shownCommand?.hasPrefix("Running") == true)
        // The bar's own clock adds the time.
        await wait { bar.shownCommand?.hasPrefix("Running · ") == true }
        #expect(bar.shownCommand?.hasPrefix("Running · ") == true)
        log.isHeld = false
        await settle(first)
        #expect(bar.shownCommand == nil)
    }

    @Test func theSelectedRowSaysWhereANewQueryGoes() async {
        let model = ConnectionsPanelModel(store: store)
        func place(_ path: String?) -> [String?]? {
            model.selected = path
            return model.selectedPlace.map { [$0.connection, $0.database, $0.schema] }
        }
        for (id, database) in [("t", "app"), ("f", "app")] {
            store.connect(id)
            await wait { if case .connected = store.state(id) { true } else { false } }
            store.loadCatalog(id, database: database)
            await wait { if case .loaded? = store.catalog(id, database: database) { true } else { false } }
        }
        #expect(place(nil) == nil && place("nobody") == nil)
        #expect(place("t") == ["t", nil, nil])
        #expect(place("t/app") == ["t", "app", nil])
        #expect(place("t/app/sales") == ["t", "app", "sales"])
        #expect(place("t/app/sales/Tables/orders") == ["t", "app", "sales"])
        #expect(place("t/app//Queries/sales") == ["t", "app", nil])
        #expect(place("f/app/Tables/orders") == ["f", "app", nil])
    }

    // MARK: A database or schema that is gone

    /// A tab as it comes back after a restart.
    private func restored(_ settings: [String: String]) -> QueryPane {
        QueryPane(
            settings: settings.merging(["text": "q"]) { $0 + $1 }, appearance: Appearance(), connections: store, checksPlace: true)
    }

    @Test func aTabThatComesBackSaysItsDatabaseIsGone() async {
        log.gone = ["other"]
        let pane = restored(["connection": "t", "database": "other", "schema": "sales"])
        #expect(log.connections == 0 && !pane.isPlaceMissing)
        // Never laid out, as at launch.
        pane.viewDidAttach()
        await wait { pane.isPlaceMissing }
        #expect(pane.databasePicker.itemTitles == ["other (not available)", "app"])
        #expect(pane.databasePicker.titleOfSelectedItem == "other (not available)" && pane.databasePicker.itemArray.first?.isEnabled == false)
        #expect(!pane.schemaPicker.isEnabled && pane.databasePicker.isEnabled)
        #expect(pane.footer.stringValue == "There is no database “other” here that you may use. Choose another one above.")
        // It stays where it was saved, and a run goes nowhere else.
        #expect(pane.savedSettings?["database"] == "other" && pane.savedSettings?["schema"] == "sales")
        await run("q", in: pane)
        await wait { !pane.isCheckingPlace }
        #expect(log.runs.isEmpty && pane.isPlaceMissing && !pane.schemaPicker.isEnabled)

        pane.choose(database: "app")
        await settle(pane)
        #expect(!pane.isPlaceMissing && pane.schemaPicker.isEnabled && pane.footer.stringValue.hasPrefix("⌘↩"))
        await wait { pane.databasePicker.itemTitles.contains("app") && pane.schemaPicker.titleOfSelectedItem == "public" }
        await run("q", in: pane)
        #expect(log.runs == ["q @ app.public"])
        pane.terminate()
    }

    @Test func aTabThatComesBackSaysItsSchemaIsGone() async {
        log.gone = ["sales"]
        let pane = restored(["connection": "t", "schema": "sales"])
        pane.viewDidAttach()
        await wait { pane.isPlaceMissing }
        #expect(pane.schemaPicker.itemTitles == ["sales (not available)", "public"] && pane.schemaPicker.isEnabled)
        #expect(pane.footer.stringValue == "There is no schema “sales” here that you may use. Choose another one above.")
        pane.choose(schema: "public")
        await settle(pane)
        #expect(!pane.isPlaceMissing && pane.schemaPicker.itemTitles == ["public"])
        await run("q", in: pane)
        #expect(log.runs == ["q @ app.public"])
        pane.terminate()
    }

    /// One that was made again is there like any other.
    @Test func aDatabaseThatIsBackIsNoLongerMissing() async {
        log.gone = ["other"]
        let pane = restored(["connection": "t", "database": "other"])
        pane.viewDidAttach()
        await wait { pane.isPlaceMissing }
        log.gone = []
        pane.databasePicker.onOpen?()
        await wait { !pane.isPlaceMissing }
        #expect(pane.databasePicker.itemTitles == ["app", "other"] && pane.databasePicker.titleOfSelectedItem == "other")
        #expect(pane.schemaPicker.isEnabled)
    }

    /// It may have been made again elsewhere, as in the Connections panel.
    @Test func aMarkedTabLooksAgainWhenItShows() async {
        log.gone = ["other"]
        let pane = restored(["connection": "t", "database": "other", "schema": "sales"])
        pane.viewDidAttach()
        await wait { pane.isPlaceMissing }
        log.gone = ["sales"]
        pane.viewDidAttach()
        await wait { !pane.isCheckingPlace }
        // The database is back without its schema.
        #expect(pane.databasePicker.titleOfSelectedItem == "other" && pane.schemaPicker.itemTitles == ["sales (not available)", "public"])
        log.gone = []
        pane.viewDidAttach()
        await wait { !pane.isPlaceMissing }
        #expect(pane.schemaPicker.titleOfSelectedItem == "sales" && pane.footer.stringValue.hasPrefix("⌘↩"))
    }

    /// A look that failed is not made again by itself: it would ask for the
    /// password each time, or have a wrong one refused until the login is locked.
    @Test func aLookThatFailedWaitsForAnotherConnection() async {
        let pane = restored(["connection": "t", "database": "other", "schema": "sales"])
        let hint = pane.footer.stringValue
        log.isDown = true
        pane.viewDidAttach()
        await wait { !pane.isCheckingPlace }
        for _ in 0..<3 { pane.viewDidAttach() }
        #expect(!pane.isCheckingPlace && log.connections == 1 && !pane.isPlaceMissing && pane.footer.stringValue == hint)
        // A run that is refused in the same way is no reason, either.
        await run("q", in: pane)
        #expect(!pane.isCheckingPlace && log.connections == 2)
        // The connection is corrected.
        log.isDown = false
        store.save(SavedConnection(id: "t", name: "Tree", driver: "tree", values: ["db": "app", "host": "right"]))
        pane.viewDidAttach()
        await wait { pane.schemaPicker.itemTitles == ["public", "sales"] }
        #expect(log.connections == 3)
        pane.viewDidAttach()
        #expect(!pane.isCheckingPlace)
    }

    /// Refused, and the list is not to be had.
    @Test func withoutTheServersListNothingIsMarked() async {
        log.gone = ["other"]
        log.listingError = DatabaseError(kind: .query, message: "denied")
        let pane = restored(["connection": "t", "database": "other"])
        pane.viewDidAttach()
        await wait { !pane.isCheckingPlace }
        #expect(!pane.isPlaceMissing && log.opens == ["other", "app"])
    }

    @Test func anAnswerFromBeforeTheConnectionWasEditedIsDropped() async {
        log.gone = ["other"]
        let pane = restored(["connection": "t", "database": "other"])
        pane.viewDidAttach()
        store.save(SavedConnection(id: "t", name: "Tree", driver: "tree", values: ["db": "app", "host": "right"]))
        await wait { !pane.isCheckingPlace }
        #expect(!pane.isPlaceMissing)
        pane.viewDidAttach()
        await wait { pane.isPlaceMissing }
    }

    /// The login may be allowed only one connection.
    @Test func aRunTakesThePlaceOfALook() async {
        // Without a catalog, no names are read after the run.
        store.save(SavedConnection(id: "b", name: "Bare", driver: "bare", values: ["db": "app"]))
        let pane = restored(["connection": "b", "database": "other"])
        pane.viewDidAttach()
        #expect(pane.isCheckingPlace)
        await run("q", in: pane)
        #expect(log.opens == ["other"] && log.runs == ["q @ other.public"] && !pane.isCheckingPlace)
        pane.terminate()
    }

    /// With nothing to send, the look it stopped is made after all.
    @Test func aRunOfNothingLeavesTheLookToBeMade() async {
        log.gone = ["other"]
        let pane = restored(["connection": "t", "database": "other"])
        (pane.keyView as? NSTextView)?.string = ""
        pane.viewDidAttach()
        pane.run()
        await settle(pane)
        await wait { pane.isPlaceMissing }
        #expect(log.runs.isEmpty && !pane.footer.stringValue.contains("Canceled"))
        pane.terminate()
    }

    /// A run that finds the database gone says so in the bar, too.
    @Test func aRunThatIsRefusedTheDatabaseHasTheTabLook() async {
        log.gone = ["other"]
        let pane = restored(["connection": "t", "database": "other"])
        pane.viewDidAttach()
        await run("q", in: pane)
        await wait { pane.isPlaceMissing }
        #expect(log.opens == ["other", "other", "app"] && log.runs.isEmpty)
    }

    /// To connect to a paused Azure database wakes it.
    @Test func aDatabaseTheServerListsIsNotConnectedTo() async {
        let store = ConnectionStore(
            registry: DriverRegistry([
                FakeServer(id: "own", capabilities: DriverCapabilities(canSetSchema: false), log: log, serverDatabase: "master")
            ]), secrets: NoSecrets(), fileURL: folder.appendingPathComponent("own.json"))
        store.save(SavedConnection(id: "o", name: "Own", driver: "own", values: ["db": "app"]))
        func look(at database: String) async -> QueryPane {
            let pane = QueryPane(
                settings: ["connection": "o", "database": database], appearance: Appearance(), connections: store, checksPlace: true)
            pane.viewDidAttach()
            await wait { !pane.isCheckingPlace }
            return pane
        }
        #expect(await !look(at: "other").isPlaceMissing)
        #expect(log.opens == ["master"])
        // The list can leave out one that is there.
        #expect(await !look(at: "hidden").isPlaceMissing)
        #expect(log.opens == ["master", "master", "hidden"])
        log.gone = ["other"]
        #expect(await look(at: "other").isPlaceMissing)
    }

    /// The answer is about where the tab was.
    @Test func aTabThatMovedMeanwhileIsNotMarked() async {
        log.gone = ["other"]
        let pane = restored(["connection": "t", "database": "other"])
        pane.viewDidAttach()
        pane.choose(database: "app")
        await settle(pane)
        await wait { pane.schemaPicker.titleOfSelectedItem == "public" }
        try? await Task.sleep(for: .milliseconds(50))
        #expect(!pane.isPlaceMissing && pane.databasePicker.titleOfSelectedItem == "app")
    }

    @Test func onlyATabFromBeforeIsChecked() async {
        let new = pane(["connection": "t", "database": "other"])
        new.viewDidAttach()
        let nowhere = restored(["connection": "t"])
        nowhere.viewDidAttach()
        #expect(!new.isCheckingPlace && !nowhere.isCheckingPlace && log.connections == 0)
    }

    /// The tab the app starts on is looked at without a click, and the others wait for theirs.
    @Test func atLaunchOnlyTheTabThatShowsIsChecked() throws {
        let app = AppDelegate()
        // Nothing listens there.
        app.connections.save(
            SavedConnection(id: "p", name: "P", driver: "postgres", values: ["host": "127.0.0.1", "port": "1", "dbname": "app"]))
        let (shown, behind) = (PaneID(), PaneID())
        var layout = WindowLayout()
        layout.insert(Tab(pane: behind))
        layout.insert(Tab(pane: shown))
        let controller = TerminalWindowController(app: app)
        defer { controller.window?.close() }
        let settings = ["connection": "p", "database": "other", "text": "q"]
        #expect(controller.restore(
            SavedState.Window(
                frame: .init(x: 0, y: 0, width: 800, height: 600), layout: layout,
                panes: [shown, behind].map { SavedState.Pane(id: $0, directory: nil, kind: QueryPane.kind, settings: settings) })))
        let first = try #require(controller.panes[shown] as? QueryPane)
        let second = try #require(controller.panes[behind] as? QueryPane)
        #expect(first.isCheckingPlace && !second.isCheckingPlace)
        controller.selectTab(offset: 1)
        #expect(second.isCheckingPlace)
    }
}
