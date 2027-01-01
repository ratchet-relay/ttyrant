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

/// A server with a view and two functions that share a name, which it can rename.
private struct ObjectServer: DatabaseDriver {
    struct State {
        var view = "late"
        var function = "sum"
        var ran: [String] = []
        /// What the connection writes for a renaming instead of the driver.
        var script: String?
        /// Called while the statement runs.
        var onRun: (@Sendable () async -> Void)?
    }
    let state = OSAllocatedUnfairLock(initialState: State())
    let id = "fake"
    let name = "Fake"
    let dialect = SQLDialect(keywords: ["select"])
    let connectionFields = [ConnectionField(id: "db", label: "Database")]
    let databaseField: String? = "db"
    let capabilities = DriverCapabilities(
        replaceableKinds: [.view], renamableKinds: [.table, .view, .function], canEditRoutines: true, hasOverloads: true)

    func connect(_ settings: ConnectionSettings) async throws -> any DatabaseConnection {
        Connection(database: settings["db"] ?? "app", server: self)
    }

    struct Connection: DatabaseConnection {
        let summary = "Fake"
        let database: String?
        let server: ObjectServer

        func run(_ sql: String, rowLimit: Int) async throws -> [QueryResult] {
            await server.state.withLock { $0.onRun }?()
            try server.state.withLock { state in
                state.ran.append(sql)
                let new = sql.split(separator: " ").last.map(String.init) ?? ""
                if new == "taken" { throw DatabaseError(kind: .query, message: "taken is taken") }
                if sql.contains("VIEW") { state.view = new } else if sql.contains("(a int)") { state.function = new }
            }
            return []
        }
        func cancel() {}
        func databases() async throws -> [String] { ["app"] }
        func catalog() async throws -> [CatalogNode] {
            let (view, function) = server.state.withLock { ($0.view, $0.function) }
            return [CatalogNode(name: "shop", kind: "schema", children: [
                .init(name: view, kind: "view", children: [.init(name: "id", kind: "column")]),
                .init(name: function, kind: "function", signature: "a int"), .init(name: "sum", kind: "function", signature: "a text"),
                .init(name: "load", kind: "procedure", signature: ""),
            ])]
        }
        func describe(_ table: CatalogObject) async throws -> TableDescription { TableDescription(columns: []) }
        func ddl(for object: CatalogObject) async throws -> String { "create function shop.\(object.name)(\(object.signature ?? ""))" }
        func viewDefinition(of view: CatalogObject) async throws -> ViewDefinition {
            guard view.name == server.state.withLock({ $0.view }) else { throw DatabaseError(kind: .query, message: "no \(view.name)") }
            return ViewDefinition(head: "REPLACE \(view.name)", query: "SELECT 1")
        }
        func script(renaming object: CatalogObject, to name: String) async throws -> String? { server.state.withLock { $0.script } }
        func close() async {}
    }
}

/// Rename in the context menu of a view or a function, in a window.
@MainActor
@Suite struct RenameObjectTests {
    @MainActor private final class Answers { var told: [String] = [] }

    private let server = ObjectServer()
    private let store: ConnectionStore
    private let app: AppDelegate
    private let window: TerminalWindowController
    private let answers = Answers()
    private let view = CatalogObject(kind: .view, schema: "shop", name: "late")
    private let function = CatalogObject(kind: .function, schema: "shop", name: "sum", signature: "a int")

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

    private func wait(_ location: SourceLocation = #_sourceLocation, _ condition: () -> Bool) async {
        await waitUntil(condition)
        #expect(condition(), sourceLocation: location)
    }

    private func openTree() async {
        store.connect("s")
        await wait { if case .connected = store.state("s") { true } else { false } }
        store.loadCatalog("s", database: "app")
        await wait { if case .loaded? = store.catalog("s", database: "app") { true } else { false } }
        model.expanded = ["s/app", "s/app/shop", "s/app/shop/Views", "s/app/shop/Functions"]
    }

