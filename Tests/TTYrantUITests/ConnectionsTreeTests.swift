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

/// Two databases of two tables, a view and two functions, with schemas or
/// without. Counts its connections, and can be told what a reread finds.
private struct TreeDriver: DatabaseDriver {
    final class Server: Sendable {
        struct State {
            var connects = 0
            var ran = 0
            var extra: [String] = []
            var delay = Duration.zero
            var fails = false
        }
        let state = OSAllocatedUnfairLock(initialState: State())
    }
    var hasSchemas = true
    let server = Server()
    var id: String { hasSchemas ? "tree" : "flat" }
    let name = "Tree"
    let dialect = SQLDialect(keywords: ["order"])
    let connectionFields = [ConnectionField(id: "db", label: "Database")]
    let databaseField: String? = "db"

    func connect(_ settings: ConnectionSettings) async throws -> any DatabaseConnection {
        server.state.withLock { $0.connects += 1 }
        return Connection(driver: self, database: settings["db"] ?? "app")
    }

    func template(creating kind: CatalogObject.Kind, named name: String) -> String? {
        [.table, .view, .function].contains(kind) ? "create \(kind.rawValue) \(name)" : nil
    }

    struct Connection: DatabaseConnection {
        let driver: TreeDriver
        let summary = "Tree"
        let database: String?
        func run(_ sql: String, rowLimit: Int) async throws -> [QueryResult] {
            driver.server.state.withLock { $0.ran += 1 }
            return []
        }
        func cancel() {}
        func databases() async throws -> [String] { ["app", "other"] }
        func catalog() async throws -> [CatalogNode] {
            let now = driver.server.state.withLock { $0 }
            try? await Task.sleep(for: now.delay)
            if now.fails { throw DatabaseError(kind: .query, message: "no") }
            let nodes =
                [
                    CatalogNode(name: "order", kind: "table", children: [
                        CatalogNode(name: "id", kind: "column", detail: "integer"),
                        CatalogNode(name: "Total", kind: "column", detail: "numeric"),
                    ]),
                    CatalogNode(name: "orders", kind: "table"),
                    CatalogNode(name: "late", kind: "view"),
                    CatalogNode(name: "sum", kind: "function", signature: "a integer"),
                    CatalogNode(name: "sum", kind: "function", signature: "a text"),
                ] + now.extra.map { CatalogNode(name: $0, kind: "table") }
            return driver.hasSchemas ? [CatalogNode(name: "shop", kind: "schema", children: nodes)] : nodes
        }
        func describe(_ table: CatalogObject) async throws -> TableDescription { TableDescription(columns: []) }
        func ddl(for object: CatalogObject) async throws -> String { "" }
        func close() async {}
    }
}

@MainActor
private func waitFor(_ condition: () -> Bool) async {
    for _ in 0..<600 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
    #expect(condition())
}

@MainActor
@Suite struct ConnectionsTreeTests {
    private func model(_ driver: TreeDriver = TreeDriver()) -> ConnectionsPanelModel {
        let store = ConnectionStore(registry: DriverRegistry([driver]), secrets: NoSecrets(), fileURL: nil)
        store.save(SavedConnection(id: "a", name: "Alpha", driver: driver.id, values: ["db": "app"]))
        store.save(SavedConnection(id: "b", name: "Beta", driver: driver.id, values: ["db": "app"]))
        return ConnectionsPanelModel(store: store)
    }

    /// With `app` read and everything in it open down to the tables.
    private func openModel(_ driver: TreeDriver = TreeDriver()) async -> ConnectionsPanelModel {
        let model = model(driver)
        model.connect("a")
        await waitFor { if case .connected = model.store.state("a") { true } else { false } }
        model.openDatabase("a", "app")
        await waitFor { isLoaded(model) }
        let path = driver.hasSchemas ? "a/app/shop" : "a/app"
        model.expanded.formUnion([path, path + "/Tables", path + "/Tables/order"])
        return model
    }

    private func isLoaded(_ model: ConnectionsPanelModel) -> Bool {
        if case .loaded? = model.store.catalog("a", database: "app") { true } else { false }
    }

