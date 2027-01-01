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

/// A server with the tables `orders` and `taken`, which it can rename.
private struct RenamingServer: DatabaseDriver {
    struct State {
        var tables = ["orders", "taken"]
        var ran: [String] = []
        /// Reading the catalog waits while this is set.
        var holdsCatalog = false
        /// Called when a connection is made.
        var onConnect: (@Sendable () async -> Void)?
        /// What the connection says of a new name.
        var warning: String?
        /// Called while the statement runs.
        var onRun: (@Sendable () async -> Void)?
    }
    let state = OSAllocatedUnfairLock(initialState: State())
    let id = "fake"
    let name = "Fake"
    let dialect = SQLDialect(keywords: ["select"])
    let connectionFields = [ConnectionField(id: "db", label: "Database")]
    let databaseField: String? = "db"
    let capabilities = DriverCapabilities(canDesignTables: true)

    func connect(_ settings: ConnectionSettings) async throws -> any DatabaseConnection {
        await state.withLock { $0.onConnect }?()
        return Connection(database: settings["db"] ?? "app", server: self)
    }

    struct Connection: DatabaseConnection {
        let summary = "Fake"
        let database: String?
        let server: RenamingServer

        func run(_ sql: String, rowLimit: Int) async throws -> [QueryResult] {
            await server.state.withLock { $0.onRun }?()
            try server.state.withLock { state in
                state.ran.append(sql)
                let words = sql.split(separator: " ").map(String.init)
                let (old, new) = (words[2].replacingOccurrences(of: "shop.", with: ""), words[5])
                if state.tables.contains(new) { throw DatabaseError(kind: .query, message: "\(new) is taken") }
                state.tables = state.tables.map { $0 == old ? new : $0 }
            }
            return []
        }
        func cancel() {}
        func databases() async throws -> [String] { ["app"] }
        func catalog() async throws -> [CatalogNode] {
            while server.state.withLock({ $0.holdsCatalog }) { try? await Task.sleep(for: .milliseconds(5)) }
            let columns = [CatalogNode(name: "id", kind: "column")]
            let tables = server.state.withLock { $0.tables }
            return [CatalogNode(name: "shop", kind: "schema", children: tables.map { .init(name: $0, kind: "table", children: columns) })]
        }
        func describe(_ table: CatalogObject) async throws -> TableDescription {
            guard server.state.withLock({ $0.tables.contains(table.name) }) else {
                throw DatabaseError(kind: .query, message: "no \(table.name)")
            }
            return TableDescription(columns: [.init(name: "id", type: "int")])
        }
        func ddl(for object: CatalogObject) async throws -> String { "" }
        func warning(renaming object: CatalogObject, to name: String) async throws -> String? { server.state.withLock { $0.warning } }
        func close() async {}
    }
}

/// Rename in a table's context menu, in a window.
@MainActor
@Suite struct RenameTableTests {
    @MainActor private final class Answers { var told: [String] = [] }

    private let server = RenamingServer()
    private let store: ConnectionStore
    private let app: AppDelegate
    private let window: TerminalWindowController
    private let answers = Answers()
    private let orders = CatalogObject(kind: .table, schema: "shop", name: "orders")
    private let folder = "s/app/shop/Tables"

    init() {
        store = ConnectionStore(registry: DriverRegistry([server]), secrets: NoSecrets(), fileURL: nil)
        store.save(SavedConnection(id: "s", name: "Local", driver: "fake", values: ["db": "app"]))
        app = AppDelegate(connections: store)
        window = TerminalWindowController(app: app)
        let answers = answers
        window.queryPrompts.failed = { answers.told.append("\($0) \($1)") }
        window.newTab(directory: nil)
    }

    private var model: ConnectionsPanelModel { window.connectionsModel }
    private var ran: [String] { server.state.withLock { $0.ran } }
    private var tables: [String] {
        model.rows.compactMap { if case .object(let node) = $0.content { node.name } else { nil } }
    }

    private func wait(_ location: SourceLocation = #_sourceLocation, _ condition: () -> Bool) async {
        await waitUntil(condition)
        #expect(condition(), sourceLocation: location)
    }

