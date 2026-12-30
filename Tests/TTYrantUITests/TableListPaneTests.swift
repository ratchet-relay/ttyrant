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

/// A server that lists its tables, and renames and drops them.
private struct ListingServer: DatabaseDriver {
    struct State {
        var tables = ["orders", "people", "visits"]
        /// What connections were asked, in order.
        var calls: [String] = []
        var refusal: String?
    }
    let state = OSAllocatedUnfairLock(initialState: State())
    var hasSchemas = true
    var hasTableList = true
    let id = "fake"
    let name = "Fake"
    let dialect = SQLDialect(keywords: ["select"])
    let connectionFields = [ConnectionField(id: "db", label: "Database")]
    let databaseField: String? = "db"
    var capabilities: DriverCapabilities { DriverCapabilities(canDesignTables: true, hasTableList: hasTableList) }

    static let sizes = ["orders": "8192", "people": "1073741824", "visits": "900"]
    static let counts = ["orders": "1200", "people": nil, "visits": "7"]

    func connect(_ settings: ConnectionSettings) async throws -> any DatabaseConnection {
        Connection(database: settings["db"] ?? "app", server: self)
    }

    struct Connection: DatabaseConnection {
        let summary = "Fake"
        let database: String?
        let server: ListingServer

        private func note(_ call: String) { server.state.withLock { $0.calls.append(call) } }

        func run(_ sql: String, rowLimit: Int) async throws -> [QueryResult] {
            note(sql)
            return try server.state.withLock { state in
                let words = sql.split(separator: " ").map { $0.replacingOccurrences(of: "shop.", with: "") }
                if words.contains("RENAME") {
                    if state.tables.contains(words[5]) { throw DatabaseError(kind: .query, message: "\(words[5]) is taken") }
                    state.tables = state.tables.map { $0 == words[2] ? words[5] : $0 }
                } else if words[0] == "DROP" {
                    state.tables.removeAll { $0 == words[2] }
                }
                return []
            }
        }
        func cancel() {}
        func databases() async throws -> [String] { ["app", "other"] }
        func catalog() async throws -> [CatalogNode] {
            let tables = server.state.withLock { $0.tables }.map { CatalogNode(name: $0, kind: "table") }
            return server.hasSchemas ? [CatalogNode(name: "shop", kind: "schema", children: tables)] : tables
        }
        func describe(_ table: CatalogObject) async throws -> TableDescription { TableDescription(columns: []) }
        func ddl(for object: CatalogObject) async throws -> String { "" }
        func restrict(to limits: ReadLimits) async throws { note("restrict") }
        func tables(inSchema schema: String?) async throws -> TableList {
            note("tables \(schema ?? "-")")
            let state = server.state.withLock { $0 }
            if let refusal = state.refusal { throw DatabaseError(kind: .query, message: refusal) }
            return TableList(
                columns: [.init("Rows", .estimate), .init("Size", .bytes), .init("Owner")],
                rows: state.tables.map {
                    .init(
                        table: CatalogObject(kind: .table, schema: schema, name: $0),
                        values: [ListingServer.counts[$0] ?? nil, ListingServer.sizes[$0] ?? "0", "ann"])
                })
        }
        func close() async { note("close") }
    }
}

@MainActor
@Suite struct TableListPaneTests {
    @MainActor private final class Answers { var told: [String] = [] }

    @MainActor private final class Shop {
        let server: ListingServer
        let store: ConnectionStore
        let app: AppDelegate
        let window: TerminalWindowController
        let answers = Answers()

        init(_ server: ListingServer = ListingServer()) {
            self.server = server
            store = ConnectionStore(registry: DriverRegistry([server]), secrets: NoSecrets(), fileURL: nil)
            store.save(SavedConnection(id: "s", name: "Local", driver: "fake", values: ["db": "app"]))
            app = AppDelegate(connections: store)
            window = TerminalWindowController(app: app)
            window.confirm = { [answers] question, detail, _ in
                answers.told.append("\(question) \(detail)")
                return true
            }
            window.queryPrompts.failed = { [answers] in answers.told.append("\($0) \($1)") }
            window.newTab(directory: nil)
        }

