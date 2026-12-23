import AppKit
import Foundation
import Testing
import TTYrantKit
@testable import TTYrantUI

private final class NoSecrets: SecretStore {
    func secret(_ account: String) -> String? { nil }
    func setSecret(_ value: String?, for account: String) {}
}

/// Answers for the user, and counts what was asked.
@MainActor private final class Answers {
    var closing: QueryPrompts.Closing = .cancel
    var name: String?
    var replaces = false
    var asked: [String] = []
    var destinations: [QueryPrompts.Destination] = []

    var prompts: QueryPrompts {
        QueryPrompts(
            closing: { _, _ in
                self.asked.append("closing")
                return self.closing
            },
            saveAs: { start, _ in
                self.asked.append("saveAs")
                self.destinations.append(start)
                return self.name.map {
                    SavedQuery(connection: start.connection ?? "s", database: start.database ?? "app", name: $0)
                }
            },
            replace: { _, _ in
                self.asked.append("replace")
                return self.replaces
            },
            failed: { _, _ in self.asked.append("failed") })
    }
}

@MainActor
@Suite struct QuerySavingTests {
    private let folder: URL
    private let store: ConnectionStore
    private let answers = Answers()
    private let orders = SavedQuery(connection: "s", database: "app", name: "orders")

    init() {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        // Not started: only the queries beside the file are written.
        store = ConnectionStore(secrets: NoSecrets(), fileURL: folder.appendingPathComponent("connections.json"))
        store.save(SavedConnection(id: "s", name: "Local", driver: "postgres", values: ["dbname": "app"]))
    }

    private func pane(_ settings: [String: String]) -> QueryPane {
        // Typing would have it read names from a server, and this driver is a real one.
        var appearance = Appearance()
        appearance.databaseCompletes = false
        return QueryPane(settings: settings, appearance: appearance, connections: store)
    }

    private func type(_ text: String, in pane: QueryPane) throws {
        let editor = try #require(pane.keyView as? NSTextView)
        editor.insertText(text, replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
    }

    private func text(_ pane: QueryPane) -> String? { pane.savedSettings?["text"] }

    @Test func savingATabNeverSavedAsksForANameThenNoMore() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let pane = pane(["connection": "s", "text": "select 1"])
        #expect(pane.isEdited)
        #expect(!pane.save(answers.prompts))
        #expect(pane.file == nil)

        answers.name = "orders"
        #expect(pane.save(answers.prompts))
        #expect(answers.destinations.last?.connection == "s")
        #expect(answers.destinations.last?.database == "app")
        #expect(pane.file == orders)
        #expect(pane.title == "orders")
        #expect(store.queries.queries(connection: "s", database: "app") == [orders])

        answers.asked = []
        try type("select 2", in: pane)
        #expect(pane.isEdited && pane.title == "• orders")
        #expect(pane.save(answers.prompts))
        #expect(answers.asked.isEmpty)
        #expect(!pane.isEdited && pane.title == "orders")
        #expect(try store.queries.text(of: orders) == "select 2")
    }

