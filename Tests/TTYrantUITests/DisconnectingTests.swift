import AppKit
import DatabaseDriver
import Foundation
import os
import Testing
import TTYrantKit
@testable import TTYrantUI

private final class NoSecrets: SecretStore {
    func secret(_ account: String) -> String? { nil }
    func setSecret(_ value: String?, for account: String) {}
}

/// A server with the databases `app` and `other`. `begin` opens a
/// transaction, and `wait` runs until it is canceled.
private struct FakeServer: DatabaseDriver {
    struct State {
        var catalogReads = 0
        var isDown = false
        /// How many times it was connected to.
        var connects = 0
        /// Holds each connect until it is canceled, as a database that wakes does. `true` lets it in all the same.
        var holds: Bool?
        /// Holds what a new session asks first, in the same way.
        var holdsSchema = false
        var isAskedForSchema = false
        var canceledConnects = 0
        var closes = 0
    }
    let state = OSAllocatedUnfairLock(initialState: State())
    let id = "fake"
    let name = "Fake"
    let dialect = SQLDialect(keywords: ["select", "from"])
    let connectionFields = [ConnectionField(id: "host", label: "Host"), ConnectionField(id: "db", label: "Database")]
    let databaseField: String? = "db"
    let capabilities = DriverCapabilities(canDesignTables: true)

    func script(for draft: TableDraft) throws -> TableScript { TableScript(statements: ["one"], isAtomic: true) }

    func connect(_ settings: ConnectionSettings) async throws -> any DatabaseConnection {
        state.withLock { $0.connects += 1 }
        if state.withLock({ $0.isDown }) { throw DatabaseError(kind: .connection, message: "down") }
        if let letsIn = state.withLock({ $0.holds }) {
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(2)) }
            state.withLock { $0.canceledConnects += 1 }
            if !letsIn { throw CancellationError() }
        }
        return Connection(database: settings["db"] ?? "app", server: self)
    }

    actor Connection: DatabaseConnection {
        nonisolated let summary = "Fake"
        nonisolated let database: String?
        let server: FakeServer
        var isOpen = false
        nonisolated let isCanceled = OSAllocatedUnfairLock(initialState: false)

        init(database: String, server: FakeServer) {
            self.database = database
            self.server = server
        }
        func run(_ sql: String, rowLimit: Int) async throws -> [QueryResult] {
            if sql == "begin" { isOpen = true }
            while sql == "wait", !isCanceled.withLock({ $0 }) { try? await Task.sleep(for: .milliseconds(2)) }
            return []
        }
        nonisolated func cancel() { isCanceled.withLock { $0 = true } }
        func reasonToStayOpen() async -> String? { isOpen ? "in a transaction" : nil }
        func databases() async throws -> [String] { ["app", "other"] }
        func currentSchema() async -> String? {
            server.state.withLock { $0.isAskedForSchema = true }
            while server.state.withLock({ $0.holdsSchema }), !Task.isCancelled { try? await Task.sleep(for: .milliseconds(2)) }
            return "public"
        }
        func catalog() async throws -> [CatalogNode] {
            server.state.withLock { $0.catalogReads += 1 }
            return [CatalogNode(name: "public", kind: "schema", children: [CatalogNode(name: "orders", kind: "table")])]
        }
        func describe(_ table: CatalogObject) async throws -> TableDescription { TableDescription(columns: []) }
        func ddl(for object: CatalogObject) async throws -> String { "select * from \(object.name)" }
        func close() async { server.state.withLock { $0.closes += 1 } }
    }
}

@MainActor
@Suite struct DisconnectingTests {
    /// What was asked, and the answers.
    @MainActor private final class Answers {
        var closing: [QueryPrompts.Closing] = []
        var confirms = true
        var discards = true
        var asked: [String] = []
    }

    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let server = FakeServer()
    private let store: ConnectionStore
    private let app: AppDelegate
    private let answers = Answers()