        var model: ConnectionsPanelModel { window.connectionsModel }
        var calls: [String] { server.state.withLock { $0.calls } }

        func openTree() async {
            store.connect("s")
            await waitUntil { if case .connected = store.state("s") { true } else { false } }
            store.loadCatalog("s", database: "app")
            await waitUntil { if case .loaded? = store.catalog("s", database: "app") { true } else { false } }
            model.expanded = ["s/app", "s/app/shop"]
        }

        func openList() async throws -> TableListPane {
            window.openTableList("s", database: "app", schema: server.hasSchemas ? "shop" : nil)
            let pane = try #require(window.activePane as? TableListPane)
            await waitUntil { pane.list != nil }
            return pane
        }
    }

    private func names(_ pane: TableListPane) -> [String] { pane.rows.map(\.table.name) }

    private func titles(_ groups: [[ConnectionsMenuItem]]) -> [String] { groups.joined().map(\.title) }

    private func item(_ title: String, _ groups: [[ConnectionsMenuItem]]) throws -> @MainActor () -> Void {
        let found = try #require(groups.joined().first { $0.title == title })
        guard case .perform(let perform) = found.action else { throw CancellationError() }
        return perform
    }

    private func object(_ name: String) -> CatalogObject { CatalogObject(kind: .table, schema: "shop", name: name) }

    /// For what must not happen: long enough for a read to reach the server
    /// while the other tests keep the main actor busy.
    private func settle() async { try? await Task.sleep(for: .milliseconds(400)) }

    // MARK: Opening

