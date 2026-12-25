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

/// Keeps what was run on it, each after the database it ran on.
private struct RecordingServer: DatabaseDriver {
    let ran = OSAllocatedUnfairLock(initialState: [String]())
    let id = "fake"
    let name = "Fake"
    let dialect = SQLDialect(keywords: ["select"])
    let connectionFields = [ConnectionField(id: "db", label: "Database")]
    let databaseField: String? = "db"

    func connect(_ settings: ConnectionSettings) async throws -> any DatabaseConnection {
        Connection(database: settings["db"] ?? "app", server: self)
    }

    actor Connection: DatabaseConnection {
        nonisolated let summary = "Fake"
        nonisolated let database: String?
        let server: RecordingServer

        init(database: String, server: RecordingServer) {
            self.database = database
            self.server = server
        }
        func run(_ sql: String, rowLimit: Int) async throws -> [QueryResult] {
            server.ran.withLock { $0.append("\(database ?? ""): \(sql)") }
            return []
        }
        nonisolated func cancel() {}
        func databases() async throws -> [String] { ["app", "other"] }
        func catalog() async throws -> [CatalogNode] { [] }
        func describe(_ table: CatalogObject) async throws -> TableDescription { TableDescription(columns: []) }
        func ddl(for object: CatalogObject) async throws -> String { "" }
        func close() async {}
    }
}

/// What the menu of a saved query does, in a window.
@MainActor
@Suite struct SavedQueryActionsTests {
    @MainActor private final class Answers {
        var confirms = true
        var asked: [String] = []
    }

    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let server = RecordingServer()
    private let store: ConnectionStore
    private let app: AppDelegate
    private let window: TerminalWindowController
    private let answers = Answers()
    private let orders = SavedQuery(connection: "s", database: "app", name: "orders")