    @Test func undoingBackToWhatTheFileHasIsNoChange() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try store.queries.save("select 1", as: orders)
        let pane = pane(["connection": "s", "text": "select 1", "unedited": "true"].merging(QueryPane.settings(for: orders)) { $1 })
        var changes = 0
        pane.onTitleChange = { changes += 1 }
        try type("select 2", in: pane)
        try type("select 3", in: pane)
        #expect(changes == 1)
        try type("select 1", in: pane)
        #expect(!pane.isEdited && changes == 2)
    }

    @Test func saveAsMovesTheTabToTheNewFileAndAsksBeforeReplacing() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let other = SavedQuery(connection: "s", database: "app", name: "other")
        try store.queries.save("select 1", as: orders)
        try store.queries.save("keep me", as: other)
        let pane = pane(["connection": "s", "text": "select 2"].merging(QueryPane.settings(for: orders)) { $1 })
        answers.name = "other"
        #expect(!pane.saveAs(answers.prompts))
        #expect(pane.file == orders)
        #expect(try store.queries.text(of: other) == "keep me")
        answers.replaces = true
        #expect(pane.saveAs(answers.prompts))
        #expect(pane.file == other)
        #expect(try store.queries.text(of: other) == "select 2")
        #expect(try store.queries.text(of: orders) == "select 1")
    }

    @Test func aFileChangedByAnotherIsNotOverwrittenUnasked() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try store.queries.save("select 1", as: orders)
        let pane = pane(["connection": "s", "text": "mine"].merging(QueryPane.settings(for: orders)) { $1 })
        try store.queries.save("theirs", as: orders)
        #expect(!pane.save(answers.prompts))
        #expect(answers.asked == ["replace"])
        #expect(try store.queries.text(of: orders) == "theirs")
    }

    @Test func aRestoredTabRemembersItsFileAndItsChanges() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try store.queries.save("select 1", as: orders)
        let settings = ["connection": "s", "text": "select 1", "unedited": "true"].merging(QueryPane.settings(for: orders)) { $1 }
        let clean = pane(try #require(pane(settings).savedSettings))
        #expect(clean.file == orders && !clean.isEdited)

        try type("select 2", in: clean)
        let saved = try #require(clean.savedSettings)
        let edited = pane(saved)
        #expect(edited.file == orders && edited.isEdited && text(edited) == "select 2")

        // One with nothing to lose shows the file as it is now.
        try store.queries.save("select 3", as: orders)
        let followed = pane(settings)
        #expect(text(followed) == "select 3" && !followed.isEdited)
        // Its file gone, the text left is all there is of it.
        try FileManager.default.removeItem(at: #require(store.queries.files).url(orders))
        let orphan = pane(settings)
        #expect(orphan.isEdited && text(orphan) == "select 1")
    }

    @Test func closingAsksOnlyWhenTextWouldBeLost() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(pane(["connection": "s", "text": " \n"]).offerToSave(answers.prompts))
        // What the app wrote, as a table's first rows.
        #expect(pane(["connection": "s", "text": "select *", "unedited": "true"]).offerToSave(answers.prompts))
        #expect(answers.asked.isEmpty)

        let edited = pane(["connection": "s", "text": "select 1"])
        #expect(!edited.offerToSave(answers.prompts))
        answers.closing = .dontSave
        #expect(edited.offerToSave(answers.prompts))
        #expect(edited.file == nil)
        // A save called off keeps the tab.
        answers.closing = .save
        #expect(!edited.offerToSave(answers.prompts))
        answers.name = "orders"
        #expect(edited.offerToSave(answers.prompts))
        #expect(try store.queries.text(of: orders) == "select 1")
    }

    /// A name that cannot be written, longer than the disk allows.
    @Test func aSaveThatFailsSaysSoAndKeepsTheTab() {
        defer { try? FileManager.default.removeItem(at: folder) }
        let pane = pane(["connection": "s", "text": "select 1"])
        answers.name = String(repeating: "x", count: 300)
        answers.closing = .save
        #expect(!pane.offerToSave(answers.prompts))
        #expect(answers.asked == ["closing", "saveAs", "failed"])
        #expect(pane.file == nil && pane.isEdited)
    }

    @Test func aWindowAsksBeforeATabOrTheWindowCloses() throws {
        let app = AppDelegate()
        let controller = TerminalWindowController(app: app)
        controller.queryPrompts = answers.prompts
        // The terminal's shell may still be running its startup files.
        controller.confirm = { _, _, _ in true }
        controller.newTab(directory: nil)
        let pane = controller.newQueryTab()
        try type("select 1", in: pane)
        let window = try #require(controller.window)
        controller.closeActivePane()
        #expect(controller.activePane === pane)
        #expect(!controller.windowShouldClose(window))
        #expect(answers.asked == ["closing", "closing"])

        // Asked about while out of view, it is shown.
        controller.selectTab(offset: 1)
        #expect(controller.activePane !== pane)
        #expect(!controller.windowShouldClose(window))
        #expect(controller.activePane === pane)

        answers.closing = .dontSave
        controller.closeActivePane()
        #expect(controller.activePane !== pane)
        window.close()
    }

    @Test func saveAsAsksForWhatTheTabDoesNotSay() {
        defer { try? FileManager.default.removeItem(at: folder) }
        let known = SaveQueryForm(.init(connection: "s", database: "app", name: "orders"), store: store)
        #expect(known.query == orders && known.problem == nil)
        // On no saved connection: the first is picked, with its own database.
        let unknown = SaveQueryForm(.init(connection: nil, database: nil, name: "orders"), store: store)
        #expect(unknown.query == orders && unknown.problem == nil)
        unknown.nameField.stringValue = " a/b "
        #expect(unknown.problem != nil)
        store.save(SavedConnection(id: "t", name: "Bare", driver: "postgres"))
        let bare = SaveQueryForm(.init(connection: "t", database: nil, name: "orders"), store: store)
        #expect(bare.problem == "Say which database it is for.")
    }
}