    init() {
        store = ConnectionStore(
            registry: DriverRegistry([server]), secrets: NoSecrets(), fileURL: folder.appendingPathComponent("connections.json"))
        store.save(SavedConnection(id: "s", name: "Local", driver: "fake", values: ["db": "app"]))
        store.save(SavedConnection(id: "t", name: "Else", driver: "fake", values: ["db": "app"]))
        let trash = folder.appendingPathComponent("trash", isDirectory: true)
        store.queries.moveToTrash = { url in
            try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: url, to: trash.appendingPathComponent(url.lastPathComponent))
        }
        app = AppDelegate(connections: store)
    }

    /// A window with a terminal tab.
    private func window(withTerminal: Bool = true) -> TerminalWindowController {
        let window = TerminalWindowController(app: app)
        let answers = answers
        window.queryPrompts = QueryPrompts(
            closing: { title, _ in
                answers.asked.append("save \(title)")
                return answers.closing.isEmpty ? .cancel : answers.closing.removeFirst()
            },
            saveAs: { _, _, _, _ in nil },
            discardDesign: { name in
                answers.asked.append("discard \(name)")
                return answers.discards
            },
            replace: { _, _ in false }, failed: { title, _ in answers.asked.append("failed \(title)") })
        window.confirm = { question, detail, _ in
            answers.asked.append("\(question) \(detail)")
            return answers.confirms
        }
        if withTerminal { window.newTab(directory: nil) }
        return window
    }

    private func finish(_ windows: TerminalWindowController...) {
        windows.forEach { $0.window?.close() }
        try? FileManager.default.removeItem(at: folder)
    }

    private func type(_ text: String, in pane: QueryPane) {
        (pane.keyView as? NSTextView)?.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    private func wait(_ location: SourceLocation = #_sourceLocation, for condition: () -> Bool) async {
        await waitUntil(condition)
        #expect(condition(), sourceLocation: location)
    }

    private func run(_ sql: String, in pane: QueryPane, waits: Bool = true) async {
        (pane.keyView as? NSTextView)?.string = sql
        pane.run()
        if waits { await wait { !pane.isBusy } }
    }

    private func queries(_ window: TerminalWindowController) -> [QueryPane] {
        window.layout.panes.compactMap { window.pane($0) as? QueryPane }
    }

    private func turnOn(_ database: String) async {
        if store.state("s") == .disconnected { store.connect("s") }
        await wait { if case .connected = store.state("s") { true } else { false } }
        store.loadCatalog("s", database: database)
        await wait { if case .loaded = store.catalog("s", database: database) { true } else { false } }
    }

    /// By the tab's Cancel or by the panel, also when the server lets it in at that moment.
    @Test(arguments: [false, true], [false, true]) func aTabThatConnectsCanBeStopped(byPanel: Bool, letsIn: Bool) async {
        server.state.withLock { $0.holds = letsIn }
        let window = window()
        let pane = window.newQueryTab(connection: "s", text: "select 1")
        await run("select 1", in: pane, waits: false)
        await wait { server.state.withLock { $0.connects } == 1 }
        if byPanel { store.disconnect("s") } else { pane.cancel() }
        await wait { !pane.isBusy }
        #expect(server.state.withLock { ($0.canceledConnects, $0.closes) } == (1, letsIn ? 1 : 0))
        #expect(pane.card.state == "Canceled" && pane.card.lines == ["Canceled."], "\(pane.card)")
        #expect(pane.connectedDatabase == nil)
        finish(window)
    }

    @Test(arguments: [false, true]) func aTabThatReadsItsSchemaCanBeStopped(byPanel: Bool) async {
        server.state.withLock { $0.holdsSchema = true }
        let window = window()
        let pane = window.newQueryTab(connection: "s", text: "select 1")
        await run("select 1", in: pane, waits: false)
        await wait { server.state.withLock { $0.isAskedForSchema } }
        if byPanel { store.disconnect("s") } else { pane.cancel() }
        await wait { !pane.isBusy }
        #expect(server.state.withLock { $0.closes } == 1 && pane.connectedDatabase == nil)
        #expect(pane.card.state == "Canceled" && pane.card.lines == ["Canceled."], "\(pane.card)")
        finish(window)
    }

    @Test func thePanelStopsConnectingWhenItIsTurnedOff() async {
        server.state.withLock { $0.holds = false }
        store.connect("s")
        await wait { server.state.withLock { $0.connects } == 1 }
        store.disconnect("s")
        await wait { server.state.withLock { $0.canceledConnects } == 1 }
        #expect(store.state("s") == .disconnected)
        finish()
    }

    @Test func aDatabaseTakesItsTabsAndNoOthers() async {
        await turnOn("app")
        await turnOn("other")
        let window = window()
        // Never run, on the connection's own database and on it by name.
        window.newQueryTab(connection: "s", text: "select 1")
        window.newQueryTab(connection: "s", database: "app")
        let other = window.newQueryTab(connection: "s", database: "other")
        let elsewhere = window.newQueryTab(connection: "t", database: "app")
        let nowhere = window.newQueryTab()

        await window.disconnect("s", database: "app")
        #expect(queries(window).map(ObjectIdentifier.init) == [other, elsewhere, nowhere].map(ObjectIdentifier.init))
        #expect(store.catalog("s", database: "app") == nil && store.catalog("s", database: "other") != nil)
        // Nothing of the user's was in them.
        #expect(answers.asked.isEmpty)

        await window.disconnect("s", database: nil)
        #expect(queries(window).map(ObjectIdentifier.init) == [elsewhere, nowhere].map(ObjectIdentifier.init))
        #expect(store.state("s") == .disconnected)
        finish(window)
    }

    @Test func oneCancelKeepsEveryTabAndTheDatabase() async {
        await turnOn("app")
        let window = window()
        window.newQueryTab(connection: "s")
        let first = window.newQueryTab(connection: "s")
        let second = window.newQueryTab(connection: "s")
        type("a", in: first)
        type("b", in: second)
        window.selectTab(offset: 1)

        answers.closing = [.dontSave, .cancel]
        await window.disconnect("s", database: nil)
        #expect(answers.asked.count == 2)
        #expect(queries(window).count == 3)
        #expect(store.catalog("s", database: "app") != nil)
        // The one asked about is in view.
        #expect(window.activePane === second)

        answers.closing = [.dontSave, .dontSave]
        await window.disconnect("s", database: nil)
        #expect(queries(window).isEmpty)
        #expect(store.state("s") == .disconnected)
        finish(window)
    }

    @Test func everyWindowsTabsAreAskedAboutBeforeAnyCloses() async {
        let one = window(), two = window()
        one.newQueryTab(connection: "s")
        let edited = two.newQueryTab(connection: "s")
        type("a", in: edited)
        let closing = Disconnecting(windows: [one, two], connection: "s", database: nil, name: "Local")
        #expect(await !closing.closeTabs())
        #expect(queries(one).count == 1 && queries(two).count == 1)
        answers.closing = [.dontSave]
        #expect(await closing.closeTabs())
        #expect(queries(one).isEmpty && queries(two).isEmpty)
        finish(one, two)
    }

    @Test func whatASessionWouldLoseIsAskedAboutOnce() async {
        let window = window()
        let open = window.newQueryTab(connection: "s")
        let busy = window.newQueryTab(connection: "s")
        await run("begin", in: open)
        await run("wait", in: busy, waits: false)
        await wait { busy.isBusy }

        answers.confirms = false
        await window.disconnect("s", database: nil)
        #expect(answers.asked == [
            "Disconnect “Local”? “Local” is in a transaction.\n“Local” is running a query.\nClosing its tabs ends that."
        ])
        #expect(queries(window).count == 2 && busy.isBusy)

        answers.confirms = true
        answers.closing = [.dontSave, .dontSave]
        await window.disconnect("s", database: nil)
        #expect(queries(window).isEmpty)
        finish(window)
    }

    private func designs(_ window: TerminalWindowController) -> [TableDesignPane] {
        window.layout.panes.compactMap { window.pane($0) as? TableDesignPane }
    }

    /// A designer tab for a table still to be made.
    private func design(
        _ name: String? = nil, on connection: String = "s", database: String? = "app", in window: TerminalWindowController
    ) throws -> TableDesignPane {
        window.openDesign(TablePlace(connection: connection, database: database, schema: "public"))
        let pane = try #require(window.activePane as? TableDesignPane)
        if let name { pane.model.edit { $0.table.name = name } }
        return pane
    }

    @Test func aDatabaseTakesItsDesignerTabsAndNoOthers() async throws {
        await turnOn("app")
        let window = window()
        _ = try design(in: window)
        // In the connection's own database, without its name.
        _ = try design(database: nil, in: window)
        let other = try design(database: "other", in: window)
        let elsewhere = try design(on: "t", in: window)

        await window.disconnect("s", database: "app")
        #expect(designs(window).map(ObjectIdentifier.init) == [other, elsewhere].map(ObjectIdentifier.init))
        await window.disconnect("s", database: nil)
        #expect(designs(window).map(ObjectIdentifier.init) == [elsewhere].map(ObjectIdentifier.init))
        // Nothing was edited in them.
        #expect(answers.asked.isEmpty)
        finish(window)
    }

    @Test func keepingADesignKeepsEveryTabAndTheConnection() async throws {
        await turnOn("app")
        let window = window()
        window.newQueryTab(connection: "s")
        _ = try design("fresh", in: window)

        answers.discards = false
        await window.disconnect("s", database: nil)
        #expect(answers.asked == ["discard fresh"])
        await window.removeConnection("s")
        #expect(answers.asked.last == "discard fresh")
        #expect(queries(window).count == 1 && designs(window).count == 1)
        #expect(store.saved.connection("s") != nil && store.catalog("s", database: "app") != nil)

        answers.discards = true
        await window.removeConnection("s")
        #expect(queries(window).isEmpty && designs(window).isEmpty)
        #expect(store.saved.connection("s") == nil)
        finish(window)
    }

    @Test func aDesignUnderReviewStopsTheDisconnect() async throws {
        await turnOn("app")
        let window = window()
        let pane = try design("fresh", in: window)
        pane.model.edit { design in
            let column = design.addColumn()
            design[column]?.name = "id"
            design[column]?.type = "int"
        }
        var review: TableDesignReview?
        let show = pane.model.onReview
        pane.model.onReview = { review = $0; show($0) }
        pane.model.review()

        await window.disconnect("s", database: nil)
        #expect(answers.asked == ["failed The changes to “fresh” are being reviewed."])
        #expect(designs(window).count == 1 && store.catalog("s", database: "app") != nil)

        try #require(review).cancel()
        await window.disconnect("s", database: nil)
        #expect(answers.asked.last == "discard fresh" && designs(window).isEmpty)
        finish(window)
    }

    @Test func aDDLTabIsReadOnlyAndOnNoConnection() async throws {
        await turnOn("app")
        let window = window()
        window.openDDL("s", database: "app", of: CatalogObject(kind: .table, schema: "public", name: "orders"))
        await wait { window.activePane is DDLPane }
        let pane = try #require(window.activePane as? DDLPane)
        let text = try #require(pane.keyView as? CodeTextView)
        #expect(pane.title == "orders · DDL" && text.string == "select * from orders")
        #expect(!text.isEditable && text.isSelectable)
        // Colored as the driver's SQL.
        let keyword = text.drawn(.foregroundColor, at: 0) as? NSColor
        #expect(keyword == text.colors?.keyword)
        text.insertText("x", replacementRange: NSRange(location: NSNotFound, length: 0))
        text.setSelectedRange(NSRange(location: 6, length: 0))
        text.deleteBackward(nil)
        text.deleteWordBackward(nil)
        text.complete(nil)
        #expect(text.string == "select * from orders" && !text.completions.isOpen)

        // Neither has anything to do with it.
        await window.disconnect("s", database: nil)
        await window.removeConnection("s")
        #expect(window.activePane === pane && answers.asked.count == 1)

        let saved = try #require(pane.savedSettings)
        let again = try #require(DDLPane(settings: saved, connections: store, appearance: Appearance()))
        #expect(again.title == pane.title && again.savedSettings == saved)
        #expect(DDLPane(settings: [:], connections: store, appearance: Appearance()) == nil)

        window.closeActivePane()
        window.reopen(try #require(app.closedTabs.tabs.last))
        #expect((window.activePane as? DDLPane)?.savedSettings == saved)
        finish(window)
    }

    @Test func aTerminalBesideAQueryStays() async throws {
        let window = window(withTerminal: false)
        window.newQueryTab(connection: "s")
        window.split(.horizontal)
        let terminal = try #require(window.activePane as? TerminalPane)
        await window.disconnect("s", database: nil)
        #expect(queries(window).isEmpty)
        #expect(window.layout.panes.count == 1 && window.activePane === terminal)
        finish(window)
    }

    @Test func aClosedTabCanBeReopened() async throws {
        let window = window()
        type("select 7", in: window.newQueryTab(connection: "s"))
        answers.closing = [.dontSave]
        await window.disconnect("s", database: nil)
        #expect(queries(window).isEmpty)
        window.reopen(try #require(app.closedTabs.tabs.last))
        let pane = try #require(queries(window).first)
        #expect(pane.savedSettings?["text"] == "select 7" && pane.savedConnectionID == "s")
        finish(window)
    }

    @Test func theWindowStaysWhenItsLastTabGoes() async {
        let window = window(withTerminal: false)
        window.newQueryTab(connection: "s")
        await window.disconnect("s", database: nil)
        #expect(window.layout.allTabs.count == 1)
        #expect(window.activePane is TerminalPane)
        finish(window)
    }

    @Test func removingAConnectionMovesItsQueriesToTheTrash() async throws {
        let orders = SavedQuery(connection: "s", database: "app", name: "orders")
        try store.queries.save("select 1", as: orders)
        try store.queries.save("select 2", as: SavedQuery(connection: "s", database: "other", name: "more"))
        let kept = SavedQuery(connection: "t", database: "app", name: "kept")
        try store.queries.save("select 3", as: kept)
        let window = window()
        window.newQueryTab(connection: "s")
        // Runs elsewhere, with one of its files open.
        window.openSavedQuery(orders)
        let moved = try #require(window.activePane as? QueryPane)
        moved.choose(connection: "t")
        await wait { !moved.isBusy }

        answers.confirms = false
        await window.removeConnection("s")
        #expect(store.saved.connection("s") != nil && store.queries.exists(orders))
        answers.confirms = true
        await window.removeConnection("s")
        #expect(answers.asked.last?.contains("tabs open on it are closed. Its 2 saved queries are moved to the Trash.") == true)
        #expect(store.saved.connection("s") == nil)
        #expect(!store.queries.exists(orders) && store.queries.exists(kept))
        let trashed = folder.appendingPathComponent("trash/Local queries")
        #expect(try String(contentsOf: trashed.appendingPathComponent("app/orders.sql"), encoding: .utf8) == "select 1")
        #expect(FileManager.default.fileExists(atPath: trashed.appendingPathComponent("other/more.sql").path))
        #expect(queries(window).count == 1 && moved.file == nil && moved.isEdited)
        finish(window)
    }

    @Test func aConnectionStaysWhenItsQueriesCannotBeMoved() async throws {
        let orders = SavedQuery(connection: "s", database: "app", name: "orders")
        try store.queries.save("select 1", as: orders)
        store.queries.moveToTrash = { _ in throw CocoaError(.fileWriteNoPermission) }
        let window = window()
        await window.removeConnection("s")
        #expect(answers.asked.last == "failed “Local” was not removed.")
        #expect(store.saved.connection("s") != nil && store.queries.exists(orders))
        finish(window)
    }

    @Test func editingAConnectionKeepsItsTabs() async {
        await turnOn("app")
        let window = window()
        window.newQueryTab(connection: "s")
        store.save(SavedConnection(id: "s", name: "Renamed", driver: "fake", values: ["db": "app"]))
        #expect(queries(window).count == 1 && answers.asked.isEmpty)
        finish(window)
    }

    private func tab(_ settings: [String: String] = ["connection": "s"], _ appearance: Appearance = Appearance()) -> QueryPane {
        QueryPane(settings: settings, appearance: appearance, connections: store)
    }
    private func hasNames(_ pane: QueryPane) -> Bool {
        (pane.keyView as? CodeTextView)?.names?.catalog.isEmpty == false
    }
    private var connects: Int { server.state.withLock { $0.connects } }

    @Test func typingInATabWithNoNamesReadsThemOnce() async {
        let pane = tab()
        #expect(connects == 0)
        type("s", in: pane)
        await wait { hasNames(pane) }
        type("elect", in: pane)
        await run("select 1", in: pane)
        await run("select 1", in: pane)
        // One for the names, one for the runs.
        #expect(connects == 2)
        #expect(server.state.withLock { $0.catalogReads } == 1)
        // The panel is as it was.
        #expect(store.state("s") == .disconnected)
        pane.terminate()
    }

    @Test func typingInAWindowOpensTheTreeOnTheTabsDatabase() async {
        let window = window()
        let pane = window.newQueryTab(connection: "s")
        type("s", in: pane)
        await wait { hasNames(pane) }
        #expect(store.catalog("s", database: "app") != nil)
        #expect(window.connectionsModel.expanded.contains("s/app"))
        // Read by the panel alone.
        #expect(server.state.withLock { $0.catalogReads } == 1)
        // Folded by the user, it stays so.
        window.connectionsModel.expanded.remove("s/app")
        type("elect", in: pane)
        #expect(!window.connectionsModel.expanded.contains("s/app"))
        finish(window)
    }

    /// The server picks the database when the connection names none.
    @Test func typingOpensTheDatabaseTheServerPicked() async {
        store.save(SavedConnection(id: "u", name: "Any", driver: "fake", values: ["host": "h"]))
        let window = window()
        let pane = window.newQueryTab(connection: "u")
        type("s", in: pane)
        await wait { if case .connected = store.state("u") { true } else { false } }
        type("e", in: pane)
        await wait { hasNames(pane) }
        #expect(window.connectionsModel.expanded.contains("u/app"))
        finish(window)
    }

    @Test func aReadThatFailsIsNotTriedAgainWithEveryKey() async {
        server.state.withLock { $0.isDown = true }
        let pane = tab()
        type("s", in: pane)
        await wait { connects == 1 }
        type("e", in: pane)
        type("l", in: pane)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(connects == 1 && !hasNames(pane))
        // A run that works brings them.
        server.state.withLock { $0.isDown = false }
        await run("select 1", in: pane)
        await wait { hasNames(pane) }
        pane.terminate()
    }

    @Test func aCorrectedConnectionIsReadFromAgain() async {
        server.state.withLock { $0.isDown = true }
        let pane = tab()
        type("s", in: pane)
        await wait { connects == 1 }
        try? await Task.sleep(for: .milliseconds(20))
        server.state.withLock { $0.isDown = false }
        // Off in the panel, so nothing is disconnected and no tab is told.
        store.save(SavedConnection(id: "s", name: "Local", driver: "fake", values: ["db": "app", "host": "right"]))
        type("e", in: pane)
        await wait { hasNames(pane) }
        pane.terminate()
    }

    @Test func typingConnectsNowhereWhenItNeedNot() async {
        var off = Appearance()
        off.databaseCompletes = false
        let quiet = tab(["connection": "s"], off)
        type("s", in: quiet)
        // Half a URL, perhaps.
        let url = tab(["url": "fake://somewhere"])
        type("s", in: url)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(connects == 0)

        await turnOn("app")
        let before = connects
        let known = tab()
        type("s", in: known)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(connects == before && hasNames(known))
        for pane in [quiet, url, known] { pane.terminate() }
    }
}