    @Test func theRowsAreInTheOrderTheyShow() async {
        let model = await openModel()
        #expect(model.rows.map(\.id) == [
            "a", "a/app", "a/app/shop", "a/app/shop/Tables", "a/app/shop/Tables/order", "a/app/shop/Tables/order/id",
            "a/app/shop/Tables/order/Total", "a/app/shop/Tables/orders", "a/app/shop/Views", "a/app/shop/Functions",
            "a/app//Queries", "a/other", "b",
        ])
        #expect(model.rows.map(\.depth) == [0, 1, 2, 3, 4, 5, 5, 4, 3, 3, 2, 1, 0])
        model.expanded.insert("a/app/shop/Functions")
        #expect(Set(model.rows.map(\.id)).count == model.rows.count)
    }

    @Test func aDriverWithoutSchemasHasItsFoldersUnderTheDatabase() async {
        let model = await openModel(TreeDriver(hasSchemas: false))
        #expect(model.rows.map(\.id) == [
            "a", "a/app", "a/app/Tables", "a/app/Tables/order", "a/app/Tables/order/id", "a/app/Tables/order/Total",
            "a/app/Tables/orders", "a/app/Views", "a/app/Functions", "a/app//Queries", "a/other", "b",
        ])
    }

    /// Down to the last row and back up, landing on each once.
    @Test(arguments: [true, false]) func upAndDownReachEveryRowAndConnectNothing(hasSchemas: Bool) async {
        let driver = TreeDriver(hasSchemas: hasSchemas)
        let model = await openModel(driver)
        let connects = driver.server.state.withLock(\.connects)
        let ids = model.rows.map(\.id)
        model.selected = nil
        var seen: [String] = []
        for _ in ids {
            model.press(.down)
            seen.append(model.selected ?? "")
        }
        #expect(seen == ids)
        model.press(.down)
        #expect(model.selected == ids.last)
        for id in ids.reversed().dropFirst() {
            model.press(.up)
            #expect(model.selected == id)
        }
        model.press(.end)
        #expect(model.selected == ids.last)
        model.press(.home)
        #expect(model.selected == ids.first)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(driver.server.state.withLock { ($0.connects, $0.ran) } == (connects, 0))
        #expect(model.store.state("b") == .disconnected)
    }

    @Test(arguments: [true, false]) func rightOpensAndLeftClosesAllTheWay(hasSchemas: Bool) async {
        let model = model(TreeDriver(hasSchemas: hasSchemas))
        model.press(.down)
        #expect(model.store.state("a") == .disconnected)
        model.press(.right)
        await waitFor { if case .connected = model.store.state("a") { true } else { false } }
        model.press(.right)
        #expect(model.selected == "a/app")
        model.press(.right)
        // Its rows are still being read: there is nowhere to go yet.
        await waitFor { isLoaded(model) }
        let path = hasSchemas ? ["a/app/shop", "a/app/shop/Tables"] : ["a/app/Tables"]
        for row in path + [path.last! + "/order"] {
            model.press(.right)
            #expect(model.selected == row)
            model.press(.right)
            #expect(model.selected == row)
            #expect(model.expanded.contains(row))
        }
        model.press(.right)
        #expect(model.selected == path.last! + "/order/id")
        // A column has nothing to open.
        model.press(.right)
        #expect(model.selected == path.last! + "/order/id")

        model.press(.left)
        for row in ([path.last! + "/order"] + path.reversed()) + ["a/app"] {
            #expect(model.selected == row)
            model.press(.left)
            #expect(model.selected == row)
            #expect(!model.expanded.contains(row))
            model.press(.left)
        }
        // A connection is not turned off by a key.
        #expect(model.selected == "a")
        model.press(.left)
        #expect(model.selected == "a")
        #expect(model.store.state("a") != .disconnected)
    }

    /// What stands in for rows is stepped over, and a hidden selection goes
    /// on from the parent that shows.
    @Test func keysSkipNotesAndStartFromAParentOfAHiddenRow() async {
        let driver = TreeDriver()
        let model = await openModel(driver)
        model.selected = "a/app/shop/Tables/order/id"
        model.expanded.remove("a/app/shop")
        #expect(model.selectedRow == nil)
        #expect(!model.press(.enter))
        model.press(.left)
        #expect(model.selected == "a/app/shop")
        model.selected = "a/app/shop/Tables/order/id"
        model.press(.down)
        #expect(model.selected == "a/app//Queries")

        driver.server.state.withLock { $0.fails = true }
        model.openDatabase("a", "other")
        await waitFor { if case .failed? = model.store.catalog("a", database: "other") { true } else { false } }
        #expect(model.rows.contains { if case .readingFailed = $0.content { true } else { false } })
        model.press(.down)
        #expect(model.selected == "a/other//Queries")
    }

    @Test func typingFindsTheNextRowThatStartsWithIt() async {
        let model = await openModel()
        let start = Date.now
        model.selected = "a"
        model.press(.text("o"), at: start)
        #expect(model.selected == "a/app/shop/Tables/order")
        model.press(.text("rders"), at: start.addingTimeInterval(0.3))
        #expect(model.selected == "a/app/shop/Tables/orders")
        // After a pause it starts over, from the next row and around the end.
        model.press(.text("O"), at: start.addingTimeInterval(5))
        #expect(model.selected == "a/other")
        model.press(.text("o"), at: start.addingTimeInterval(5.2))
        #expect(model.selected == "a/app/shop/Tables/order")
        model.press(.text("total"), at: start.addingTimeInterval(9))
        #expect(model.selected == "a/app/shop/Tables/order/Total")
        model.press(.text("zzz"), at: start.addingTimeInterval(12))
        #expect(model.selected == "a/app/shop/Tables/order/Total")
    }

    @Test func returnDoesWhatADoubleClickDoes() async {
        let model = await openModel()
        var opened: [String] = []
        model.onOpenTable = { opened.append([$0, $1 ?? "", $2 ?? "", $3].joined(separator: "/")) }
        model.selected = "a/app/shop/Tables/orders"
        model.press(.enter)
        #expect(opened == ["a/app/shop/orders"])
        model.expanded.insert("a/app/shop/Functions")
        model.selected = "a/app/shop/Functions/function sum(a text)"
        #expect(model.selectedRow != nil)
        model.press(.enter)
        #expect(opened.count == 1)
        // It opens, and never closes.
        model.selected = "a/app/shop"
        model.press(.enter)
        #expect(model.expanded.contains("a/app/shop"))
        model.selected = "b"
        model.press(.enter)
        #expect(model.store.state("b") == .connecting)
    }

    /// Every row says where a query tab opened on it runs, however deep it is.
    @Test func everyRowKnowsItsPlace() async {
        let model = await openModel()
        for row in model.rows where row.name != nil {
            model.selected = row.id
            let place = model.selectedPlace
            #expect(place?.connection == row.connection && place?.database == row.database && place?.schema == row.schema)
        }
    }

    @Test(arguments: [true, false]) func qualifiedNamesAreWrittenAsSQL(hasSchemas: Bool) async throws {
        let model = await openModel(TreeDriver(hasSchemas: hasSchemas))
        model.expanded.formUnion(["a/app/shop/Functions", "a/app/Functions"])
        let place = hasSchemas ? "shop" : "app"
        let names = model.rows.compactMap(model.qualifiedName)
        #expect(names == [
            "\(place).\"order\"", "\(place).\"order\".id", "\(place).\"order\".\"Total\"", "\(place).orders",
            "\(place).sum", "\(place).sum",
        ])
        #expect(model.creatable(inSchema: "shop", on: "a") == [.table, .view, .function])
    }

    // MARK: Refresh

    @Test func aRereadKeepsTheTreeUntilItIsDone() async {
        let driver = TreeDriver()
        let model = await openModel(driver)
        let before = model.rows.map(\.id)
        driver.server.state.withLock { ($0.extra, $0.delay) = (["new"], .milliseconds(80)) }
        model.store.reread("a", database: "app")
        try? await Task.sleep(for: .milliseconds(20))
        #expect(model.rows.map(\.id) == before)
        await waitFor { model.rows.contains { $0.id == "a/app/shop/Tables/new" } }
        #expect(model.rows.count == before.count + 1)
    }

    /// The slow first reread must not put back what the second replaced.
    @Test func theLatestRereadWins() async {
        let driver = TreeDriver()
        let model = await openModel(driver)
        driver.server.state.withLock { ($0.extra, $0.delay) = (["old"], .milliseconds(150)) }
        let connects = driver.server.state.withLock(\.connects)
        model.store.reread("a", database: "app")
        await waitFor { driver.server.state.withLock(\.connects) == connects + 1 }
        try? await Task.sleep(for: .milliseconds(30))
        driver.server.state.withLock { ($0.extra, $0.delay) = (["new"], .zero) }
        model.store.reread("a", database: "app")
        await waitFor { model.rows.contains { $0.id == "a/app/shop/Tables/new" } }
        try? await Task.sleep(for: .milliseconds(250))
        #expect(model.rows.contains { $0.id == "a/app/shop/Tables/new" })
        #expect(!model.rows.contains { $0.id == "a/app/shop/Tables/old" })
    }

    // MARK: Key events

    @Test func theViewTakesKeysAndScrollsToTheRow() async throws {
        let driver = TreeDriver()
        driver.server.state.withLock { $0.extra = (0..<200).map { "t\($0)" } }
        let model = await openModel(driver)
        let view = ConnectionsPanelView.hosted(model)
        view.frame = NSRect(x: 0, y: 0, width: 300, height: 300)
        let window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        window.orderFrontRegardless()
        defer { window.close() }
        func scrollView(in view: NSView) -> NSScrollView? {
            view as? NSScrollView ?? view.subviews.lazy.compactMap(scrollView).first
        }
        await waitFor { scrollView(in: view) != nil }
        let scroll = try #require(scrollView(in: view))
        // Drawn once, as it is before anybody can type in it.
        await waitFor { scroll.documentView.map { $0.frame.height > 1000 } ?? false }
        try? await Task.sleep(for: .milliseconds(100))
        #expect(!view.hasKeyboard)
        model.onTakeKeyboard()
        #expect(view.hasKeyboard)

        func press(_ code: UInt16, _ characters: String = "", _ flags: NSEvent.ModifierFlags = []) {
            window.sendEvent(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false,
                keyCode: code)!)
        }
        model.selected = nil
        let arrow: NSEvent.ModifierFlags = [.function, .numericPad]
        press(125, "\u{F701}", arrow)
        #expect(model.selected == "a")
        press(17, "t")
        #expect(model.selected == "a/app/shop/Tables")
        press(119, "\u{F72B}", .function)
        #expect(model.selected == "b")
        await waitFor { scroll.contentView.bounds.maxY >= (scroll.documentView?.frame.height ?? .infinity) - 30 }
        press(115, "\u{F729}", .function)
        await waitFor { scroll.contentView.bounds.minY <= 1 }

        // Page Down is no name to look for, and Command-O is not the letter.
        press(121, "\u{F72D}", .function)
        #expect(!view.handle(try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0, context: nil,
            characters: "o", charactersIgnoringModifiers: "o", isARepeat: false, keyCode: 31))))
        #expect(model.selected == "a")

        #expect(view.responds(to: #selector(NSText.copy(_:))))
        var returned = 0
        model.onReturnKeyboard = { returned += 1 }
        press(53, "\u{1b}")
        #expect(returned == 1)
    }
}