    private func openTree() async {
        store.connect("s")
        await wait { if case .connected = store.state("s") { true } else { false } }
        store.loadCatalog("s", database: "app")
        await wait { if case .loaded? = store.catalog("s", database: "app") { true } else { false } }
        model.expanded = ["s/app", "s/app/shop", folder, "\(folder)/orders"]
        #expect(tables == ["orders", "taken"])
    }

    /// Picks Rename, types a name and presses Return.
    private func rename(to name: String) throws {
        let row = try #require(model.rows.first { $0.id == "\(folder)/orders" })
        model.beginRenaming(row, orders)
        model.renaming?.name = name
        model.finishRenaming(try #require(model.renaming).id, .return)
        #expect(model.renaming == nil)
    }

    private func design() async throws -> TableDesignModel {
        window.openDesign("s", database: "app", of: orders)
        let design = try #require(window.activePane as? TableDesignPane).model
        design.loadIfNeeded()
        await wait { design.phase == .ready }
        return design
    }

    @Test func theTreeHasTheNewNameBeforeItIsReadAgain() async throws {
        defer { window.window?.close() }
        await openTree()
        server.state.withLock { $0.holdsCatalog = true }
        try rename(to: " sales ")
        await wait { tables == ["sales", "taken"] }
        #expect(ran == ["ALTER TABLE shop.orders RENAME TO sales"])
        // Still selected, and still open.
        await wait { model.selected == "\(folder)/sales" }
        #expect(model.rows.contains { $0.id == "\(folder)/sales/id" })
        server.state.withLock { $0.holdsCatalog = false }
        try? await Task.sleep(for: .milliseconds(50))
        #expect(tables == ["sales", "taken"] && answers.told.isEmpty)
    }

    @Test func aRefusedNameLeavesTheTableAndSaysWhy() async throws {
        defer { window.window?.close() }
        await openTree()
        let design = try await design()
        try rename(to: "taken")
        await wait { !answers.told.isEmpty }
        #expect(answers.told == ["“orders” could not be renamed. taken is taken"])
        #expect(tables == ["orders", "taken"] && design.place.table == "orders" && model.selected == "\(folder)/orders")
    }

    @Test(arguments: [false, true])
    func aWarningIsAskedAbout(goesOn: Bool) async throws {
        defer { window.window?.close() }
        await openTree()
        server.state.withLock { $0.warning = "reader@% loses it." }
        var (asked, mainQueueRan) = ([String](), false)
        window.queryPrompts.rename = { question, warning in
            asked.append("\(question) \(warning)")
            // As a dialog runs the run loop: the main queue has to go on.
            DispatchQueue.main.async { MainActor.assumeIsolated { mainQueueRan = true } }
            let end = Date(timeIntervalSinceNow: 2)
            while !mainQueueRan, Date() < end { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
            return goesOn
        }
        #expect(await window.rename("s", database: "app", orders, to: "sales") == goesOn)
        #expect(asked == ["Rename “orders” to “sales”? reader@% loses it."] && mainQueueRan)
        #expect(ran == (goesOn ? ["ALTER TABLE shop.orders RENAME TO sales"] : []))
        #expect(tables == [goesOn ? "sales" : "orders", "taken"] && answers.told.isEmpty)
    }

    /// The designer can be edited while the question is there.
    @Test func changesMadeDuringTheQuestionStopIt() async throws {
        defer { window.window?.close() }
        await openTree()
        let design = try await design()
        server.state.withLock { $0.warning = "reader@% loses it." }
        window.queryPrompts.rename = { _, _ in
            design.addColumn()
            return true
        }
        #expect(await !window.rename("s", database: "app", orders, to: "sales"))
        #expect(ran.isEmpty && answers.told.count == 1 && answers.told[0].contains("designer tab"))
    }

    @Test func aDesignerFollowsAndAQueryKeepsItsText() async throws {
        defer { window.window?.close() }
        await openTree()
        window.newQueryTab(connection: "s", database: "app", schema: "shop", text: "select * from orders", runs: false)
        let query = try #require(window.activePane as? QueryPane)
        let design = try await design()
        #expect(await window.rename("s", database: "app", orders, to: "sales"))
        #expect(design.place.table == "sales" && design.name == "sales")
        await wait { design.phase == .ready }
        #expect(design.design.table.name == "sales" && !design.isEdited)
        #expect((query.keyView as? NSTextView)?.string == "select * from orders")
    }

    /// Whether the changes were there first or came while it connected.
    @Test(arguments: [false, true])
    func changesNotAppliedStopIt(whileConnecting: Bool) async throws {
        defer { window.window?.close() }
        await openTree()
        let design = try await design()
        if whileConnecting {
            server.state.withLock { $0.onConnect = { await MainActor.run { design.addColumn() } } }
        } else {
            design.addColumn()
        }
        #expect(await !window.rename("s", database: "app", orders, to: "sales"))
        #expect(ran.isEmpty && design.isEdited && design.place.table == "orders")
        #expect(answers.told.count == 1 && answers.told[0].contains("designer tab"))
    }

    /// Changes made while the statement ran stay in view, but cannot be applied.
    @Test func changesMadeWhileItRunsAreKeptButLocked() async throws {
        defer { window.window?.close() }
        await openTree()
        let design = try await design()
        server.state.withLock { $0.onRun = { await MainActor.run { design.addColumn() } } }
        #expect(await window.rename("s", database: "app", orders, to: "sales"))
        #expect(design.place.table == "sales" && design.isEdited && !design.canReview && design.wasRenamedInEdit)
    }
    /// The tree's name field with "acc" typed in it.
    private func typeHalfAName() async throws -> NSTextField {
        let panel = TerminalWindowController.connectionsPanel
        if !window.layout.isShowing(panel) { window.togglePanel(panel) }
        await openTree()
        model.beginRenaming(try #require(model.rows.first { $0.id == "\(folder)/orders" }), orders)
        func editor() -> NSTextView? { window.window?.firstResponder as? NSTextView }
        await wait { editor()?.delegate is NSTextField }
        let typing = try #require(editor())
        typing.selectAll(nil)
        typing.insertText("acc", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(model.renaming?.name == "acc")
        return try #require(typing.delegate as? NSTextField)
    }

    enum Closing: CaseIterable { case tabBehind, tabOnShow, otherPane, activePane }

    /// As when its shell ends.
    @Test(arguments: Closing.allCases)
    func aTabOrPaneThatClosesByItselfLeavesAHalfTypedName(_ closing: Closing) async throws {
        defer { window.window?.close() }
        let first = try #require(window.layout.panes.first)
        if closing == .tabBehind || closing == .tabOnShow { window.newTab(directory: nil) } else { window.split(.horizontal) }
        let active = try #require(window.layout.selected?.activePane)
        #expect(active != first)
        let field = try await typeHalfAName()
        window.remove(closing == .tabBehind || closing == .otherPane ? first : active)
        #expect(window.layout.panes.count == 1)
        try? await Task.sleep(for: .milliseconds(200))
        #expect(field.currentEditor() != nil && field.stringValue == "acc" && model.renaming?.name == "acc")
        #expect(ran.isEmpty)
    }

    @Test func aClickElsewhereTakesTheName() async throws {
        defer { window.window?.close() }
        _ = try await typeHalfAName()
        window.window?.makeFirstResponder(window.activePane?.keyView)
        await wait { ran == ["ALTER TABLE shop.orders RENAME TO acc"] }
        #expect(model.renaming == nil)
    }

    @Test(arguments: [false, true])
    func theNextPaneGetsTheKeyboardOfOneThatCloses(inATabOfItsOwn: Bool) throws {
        defer { window.window?.close() }
        if inATabOfItsOwn { window.newTab(directory: nil) } else { window.split(.horizontal) }
        let active = try #require(window.layout.selected?.activePane)
        #expect(window.window?.firstResponder === window.activePane?.keyView)
        window.remove(active)
        #expect(window.window?.firstResponder === window.activePane?.keyView && window.layout.panes.count == 1)
    }
}
