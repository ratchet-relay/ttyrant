import AppKit
import DatabaseDriver
import os
import Testing
import TTYrantKit
@testable import TTYrantUI

private final class NoSecrets: SecretStore {
    func secret(_ account: String) -> String? { nil }
    func setSecret(_ value: String?, for account: String) {}
}

/// Two databases of one catalog, in schemas or not, on a server that counts
/// its connections.
private struct ShopDriver: DatabaseDriver {
    var hasSchemas = true
    var holdsDatabases = true
    /// More tables, `extra_0` and up.
    var extra = 0
    let connects = OSAllocatedUnfairLock(initialState: 0)
    let id = "shop"
    let name = "Shop"
    let dialect = SQLDialect(keywords: [])
    let connectionFields = [ConnectionField(id: "db", label: "Database")]
    var databaseField: String? { holdsDatabases ? "db" : nil }
    func isSystemSchema(_ name: String) -> Bool { name == "sys" }

    func connect(_ settings: ConnectionSettings) async throws -> any DatabaseConnection {
        connects.withLock { $0 += 1 }
        return Connection(driver: self, database: holdsDatabases ? settings["db"] : nil)
    }

    struct Connection: DatabaseConnection {
        let driver: ShopDriver
        let summary = "Shop"
        let database: String?
        func run(_ sql: String, rowLimit: Int) async throws -> [QueryResult] { [] }
        func cancel() {}
        func databases() async throws -> [String] { ["app", "archive"] }
        func catalog() async throws -> [CatalogNode] {
            let nodes = [
                CatalogNode(name: "orders", kind: "table", children: [CatalogNode(name: "placed_at", kind: "column")]),
                CatalogNode(name: "late_orders", kind: "view"),
                CatalogNode(name: "total", kind: "function", signature: "a integer"),
                CatalogNode(name: "total", kind: "function", signature: "a text"),
                CatalogNode(name: "purge", kind: "procedure", signature: ""),
            ] + (0..<driver.extra).map { CatalogNode(name: "extra_\($0)", kind: "table") }
            guard driver.hasSchemas else { return nodes }
            return [
                CatalogNode(name: "sales", kind: "schema", children: nodes),
                CatalogNode(name: "sys", kind: "schema", children: [CatalogNode(name: "sys_orders", kind: "table")]),
            ]
        }
        func describe(_ table: CatalogObject) async throws -> TableDescription { TableDescription(columns: []) }
        func ddl(for object: CatalogObject) async throws -> String { "" }
        func close() async {}
    }
}