/// Which panel "Next in Side Panel" steps through, in a real window.
@MainActor
@Suite struct PanelSteppingTests {
    private typealias Controller = TerminalWindowController
    private let app = AppDelegate()

    private func makeWindow(_ shown: [(String, DockPlace)]) -> Controller {
        for (id, name) in [("a", "Alpha"), ("b", "Beta"), ("c", "Gamma")] {
            app.connections.save(SavedConnection(id: id, name: name, driver: "postgres", values: [:]))
        }
        let controller = Controller(app: app, docks: [.left: Dock()])
        controller.newTab(directory: nil)
        controller.newTab(directory: nil)
        for (panel, place) in shown {
            controller.movePanel(panel, to: place, at: 0)
            controller.togglePanel(panel, byClick: true)
        }
        return controller
    }

    private func hasKeyboard(_ controller: Controller, _ panel: String) -> Bool {
        controller.keyboardPanels[panel]?.hasKeyboard == true
    }

    @Test func aStepGivesTheTreeTheKeyboardAndConnectsNothing() {
        let controller = makeWindow([(Controller.connectionsPanel, DockPlace(.left))])
        defer { controller.window?.close() }
        let workspace = controller.layout.selectedWorkspace
        controller.stepThroughPanel(offset: 1)
        #expect(controller.connectionsModel.selected == "a")
        #expect(hasKeyboard(controller, Controller.connectionsPanel))
        controller.stepThroughPanel(offset: 1)
        controller.stepThroughPanel(offset: 1)
        controller.stepThroughPanel(offset: -1)
        #expect(controller.connectionsModel.selected == "b")
        #expect(controller.layout.selectedWorkspace == workspace)
        #expect(["a", "b", "c"].allSatisfy { app.connections.state($0) == .disconnected })
        controller.connectionsModel.press(.escape)
        #expect(controller.paneWithKeyboard != nil)
    }