    @Test func theTablesFolderOpensOneTab() async throws {
        let shop = Shop()
        defer { shop.window.window?.close() }
        await shop.openTree()
        let rows = shop.model.rows
        let folder = try #require(rows.first { $0.id == "s/app/shop/Tables" })
        for row in rows where row.id != folder.id { #expect(!titles(shop.model.menu(for: row)).contains("Table List")) }
        let open = try item("Table List", shop.model.menu(for: folder))
        open()
        let pane = try #require(shop.window.activePane as? TableListPane)
        #expect(pane.place == TableListPlace(connection: "s", database: "app", schema: "shop"))
        #expect(pane.title == "shop · Tables")
        await waitUntil { pane.list != nil }
        // One call for them all, on a connection of its own that only looks.
        #expect(Array(shop.calls.suffix(3)) == ["restrict", "tables shop", "close"])
        #expect(names(pane) == ["orders", "people", "visits"] && pane.message == "3 tables")

        shop.window.newTab(directory: nil)
        open()
        #expect(shop.window.activePane === pane)
    }

    /// A double click still only opens the folder.
    @Test func aDoubleClickOnTheFolderOpensNoList() async throws {
        let shop = Shop()
        defer { shop.window.window?.close() }
        await shop.openTree()
        shop.model.activate(try #require(shop.model.rows.first { $0.id == "s/app/shop/Tables" }))
        #expect(shop.model.expanded.contains("s/app/shop/Tables"))
        #expect(!(shop.window.activePane is TableListPane))
    }

    @Test func aDatabaseWithoutSchemasHasItItself() async throws {
        let shop = Shop(ListingServer(hasSchemas: false))
        defer { shop.window.window?.close() }
        await shop.openTree()
        let database = try #require(shop.model.rows.first { $0.id == "s/app" })
        #expect(titles(shop.model.menu(for: database)).contains("Table List"))
        let pane = try await shop.openList()
        #expect(shop.calls.contains("tables -") && pane.title == "app · Tables")
    }

    @Test func aDriverWithoutAListOffersNone() async throws {
        let shop = Shop(ListingServer(hasTableList: false))
        defer { shop.window.window?.close() }
        await shop.openTree()
        let folder = try #require(shop.model.rows.first { $0.id == "s/app/shop/Tables" })
        #expect(!titles(shop.model.menu(for: folder)).contains("Table List"))
    }

    @Test func aRefusalIsInTheDriversWords() async throws {
        let server = ListingServer()
        server.state.withLock { $0.refusal = "Not available for MariaDB." }
        let shop = Shop(server)
        defer { shop.window.window?.close() }
        shop.window.openTableList("s", database: "app", schema: "shop")
        let pane = try #require(shop.window.activePane as? TableListPane)
        await waitUntil { pane.message != "Reading…" }
        #expect(pane.message == "Not available for MariaDB." && pane.rows.isEmpty)
    }

    // MARK: Sorting

    @Test func aHeaderSortsAndASecondClickTurnsItRound() async throws {
        let shop = Shop()
        defer { shop.window.window?.close() }
        let pane = try await shop.openList()
        func click(_ column: Int) { pane.tableView(pane.table, didClick: pane.table.tableColumns[column]) }
        pane.table.selectRowIndexes([0], byExtendingSelection: false)
        // The largest first, by its bytes; the same table stays selected.
        click(2)
        #expect(names(pane) == ["people", "orders", "visits"] && pane.table.selectedRowIndexes == [1])
        #expect(pane.table.tableColumns.map { ($0.headerCell as? GridHeaderCell)?.tag } == [0, 0, -1, 0])
        click(2)
        #expect(names(pane) == ["visits", "orders", "people"])
        // One not counted is last either way.
        click(1)
        #expect(names(pane) == ["orders", "visits", "people"])
        click(0)
        #expect(names(pane) == ["orders", "people", "visits"])
        click(0)
        #expect(names(pane) == ["visits", "people", "orders"])
    }

    @Test func aTabComesBackWithItsOrder() async throws {
        let shop = Shop()
        defer { shop.window.window?.close() }
        let pane = try await shop.openList()
        pane.sort(by: 1)
        let saved = try #require(pane.savedSettings)
        let again = try #require(TableListPane(settings: saved, connections: shop.store, appearance: Appearance()))
        #expect(again.place == pane.place && again.order == .init(column: "Size", isAscending: false))
        // Nothing is asked of the server before the tab is looked at.
        #expect(again.list == nil && again.message.isEmpty)
        again.load()
        await waitUntil { again.list != nil }
        #expect(names(again) == ["people", "orders", "visits"])
        #expect(TableListPane(settings: [:], connections: shop.store, appearance: Appearance()) == nil)
    }

    @Test func valuesReadAsWhatTheyAre() {
        let locale = Decimal(1_234_567).formatted()
        #expect(TableListPane.text("1234567", .estimate) == ("~" + locale, false))
        #expect(TableListPane.text("1234567", .number) == (locale, false))
        #expect(TableListPane.text(nil, .estimate) == ("unknown", true))
        #expect(TableListPane.text(nil, .bytes) == ("", false))
        #expect(TableListPane.text("8192", .bytes).text.hasPrefix("8"))
        #expect(TableListPane.text("0", .bytes).text.hasPrefix("0"))
        #expect(TableListPane.text("2026-12-29", .text) == ("2026-12-29", false))
    }

    // MARK: A table's menu

    @Test func aRowHasTheMenuOfTheTree() async throws {
        let shop = Shop()
        defer { shop.window.window?.close() }
        await shop.openTree()
        shop.model.expanded.insert("s/app/shop/Tables")
        let pane = try await shop.openList()
        let row = try #require(shop.model.rows.first { $0.id == "s/app/shop/Tables/orders" })
        let menu = pane.menuGroups(of: object("orders"))
        #expect(titles(menu) == titles(shop.model.menu(for: row)) && titles(menu).contains("Rename"))
        let drawn = NSMenu()
        drawn.fill(menu)
        #expect(drawn.items.filter { !$0.isSeparatorItem }.map(\.title) == titles(menu))
        try item("Open Table", menu)()
        #expect(shop.window.activePane is QueryPane)
    }

    @Test func aNameIsChangedInItsCell() async throws {
        let shop = Shop()
        defer { shop.window.window?.close() }
        await shop.openTree()
        let pane = try await shop.openList()
        try item("Rename", pane.menuGroups(of: object("people")))()
        let field = try #require(pane.renaming?.field)
        #expect(field.stringValue == "people" && field.superview === pane.table)
        #expect(pane.table.frameOfCell(atColumn: 0, row: 1).contains(field.frame))
        // What is read meanwhile waits, and does not take the field away.
        let reads = shop.calls.count { $0 == "tables shop" }
        pane.load()
        await waitUntil { shop.calls.count { $0 == "tables shop" } > reads && pane.message == "3 tables" }
        #expect(pane.renaming != nil)
        field.stringValue = " accounts "
        #expect(pane.control(field, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewline)))
        #expect(pane.renaming == nil && field.superview == nil)
        await waitUntil { names(pane) == ["accounts", "orders", "visits"] }
        #expect(names(pane) == ["accounts", "orders", "visits"] && pane.table.selectedRowIndexes == [0])
        #expect(shop.calls.contains("ALTER TABLE shop.people RENAME TO accounts"))
    }

    @Test func escapeAndARefusedNameLeaveItAsItWas() async throws {
        let shop = Shop()
        defer { shop.window.window?.close() }
        let pane = try await shop.openList()
        pane.beginRenaming(object("people"))
        var field = try #require(pane.renaming?.field)
        field.stringValue = "accounts"
        #expect(pane.control(field, textView: NSTextView(), doCommandBy: #selector(NSResponder.cancelOperation)))
        #expect(pane.renaming == nil && !shop.calls.contains { $0.contains("RENAME") })
        pane.beginRenaming(object("people"))
        field = try #require(pane.renaming?.field)
        field.stringValue = "orders"
        pane.finishRenaming(takesName: true)
        await waitUntil { !shop.answers.told.isEmpty }
        #expect(shop.answers.told == ["“people” could not be renamed. orders is taken"])
        #expect(names(pane) == ["orders", "people", "visits"])
    }

    /// A drop from its menu, or from anywhere else in the app.
    @Test func aChangeIsReadAgain() async throws {
        let shop = Shop()
        defer { shop.window.window?.close() }
        let pane = try await shop.openList()
        try await shop.store.change("s", database: "app", sql: "DROP TABLE shop.people")
        await waitUntil { names(pane) == ["orders", "visits"] }
        #expect(names(pane) == ["orders", "visits"])
        // Out of view, it waits until it is looked at.
        shop.window.newTab(directory: nil)
        let reads = shop.calls.count { $0 == "tables shop" }
        try await shop.store.change("s", database: "app", sql: "DROP TABLE shop.visits")
        await settle()
        #expect(shop.calls.count { $0 == "tables shop" } == reads)
        shop.window.openTableList("s", database: "app", schema: "shop")
        await waitUntil { names(pane) == ["orders"] }
        #expect(names(pane) == ["orders"])
    }

    /// Such as a production list in view while a table is dropped elsewhere.
    @Test func aChangeElsewhereIsNotReadHere() async throws {
        let shop = Shop()
        defer { shop.window.window?.close() }
        let pane = try await shop.openList()
        // One of the changed database, in view too: once it has the news, so would the first.
        let second = TerminalWindowController(app: shop.app)
        defer { second.window?.close() }
        second.openTableList("s", database: "other", schema: "shop")
        let other = try #require(second.activePane as? TableListPane)
        await waitUntil { other.list != nil }
        let reads = shop.calls.count { $0 == "tables shop" }
        try await shop.store.change("s", database: "other", sql: "DROP TABLE shop.visits")
        await waitUntil { names(other) == ["orders", "people"] }
        await settle()
        #expect(shop.calls.count { $0 == "tables shop" } == reads + 1)
        #expect(names(pane) == ["orders", "people", "visits"])
        // It still hears of the next one here.
        try await shop.store.change("s", database: "app", sql: "DROP TABLE shop.people")
        await waitUntil { names(pane) == ["orders"] }
        #expect(names(pane) == ["orders"])
    }

    /// The Connections panel has not read the database, as after a relaunch.
    @Test func aChangeInAQueryTabIsReadWithTheTreeOff() async throws {
        let shop = Shop()
        defer { shop.window.window?.close() }
        let pane = try await shop.openList()
        #expect(shop.store.catalog("s", database: "app") == nil)
        for name in ["app", "APP"] {
            shop.server.state.withLock { $0.tables.append("zebras_\(name)") }
            shop.store.reread("s", CatalogChanges(sql: "CREATE TABLE z (a int)", database: name, driver: shop.server))
            await waitUntil { names(pane).contains("zebras_\(name)") }
            #expect(names(pane).contains("zebras_\(name)"))
        }
    }

    @Test func theFirstTablesOfAnEmptySchemaSetTheWidths() async throws {
        let server = ListingServer()
        server.state.withLock { $0.tables = [] }
        let shop = Shop(server)
        defer { shop.window.window?.close() }
        let pane = try await shop.openList()
        let before = try #require(pane.table.tableColumns.first).width
        server.state.withLock { $0.tables = ["a_table_with_quite_a_long_name"] }
        pane.load()
        await waitUntil { !pane.rows.isEmpty }
        #expect(try #require(pane.table.tableColumns.first).width > before * 2)
    }

    @Test func aRenameThatEndsLeavesTheNextFieldOverItsTable() async throws {
        let shop = Shop()
        defer { shop.window.window?.close() }
        let pane = try await shop.openList()
        pane.beginRenaming(object("people"))
        try #require(pane.renaming?.field).stringValue = "aaa"
        pane.finishRenaming(takesName: true)
        pane.beginRenaming(object("orders"))
        let field = try #require(pane.renaming?.field)
        let reads = shop.calls.count { $0 == "tables shop" }
        await waitUntil { shop.calls.count { $0 == "tables shop" } > reads && pane.message == "3 tables" }
        await settle()
        let row = try #require(pane.rows.firstIndex { $0.table.name == "orders" })
        #expect(pane.table.frameOfCell(atColumn: 0, row: row).contains(field.frame))
        #expect(pane.table.selectedRowIndexes == [row] && pane.renaming?.field === field)
        pane.finishRenaming(takesName: false)
        await waitUntil { names(pane) == ["aaa", "orders", "visits"] }
        #expect(names(pane) == ["aaa", "orders", "visits"] && pane.table.selectedRowIndexes == [1])

        // Nor does it take the selection from one picked since.
        pane.beginRenaming(object("visits"))
        try #require(pane.renaming?.field).stringValue = "bbb"
        pane.finishRenaming(takesName: true)
        pane.table.selectRowIndexes([1], byExtendingSelection: false)
        await waitUntil { names(pane) == ["aaa", "bbb", "orders"] }
        await settle()
        #expect(names(pane) == ["aaa", "bbb", "orders"] && pane.table.selectedRowIndexes == [2])
    }

    /// A shell that ends in a tab behind draws the window again.
    @Test func aTabThatClosesByItselfDoesNotSendAHalfTypedName() async throws {
        let shop = Shop()
        defer { shop.window.window?.close() }
        let shell = try #require(shop.window.layout.panes.first)
        let pane = try await shop.openList()
        pane.beginRenaming(object("people"))
        let field = try #require(pane.renaming?.field)
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.insertText("acc", replacementRange: NSRange(location: NSNotFound, length: 0))
        shop.window.remove(shell)
        await settle()
        #expect(pane.renaming?.field === field && field.currentEditor() != nil && field.stringValue == "acc")
        #expect(!shop.calls.contains { $0.contains("RENAME") })
    }

    /// As when its shell ends: beside the list, and with the list in a split
    /// of its own that stays.
    @Test(arguments: [1, 2])
    func aPaneThatClosesByItselfDoesNotSendAHalfTypedName(_ shells: Int) async throws {
        let shop = Shop()
        defer { shop.window.window?.close() }
        let pane = try await shop.openList()
        let tab = try #require(shop.window.layout.selected)
        let list = tab.activePane
        for _ in 0..<shells { shop.window.split(.horizontal) }
        let shell = try #require(shop.window.layout.selected?.panes.last)
        shop.window.window?.makeFirstResponder(pane.table)
        await waitUntil { shop.window.activePane === pane }
        #expect(shell != list && shop.window.activePane === pane)
        pane.beginRenaming(object("people"))
        let field = try #require(pane.renaming?.field)
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.insertText("acc", replacementRange: NSRange(location: NSNotFound, length: 0))
        shop.window.remove(shell)
        await settle()
        #expect(shop.window.layout.selected?.panes.count == shells)
        #expect(pane.renaming?.field === field && field.currentEditor() === editor && field.stringValue == "acc")
        #expect(!shop.calls.contains { $0.contains("RENAME") })

        // A click elsewhere still takes it.
        shop.window.window?.makeFirstResponder(pane.table)
        await waitUntil { names(pane) == ["acc", "orders", "visits"] }
        #expect(pane.renaming == nil && names(pane) == ["acc", "orders", "visits"])
    }

    @Test func itClosesWithItsDatabaseAndWithItsConnection() async throws {
        let shop = Shop()
        defer { shop.window.window?.close() }
        func isOpen(_ pane: TableListPane) -> Bool { shop.window.layout.panes.contains { shop.window.pane($0) === pane } }
        await shop.openTree()
        var pane = try await shop.openList()
        await shop.window.disconnect("s", database: "other")
        #expect(isOpen(pane))
        await shop.window.disconnect("s", database: "app")
        #expect(!isOpen(pane))
        pane = try await shop.openList()
        await shop.window.removeConnection("s")
        #expect(!isOpen(pane) && shop.store.saved.connection("s") == nil)
        #expect(shop.answers.told.last?.contains("The tabs open on it are closed.") == true)
    }

    @Test func theMenusShortcutsWorkOnTheSelectedTable() async throws {
        let shop = Shop()
        defer { shop.window.window?.close() }
        let pane = try await shop.openList()
        #expect(!pane.press(.delete))
        let reads = shop.calls.count { $0 == "tables shop" }
        #expect(pane.press(.refresh))
        await waitUntil { shop.calls.count { $0 == "tables shop" } > reads && pane.message == "3 tables" }
        pane.table.selectRowIndexes([0, 1], byExtendingSelection: false)
        #expect(!pane.press(.edit))
        pane.table.selectRowIndexes([0], byExtendingSelection: false)
        #expect(pane.press(.edit))
        #expect((shop.window.activePane as? TableDesignPane)?.model.place.table == "orders")
    }

    /// Rows are made when they are first drawn, and made again when scrolled
    /// back to: over the field, if nothing were done about it.
    @Test func theNameFieldStaysOverItsRow() async throws {
        let server = ListingServer()
        server.state.withLock { $0.tables = (100..<300).map { "t\($0)" } }
        let shop = Shop(server)
        defer { shop.window.window?.close() }
        let pane = try await shop.openList()
        pane.beginRenaming(object("t100"))
        let field = try #require(pane.renaming?.field)
        pane.view.window?.contentView?.layoutSubtreeIfNeeded()
        #expect(pane.table.rowView(atRow: 0, makeIfNecessary: false) != nil && pane.table.subviews.last === field)
        for row in [199, 0] {
            pane.table.scrollRowToVisible(row)
            pane.table.layoutSubtreeIfNeeded()
            #expect(pane.table.rowView(atRow: row, makeIfNecessary: true) != nil && pane.table.subviews.last === field)
        }
        #expect(field.currentEditor() != nil && pane.renaming != nil)
    }
}