    init() throws {
        store = ConnectionStore(
            registry: DriverRegistry([server]), secrets: NoSecrets(), fileURL: folder.appendingPathComponent("connections.json"))
        store.save(SavedConnection(id: "s", name: "Local", driver: "fake", values: ["db": "app"]))
        store.save(SavedConnection(id: "t", name: "Else", driver: "fake", values: ["db": "other"]))
        let trash = folder.appendingPathComponent("trash", isDirectory: true)
        store.queries.moveToTrash = { url in
            try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: url, to: trash.appendingPathComponent(url.lastPathComponent))
        }
        try store.queries.save("select 1", as: orders)
        app = AppDelegate(connections: store)
        window = TerminalWindowController(app: app)
        let answers = answers
        window.queryPrompts.failed = { title, _ in answers.asked.append("failed \(title)") }
        window.confirm = { question, detail, _ in
            answers.asked.append("\(question) \(detail)")
            return answers.confirms
        }
        window.newTab(directory: nil)
    }

    private func finish() {
        window.window?.close()
        try? FileManager.default.removeItem(at: folder)
    }

    private var listed: [String] { store.queries.queries(connection: "s", database: "app").map(\.name) }
    private var ran: [String] { server.ran.withLock { $0 } }
    private var tabs: [QueryPane] { window.layout.panes.compactMap { window.pane($0) as? QueryPane } }

    private func finishRenaming(_ end: ConnectionsPanelModel.RenameEnd) {
        let model = window.connectionsModel
        if let id = model.renaming?.id { model.finishRenaming(id, end) }
    }

    private func waitToRun(_ pane: QueryPane, _ location: SourceLocation = #_sourceLocation) async {
        await waitUntil { !pane.isBusy }
        #expect(!pane.isBusy, sourceLocation: location)
    }

    @Test func runOpensTheQueryAndRunsAllOfItInOneTab() async throws {
        defer { finish() }
        window.runSavedQuery(orders)
        let pane = try #require(window.activePane as? QueryPane)
        await waitToRun(pane)
        #expect(pane.file == orders && ran == ["app: select 1"])

        // Open already: the same tab, with what was typed there, and not only
        // what is selected.
        let editor = try #require(pane.keyView as? NSTextView)
        editor.insertText("select 2", replacementRange: NSRange(location: 0, length: 8))
        editor.setSelectedRange(NSRange(location: 0, length: 6))
        window.runSavedQuery(orders)
        await waitToRun(pane)
        #expect(ran == ["app: select 1", "app: select 2"])
        #expect(tabs.count == 1 && answers.asked.isEmpty)
    }

    /// As a macro's query does, wherever the cursor starts.
    @Test func aTabOpenedToRunRunsAllOfItsText() async {
        defer { finish() }
        let pane = window.newQueryTab(connection: orders.connection, database: "app", text: "select 1;\nselect 2;", runs: true)
        await waitToRun(pane)
        #expect(ran == ["app: select 1;\nselect 2;"])
    }

    @Test func runAsksWhenTheTabHasMovedElsewhere() async throws {
        defer { finish() }
        let pane = try #require(window.openSavedQuery(orders))
        pane.choose(connection: "t")
        await waitToRun(pane)
        answers.confirms = false
        window.runSavedQuery(orders)
        #expect(answers.asked.count == 1 && !pane.isBusy && ran.isEmpty)
        answers.confirms = true
        window.runSavedQuery(orders)
        await waitToRun(pane)
        #expect(ran == ["other: select 1"])
    }

    @Test func aRenamedQueryKeepsItsTabAndItsChanges() throws {
        defer { finish() }
        let pane = try #require(window.openSavedQuery(orders))
        (pane.keyView as? NSTextView)?.insertText("select 2", replacementRange: NSRange(location: 0, length: 8))
        let model = window.connectionsModel
        model.beginRenaming(orders)
        model.renaming?.name = " late "
        finishRenaming(.escape)
        #expect(listed == ["orders"] && model.renaming == nil)

        model.beginRenaming(orders)
        model.renaming?.name = " late "
        finishRenaming(.return)
        #expect(listed == ["late"] && model.renaming == nil)
        #expect(pane.title == "• late")
        #expect(window.connectionsModel.selected == "s/app//Queries/late")
        #expect(pane.save(window.queryPrompts))
        #expect(listed == ["late"] && answers.asked.isEmpty)
    }

    @Test func aNameThatIsTakenIsRefused() throws {
        defer { finish() }
        let other = SavedQuery(connection: "s", database: "app", name: "other")
        try store.queries.save("keep me", as: other)
        #expect(store.queries.problem(renaming: orders, to: "other") != nil)
        #expect(store.queries.problem(renaming: orders, to: "a/b") != nil)
        #expect(store.queries.problem(renaming: orders, to: "orders") == nil)
        let model = window.connectionsModel
        model.beginRenaming(orders)
        model.renaming?.name = "other"
        finishRenaming(.return)
        #expect(answers.asked == ["failed “orders” could not be renamed."])
        // Still typing after Return; not after a click elsewhere.
        #expect(model.renaming?.name == "other")
        finishRenaming(.leaving)
        #expect(model.renaming == nil && listed == ["orders", "other"])
        #expect(try store.queries.text(of: other) == "keep me")
    }

    @Test func leavingTheFieldForAnotherRowKeepsThatRowSelected() {
        defer { finish() }
        let model = window.connectionsModel
        model.beginRenaming(orders)
        model.renaming?.name = "late"
        model.selected = "t"
        finishRenaming(.leaving)
        #expect(listed == ["late"] && model.selected == "t")
    }

    @Test func aDuplicateIsListedAndSelected() {
        defer { finish() }
        window.duplicateSavedQuery(orders)
        #expect(listed == ["orders", "orders copy"])
        #expect(window.connectionsModel.selected == "s/app//Queries/orders copy")
        #expect(tabs.isEmpty)
    }

    @Test func deleteAsksAndLeavesTheTabItsText() throws {
        defer { finish() }
        let pane = try #require(window.openSavedQuery(orders))
        answers.confirms = false
        window.deleteSavedQuery(orders)
        #expect(listed == ["orders"] && pane.file == orders)

        answers.confirms = true
        window.deleteSavedQuery(orders)
        #expect(answers.asked.last?.contains("moved to the Trash. The tab it is open in keeps the text.") == true)
        #expect(listed.isEmpty)
        #expect(pane.file == nil && pane.isEdited && pane.savedSettings?["text"] == "select 1")
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("trash/orders.sql").path))
    }

    /// Gone in Finder meanwhile: each says so, and the row goes.
    @Test func aQueryWhoseFileIsGoneIsNoLongerListed() throws {
        defer { finish() }
        for act in [window.duplicateSavedQuery, window.deleteSavedQuery] {
            try store.queries.save("select 1", as: orders)
            try FileManager.default.removeItem(at: #require(store.queries.files).url(orders))
            #expect(listed == ["orders"])
            act(orders)
            #expect(listed.isEmpty)
        }
        #expect(answers.asked.filter { $0.hasPrefix("failed") }.count == 2)
    }
}