@MainActor
@Suite struct DatabaseSearchTests {
    private func wait(until done: () -> Bool) async {
        for _ in 0..<600 where !done() { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(done())
    }

    private func isLoaded(_ store: ConnectionStore, _ database: String?) -> Bool {
        if case .loaded? = store.catalog("s", database: database) { true } else { false }
    }

    /// Staging is on with `app` read and `archive` not; Live is off.
    private func openStore(_ driver: ShopDriver) async -> ConnectionStore {
        let store = ConnectionStore(registry: DriverRegistry([driver]), secrets: NoSecrets(), fileURL: nil)
        store.save(SavedConnection(id: "s", name: "Staging", driver: "shop", values: ["db": "app"]))
        store.save(SavedConnection(id: "l", name: "Live", driver: "shop", values: ["db": "app"]))
        store.connect("s")
        await wait { if case .connected = store.state("s") { true } else { false } }
        let database = driver.holdsDatabases ? "app" : nil
        store.loadCatalog("s", database: database)
        await wait { isLoaded(store, database) }
        return store
    }

    private func source(
        _ store: ConnectionStore, system: Bool = false, reveal: @escaping @MainActor (String, [String]) -> Void = { _, _ in }
    ) -> DatabaseSearchSource {
        DatabaseSearchSource(store: store, showsSystemSchemas: system, reveal: reveal)
    }

    @Test func eachKindIsFoundByName() async {
        let store = await openStore(ShopDriver())
        let source = source(store)
        func found(_ text: String) -> [String] {
            source.results(for: SearchQuery(text)).map { "\($0.kind): \($0.title) (\($0.detail))" }
        }
        #expect(found("").isEmpty)
        #expect(found("live") == ["Connection: Live (Shop)"])
        #expect(found("arch") == ["Database: archive (Staging)"])
        #expect(found("SALES") == ["Schema: sales (Staging · app)"])
        #expect(found("orders") == ["Table: orders (Staging · app · sales)", "View: late_orders (Staging · app · sales)"])
        #expect(found("sales.orders") == ["Table: orders (Staging · app · sales)"])
        #expect(found("total").map { $0.prefix(26) } == ["Function: total(a integer)", "Function: total(a text) (S"])
        #expect(found("purge") == ["Procedure: purge() (Staging · app · sales)"])
        // A connection's name lists the connection, not all it holds.
        #expect(found("staging") == ["Connection: Staging (Shop)"])
        #expect(found("placed_at").isEmpty)
    }

    @Test func systemSchemasAreFoundWhenThePanelListsThem() async {
        let store = await openStore(ShopDriver())
        #expect(source(store).results(for: SearchQuery("sys_orders")).isEmpty)
        #expect(source(store, system: true).results(for: SearchQuery("sys_orders")).count == 1)
    }

    @Test func searchingAndShowingConnectToNothing() async {
        let driver = ShopDriver()
        let store = await openStore(driver)
        let connects = driver.connects.withLock { $0 }
        let model = ConnectionsPanelModel(store: store)
        let source = source(store) { model.show($0, under: $1) }
        for text in ["live", "archive", "orders"] {
            for result in source.results(for: SearchQuery(text)) { result.open() }
            _ = await source.slowResults(for: SearchQuery(text))
            _ = model.rows
        }
        try? await Task.sleep(for: .milliseconds(50))
        #expect(driver.connects.withLock { $0 } == connects)
        #expect(store.state("l") == .disconnected)
        #expect(store.catalog("s", database: "archive") == nil)
    }

    /// Each result leads to a row of the tree that was folded, however the driver groups things.
    @Test(arguments: [(true, true), (false, true), (true, false), (false, false)])
    func returnSelectsTheRowWithThoseAboveItOpen(hasSchemas: Bool, holdsDatabases: Bool) async {
        let store = await openStore(ShopDriver(hasSchemas: hasSchemas, holdsDatabases: holdsDatabases))
        for (text, count) in [("orders", 2), ("total", 2), ("purge", 1), ("sales", hasSchemas ? 1 : 0), ("app", holdsDatabases ? 1 : 0), ("staging", 1)] {
            let model = ConnectionsPanelModel(store: store)
            let results = source(store) { model.show($0, under: $1) }.results(for: SearchQuery(text))
            #expect(results.count == count, "\(text)")
            for result in results {
                model.expanded = []
                result.open()
                #expect(model.selectedRow?.name.map(result.title.hasPrefix) == true, "\(text)")
                #expect(model.selectedRow?.isOpen != true || model.selectedRow?.parent == nil)
            }
        }
    }

    @Test func aLargeCatalogLeavesRoomAndIsQuick() async {
        let store = await openStore(ShopDriver(extra: 20000))
        let source = source(store)
        let clock = ContinuousClock()
        var shortest = Duration.seconds(10)
        for _ in 0..<3 {
            shortest = min(shortest, clock.measure {
                #expect(source.results(for: SearchQuery("extra")).count == DatabaseSearchSource.limit)
            })
        }
        print("20000 tables searched in \(shortest)")
        // The best is listed though it comes last.
        #expect(source.results(for: SearchQuery("extra_19999")).first?.title == "extra_19999")
    }

    /// A panel that was never on show, then a row far down it.
    @Test(arguments: [true, false]) func theRowIsScrolledTo(shownBefore: Bool) async throws {
        let store = await openStore(ShopDriver(extra: 300))
        let model = ConnectionsPanelModel(store: store)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 400), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        window.orderFrontRegardless()
        let view = ConnectionsPanelView.hosted(model)
        view.frame = NSRect(x: 0, y: 0, width: 300, height: 400)
        let content = try #require(window.contentView)
        if shownBefore {
            content.addSubview(view)
            try await Task.sleep(for: .milliseconds(200))
            view.removeFromSuperview()
        }
        content.addSubview(view)
        source(store) { model.show($0, under: $1) }.results(for: SearchQuery("extra_250")).first?.open()
        func scroller(_ view: NSView) -> NSScrollView? {
            (view as? NSScrollView) ?? view.subviews.lazy.compactMap(scroller).first
        }
        await wait { (scroller(view)?.contentView.bounds.minY ?? 0) > 3000 }
    }

    @Test func theWindowShowsItsPanelAndGivesItTheKeyboard() async {
        let app = AppDelegate()
        let controller = TerminalWindowController(app: app)
        defer { controller.window?.close() }
        controller.newQueryTab()
        controller.hidePanel(TerminalWindowController.connectionsPanel)
        let view = controller.keyboardPanels[TerminalWindowController.connectionsPanel]
        for _ in 0..<2 {
            controller.reveal(connectionsRow: "s/app", under: ["s"])
            #expect(view?.hasKeyboard == true)
            #expect(controller.connectionsModel.selected == "s/app")
            #expect(controller.connectionsModel.expanded.contains("s"))
        }
    }
}