    @Test func thePanelWithTheKeyboardIsSteppedThrough() throws {
        let controller = makeWindow([
            (Controller.workspacesPanel, DockPlace(.left)), (Controller.connectionsPanel, DockPlace(.left, .lower)),
        ])
        defer { controller.window?.close() }
        #expect(controller.paneWithKeyboard != nil)
        let tab = try #require(controller.layout.selectedTab)
        // Nobody has it: the first in dock order, and the pane keeps it.
        controller.stepThroughPanel(offset: -1)
        #expect(controller.layout.selectedTab != tab)
        #expect(controller.connectionsModel.selected == nil)
        #expect(controller.paneWithKeyboard != nil)

        controller.togglePanel(Controller.connectionsPanel)
        #expect(hasKeyboard(controller, Controller.connectionsPanel))
        let kept = controller.layout.selectedTab
        controller.stepThroughPanel(offset: 1)
        #expect(controller.connectionsModel.selected == "a")
        #expect(controller.layout.selectedTab == kept)

        // The other one is reached by its shortcut, and keeps the keyboard.
        controller.togglePanel(Controller.workspacesPanel)
        #expect(hasKeyboard(controller, Controller.workspacesPanel))
        controller.stepThroughPanel(offset: 1)
        #expect(controller.layout.selectedTab == tab)
        #expect(hasKeyboard(controller, Controller.workspacesPanel))
        #expect(controller.connectionsModel.selected == "a")
        controller.togglePanel(Controller.workspacesPanel)
        #expect(!controller.layout.isShowing(Controller.workspacesPanel))
        #expect(controller.paneWithKeyboard != nil)
    }