    /// Picks Rename, types a name and presses Return.
    private func rename(_ path: String, to name: String) throws {
        let row = try #require(model.rows.first { $0.id == path })
        let item = try #require(model.menu(for: row).joined().first { $0.title == "Rename" })
        guard case .perform(let perform) = item.action else { return }
        perform()
        model.renaming?.name = name
        model.finishRenaming(try #require(model.renaming).id, .return)
    }

    private func viewTab() async throws -> QueryPane {
        window.editView("s", database: "app", view)
        await wait { (window.activePane as? QueryPane)?.viewTab != nil }
        return try #require(window.activePane as? QueryPane)
    }

    private func routineTab(_ routine: CatalogObject) async throws -> RoutineModel {
        window.openRoutine("s", database: "app", routine)
        let tab = try #require(window.activePane as? RoutinePane).model
        tab.loadIfNeeded()
        await wait { tab.phase == .ready }
        return tab
    }

    private func edit(_ pane: QueryPane) {
        (pane.keyView as? NSTextView)?.insertText("select 2", replacementRange: NSRange(location: 0, length: 0))
    }

    @Test func aViewAndItsTabTakeTheName() async throws {
        defer { window.window?.close() }
        await openTree()
        let tab = try await viewTab()
        try rename("s/app/shop/Views/late", to: "early")
        await wait { model.selected == "s/app/shop/Views/early" && tab.viewTab?.definition != nil && tab.viewTab?.name == "early" }
        #expect(ran == ["ALTER VIEW shop.late RENAME TO early"] && answers.told.isEmpty)
        // Saving it does not make the old one again.
        #expect(tab.viewTab?.definition?.head == "REPLACE early" && tab.title == "early" && !tab.isEdited)
    }

    @Test func oneOfTwoFunctionsOfANameIsRenamed() async throws {
        defer { window.window?.close() }
        await openTree()
        let other = try await routineTab(CatalogObject(kind: .function, schema: "shop", name: "sum", signature: "a text"))
        let tab = try await routineTab(function)
        try rename("s/app/shop/Functions/function sum(a int)", to: "total")
        await wait { model.selected == "s/app/shop/Functions/function total(a int)" && tab.name == "total" && tab.phase == .ready }
        #expect(ran == ["ALTER FUNCTION shop.sum(a int) RENAME TO total"])
        #expect(tab.text == "create function shop.total(a int)" && !tab.isEdited && other.name == "sum")
        #expect(model.rows.contains { $0.id == "s/app/shop/Functions/function sum(a text)" })
    }

    @Test func itIsOfferedOnlyWhereTheServerCan() async throws {
        defer { window.window?.close() }
        await openTree()
        let row = try #require(model.rows.first { $0.id == "s/app/shop/Functions/procedure load()" })
        #expect(!model.menu(for: row).joined().contains { $0.title == "Rename" })
    }

    @Test func theConnectionsOwnScriptIsRun() async throws {
        defer { window.window?.close() }
        server.state.withLock { $0.script = "all of it VIEW early" }
        #expect(await window.rename("s", database: "app", view, to: "early"))
        #expect(ran == ["all of it VIEW early"])
    }

    @Test func aRefusedNameLeavesAllAsItWas() async throws {
        defer { window.window?.close() }
        await openTree()
        let tab = try await viewTab()
        #expect(await !window.rename("s", database: "app", view, to: "taken"))
        #expect(answers.told == ["“late” could not be renamed. taken is taken"])
        #expect(tab.viewTab?.name == "late" && tab.viewTab?.definition?.head == "REPLACE late")
        #expect(model.rows.contains { $0.id == "s/app/shop/Views/late" })
    }

    @Test func changesNotSavedStopIt() async throws {
        defer { window.window?.close() }
        await openTree()
        edit(try await viewTab())
        #expect(await !window.rename("s", database: "app", view, to: "early"))
        try await routineTab(function).text += " -- mine"
        #expect(await !window.rename("s", database: "app", function, to: "total"))
        #expect(ran.isEmpty && answers.told.count == 2 && answers.told.allSatisfy { $0.contains("not saved") })
    }

    /// MySQL can keep a view made as `LATE` as `late`, and its tab goes by what was typed.
    @Test func aTabThatHasTheNameInAnotherCaseIsFound() async throws {
        defer { window.window?.close() }
        await openTree()
        let tab = try await viewTab()
        tab.viewWasRenamed(to: "LATE")
        edit(tab)
        #expect(await !window.rename("s", database: "app", view, to: "early"))
        #expect(ran.isEmpty && answers.told.first?.contains("not saved") == true)
        // Where the two are not one, each has its own.
        server.state.withLock { $0.function = "LATE" }
        store.reread("s", database: "app")
        await wait { model.rows.contains { $0.id.contains("LATE") } }
        #expect(await window.rename("s", database: "app", view, to: "early"))
        #expect(tab.viewTab?.name == "LATE")
    }

    @Test func changesMadeWhileItRunsAreKept() async throws {
        defer { window.window?.close() }
        await openTree()
        let (pane, routine) = (try await viewTab(), try await routineTab(function))
        server.state.withLock { $0.onRun = { await MainActor.run { self.edit(pane); routine.text += " -- mine" } } }
        #expect(await window.rename("s", database: "app", view, to: "early"))
        #expect(pane.viewTab?.name == "early" && pane.viewTab?.definition == nil && pane.isEdited)
        routine.load()
        await wait { routine.phase == .ready }
        #expect(await window.rename("s", database: "app", function, to: "total"))
        #expect(routine.name == "total" && routine.text.hasSuffix("-- mine") && routine.notice?.isWarning == true)
        // Saving would make the old one again.
        routine.review()
        #expect(routine.problem != nil)
    }
}