    /// The panel with the keyboard says so, wherever it lives.
    @Test(arguments: [DockPlace(.left, .lower), DockPlace(.bottom)])
    func thePanelWithTheKeyboardIsOutlined(place: DockPlace) async {
        let controller = makeWindow([
            (Controller.workspacesPanel, DockPlace(.left)), (Controller.connectionsPanel, place),
        ])
        defer { controller.window?.close() }
        func isOutlined(_ panel: String) -> Bool {
            var view = controller.keyboardPanels[panel]?.superview
            while let at = view, !(at is DockAreaView) {
                if at.layer?.borderWidth ?? 0 > 0 { return true }
                view = at.superview
            }
            return false
        }
        #expect(!isOutlined(Controller.connectionsPanel))
        controller.togglePanel(Controller.connectionsPanel)
        await waitFor { isOutlined(Controller.connectionsPanel) }
        #expect(!isOutlined(Controller.workspacesPanel))
        controller.connectionsModel.press(.escape)
        await waitFor { !isOutlined(Controller.connectionsPanel) }
    }

    /// With no other panel to choose from, one press still hides it; so does
    /// a click on its button.
    @Test func aPanelAloneIsHiddenByOnePress() {
        let controller = makeWindow([(Controller.workspacesPanel, DockPlace(.left))])
        defer { controller.window?.close() }
        controller.togglePanel(Controller.workspacesPanel)
        #expect(!controller.layout.isShowing(Controller.workspacesPanel))
        controller.togglePanel(Controller.connectionsPanel, byClick: true)
        #expect(controller.paneWithKeyboard != nil)
        controller.togglePanel(Controller.connectionsPanel, byClick: true)
        #expect(!controller.layout.isShowing(Controller.connectionsPanel))
    }

    @Test func newQueryTabGoesOnTheSelectedRowWhileTheTreeHasTheKeyboard() throws {
        let controller = makeWindow([(Controller.connectionsPanel, DockPlace(.left))])
        defer { controller.window?.close() }
        controller.newQueryTab(connection: "a")
        controller.stepThroughPanel(offset: 1)
        controller.stepThroughPanel(offset: 1)
        #expect(controller.connectionsModel.selected == "b")
        controller.newQueryTabHere()
        #expect((controller.activePane as? QueryPane)?.savedSettings?["connection"] == "b")
        // The new tab has the keyboard now, not the tree.
        #expect(controller.paneWithKeyboard is QueryPane)
        // So a row selected since does not count: the tab's own place does.
        controller.connectionsModel.selected = "c"
        #expect(controller.newQueryTabHere().savedConnectionID == "b")
    }
}
