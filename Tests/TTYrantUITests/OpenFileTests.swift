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

/// Keeps what was run on it, and how often it was connected to.
private struct RecordingServer: DatabaseDriver {
    let ran = OSAllocatedUnfairLock(initialState: [String]())
    let id = "fake"
    let name = "Fake"
    let dialect = SQLDialect(keywords: ["select"])
    let connectionFields = [ConnectionField(id: "db", label: "Database")]
    let databaseField: String? = "db"

    func connect(_ settings: ConnectionSettings) async throws -> any DatabaseConnection {
        ran.withLock { $0.append("connect") }
        return Connection(server: self)
    }

    actor Connection: DatabaseConnection {
        nonisolated let summary = "Fake"
        nonisolated let database: String? = "app"
        let server: RecordingServer

        init(server: RecordingServer) { self.server = server }
        func run(_ sql: String, rowLimit: Int) async throws -> [QueryResult] {
            server.ran.withLock { $0.append(sql) }
            return []
        }
        nonisolated func cancel() {}
        func databases() async throws -> [String] { ["app"] }
        func catalog() async throws -> [CatalogNode] { [] }
        func describe(_ table: CatalogObject) async throws -> TableDescription { TableDescription(columns: []) }
        func ddl(for object: CatalogObject) async throws -> String { "" }
        func close() async {}
    }
}

/// A SQL file from anywhere on the disk, in a query tab.
@MainActor
@Suite struct OpenFileTests {
    @MainActor private final class Answers {
        var closing: QueryPrompts.Closing = .cancel
        var replaces = false
        var chosen: URL?
        var asked: [String] = []
        var said: [String] = []
        var saveAsName: String?
    }

    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let server = RecordingServer()
    private let store: ConnectionStore
    private let app: AppDelegate
    private let window: TerminalWindowController
    private let answers = Answers()

    init() throws {
        store = ConnectionStore(
            registry: DriverRegistry([server]), secrets: NoSecrets(), fileURL: folder.appendingPathComponent("connections.json"))
        store.save(SavedConnection(id: "s", name: "Local", driver: "fake", values: ["db": "app"]))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        app = AppDelegate(connections: store)
        window = TerminalWindowController(app: app)
        let answers = answers
        window.confirm = { _, _, _ in true }
        window.queryPrompts.chooseFile = {
            answers.asked.append("choose")
            return answers.chosen
        }
        window.queryPrompts.closing = { title, hasFile in
            answers.asked.append("closing \(title) \(hasFile)")
            return answers.closing
        }
        window.queryPrompts.replace = { _, _ in
            answers.asked.append("replace")
            return answers.replaces
        }
        window.queryPrompts.saveAs = { start, _, _, _ in
            answers.saveAsName = start.name
            return SavedQuery(connection: "s", database: "app", name: start.name)
        }
        window.queryPrompts.failed = { title, detail in
            answers.asked.append("failed")
            answers.said = [title, detail]
        }
    }

    private func finish() {
        answers.closing = .dontSave
        window.window?.close()
        try? FileManager.default.removeItem(at: folder)
    }

    private func write(_ text: String, _ name: String = "report.sql") throws -> URL {
        let url = folder.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        return url
    }

    private func type(_ text: String, in pane: QueryPane) throws {
        let editor = try #require(pane.keyView as? NSTextView)
        editor.insertText(text, replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
    }

    private func text(_ pane: QueryPane) -> String? { pane.savedSettings?["text"] }

    @Test func aFileLoadsUnchangedIntoTheActiveTabAndRunsNothing() async throws {
        defer { finish() }
        let sql = "drop table a;\r\n\tdelete from b;\ninsert into c values ('é');\n"
        answers.chosen = try write(sql)
        let pane = window.newQueryTab(connection: "s")
        let tabs = window.layout.panes.count
        window.openFileInActiveQuery()
        #expect(window.activePane === pane && window.layout.panes.count == tabs)
        #expect(Array(try #require(text(pane)).utf16) == Array(sql.utf16))
        #expect(pane.title == "report.sql" && !pane.isEdited && !pane.isBusy)
        #expect(answers.asked == ["choose"])
        // Long enough for a run that was started to reach the server.
        try await Task.sleep(for: .milliseconds(300))
        #expect(server.ran.withLock { $0 }.isEmpty)

        // The server does hear of it once the user runs it.
        pane.runAll()
        await waitUntil { !pane.isBusy }
        #expect(server.ran.withLock { $0 }.contains { $0.contains("drop table a") })
    }

    @Test func itOpensOnlyInTheUsersOwnQueryTabs() throws {
        defer { finish() }
        answers.chosen = try write("select 1")
        window.newTab(directory: nil)
        window.openFileInActiveQuery()
        #expect(answers.asked.isEmpty)

        let tab = ViewTab(
            name: "v", database: "app", schema: "public",
            definition: ViewDefinition(head: "create view v as", query: "select 2", tail: ""))
        let view = QueryPane(
            settings: ["connection": "s", "text": "select 2"].merging(tab.settings(unedited: "select 2")) { $1 },
            appearance: Appearance(), connections: store)
        #expect(view.viewTab != nil && !view.opensFiles)
        #expect(!view.open(try #require(answers.chosen), window.queryPrompts))
        #expect(text(view) == "select 2" && view.openedFile == nil)
    }

    @Test func aFileThatCannotBeReadSaysWhyAndChangesNothing() throws {
        defer { finish() }
        let pane = window.newQueryTab(connection: "s")
        try type("select 'mine'", in: pane)
        let latin = folder.appendingPathComponent("latin.sql")
        try Data([0x6E, 0xE9]).write(to: latin)
        let large = try write(String(repeating: "x", count: 10_000_001), "large.sql")
        for (url, why) in [(latin, "UTF-8"), (large, "10 MB"), (folder.appendingPathComponent("gone.sql"), "")] {
            answers.asked = []
            #expect(!pane.open(url, window.queryPrompts))
            // It is told of before anything is asked about the tab's own text.
            #expect(answers.asked == ["failed"])
            #expect(answers.said.first == "“\(url.lastPathComponent)” could not be opened.")
            #expect(why.isEmpty || answers.said.last?.contains(why) == true)
            #expect(text(pane) == "select 'mine'" && pane.openedFile == nil && pane.isEdited)
        }
        var appearance = Appearance()
        appearance.databaseMaxFileMegabytes = 11
        pane.apply(appearance)
        answers.closing = .dontSave
        #expect(pane.open(large, window.queryPrompts))
    }

    @Test func unsavedTextIsAskedAboutFirst() throws {
        defer { finish() }
        let url = try write("select 1")
        let pane = window.newQueryTab(connection: "s")
        try type("mine", in: pane)
        #expect(!pane.open(url, window.queryPrompts))
        #expect(text(pane) == "mine" && answers.asked.count == 1)
        answers.closing = .dontSave
        #expect(pane.open(url, window.queryPrompts) && text(pane) == "select 1")
        // Undo does not bring the other text into this file.
        #expect((pane.keyView as? NSTextView)?.undoManager?.canUndo == false)

        // Saved to the file it then opens again.
        try type("select 2", in: pane)
        answers.closing = .save
        #expect(pane.open(url, window.queryPrompts))
        #expect(text(pane) == "select 2" && !pane.isEdited)
        #expect(answers.asked.last == "closing report.sql true")
    }

    @Test func savingWritesTheFileAndAsksWhenItChanged() throws {
        defer { finish() }
        let url = try write("select 1")
        let pane = window.newQueryTab(connection: "s")
        #expect(pane.open(url, window.queryPrompts))
        try type("select 2", in: pane)
        #expect(pane.isEdited && pane.title == "• report.sql")
        window.saveActiveQuery()
        #expect(try String(contentsOf: url, encoding: .utf8) == "select 2")
        #expect(!pane.isEdited && answers.asked.isEmpty)

        _ = try write("theirs")
        try type("select 3", in: pane)
        window.saveActiveQuery()
        #expect(answers.asked == ["replace"] && pane.isEdited)
        #expect(try String(contentsOf: url, encoding: .utf8) == "theirs")
        answers.replaces = true
        window.saveActiveQuery()
        #expect(try String(contentsOf: url, encoding: .utf8) == "select 3")

        // Emptied, it is still a change to the file.
        try type("", in: pane)
        #expect(pane.isEdited)

        // Save As keeps it in the app, and leaves the file.
        try type("select 4", in: pane)
        window.saveActiveQuery(asNew: true)
        #expect(answers.saveAsName == "report" && pane.file?.name == "report" && pane.openedFile == nil)
        #expect(try String(contentsOf: url, encoding: .utf8) == "select 3")
    }

    @Test func aRestoredTabHasItsFileAndItsChanges() async throws {
        defer { finish() }
        let url = folder.appendingPathComponent("wide.sql")
        try (Data([0xFF, 0xFE]) + #require("select 1".data(using: .utf16LittleEndian))).write(to: url)
        let pane = window.newQueryTab(connection: "s")
        #expect(pane.open(url, window.queryPrompts))
        func again(_ pane: QueryPane) async throws -> QueryPane {
            let restored = QueryPane(settings: try #require(pane.savedSettings), appearance: Appearance(), connections: store)
            await restored.readingFile?.value
            return restored
        }
        let clean = try await again(pane)
        #expect(clean.openedFile == pane.openedFile && !clean.isEdited && clean.title == "wide.sql")
        try type("select 2", in: clean)
        let edited = try await again(clean)
        #expect(edited.isEdited && text(edited) == "select 2")

        // With the file gone the text is all there is, and saving makes it again as it was.
        try FileManager.default.removeItem(at: url)
        let orphan = try await again(pane)
        #expect(orphan.isEdited && text(orphan) == "select 1")
        #expect(orphan.save(window.queryPrompts))
        #expect(try SQLFile.read(url).file.encoding == .utf16LittleEndian)
    }

    @Test func aFileChangedWhileTheAppWasClosedIsNotOverwrittenUnasked() async throws {
        defer { finish() }
        let url = try write("select 1")
        let pane = window.newQueryTab(connection: "s")
        #expect(pane.open(url, window.queryPrompts))
        try type("mine", in: pane)
        let settings = try #require(pane.savedSettings)
        func again() -> QueryPane { QueryPane(settings: settings, appearance: Appearance(), connections: store) }
        // As it was, there is nothing to ask.
        #expect(again().save(window.queryPrompts) && answers.asked.isEmpty)

        _ = try write("theirs")
        let restored = again()
        await restored.readingFile?.value
        #expect(restored.isEdited && text(restored) == "mine")
        #expect(!restored.save(window.queryPrompts) && answers.asked == ["replace"])
        // Nor is it forgotten over another launch.
        let later = QueryPane(settings: try #require(restored.savedSettings), appearance: Appearance(), connections: store)
        await later.readingFile?.value
        #expect(!later.save(window.queryPrompts) && answers.asked == ["replace", "replace"])
        #expect(try String(contentsOf: url, encoding: .utf8) == "theirs")
    }

    @Test func aFileWhoseEncodingChangedIsNotOverwrittenUnasked() throws {
        defer { finish() }
        let url = folder.appendingPathComponent("wide.sql")
        try (Data([0xFF, 0xFE]) + #require("select 1".data(using: .utf16LittleEndian))).write(to: url)
        let pane = window.newQueryTab(connection: "s")
        #expect(pane.open(url, window.queryPrompts))
        _ = try write("select 1", "wide.sql")
        try type("select 2", in: pane)
        #expect(!pane.save(window.queryPrompts) && answers.asked == ["replace"])
        #expect(try String(contentsOf: url, encoding: .utf8) == "select 1")
    }

    @Test func longTextIsCompletedOnlyWhenAsked() {
        defer { finish() }
        let context = SQLContext(
            dialect: server.dialect, marksMacroValues: false, assistance: { EditorAssistance(Appearance()) }, names: { nil })
        func offers(_ text: String, isAsked: Bool) -> Bool {
            let request = CodeRequest(
                text: text, cursor: text.utf16.count, version: 0, typed: "l", asks: isAsked, isAsked: isAsked, isListOpen: false)
            if case .found = SQLCompleter(context).complete(request, later: { _ in }) { return true }
            return false
        }
        let long = String(repeating: "select 1;\n", count: 100_001) + "sel"
        #expect(offers("sel", isAsked: false) && !offers(long, isAsked: false) && offers(long, isAsked: true))
    }

    @Test func aRestoredTabShowsItsOwnTextUntilItsFileIsRead() async throws {
        defer { finish() }
        let url = try write("select 1")
        let pane = window.newQueryTab(connection: "s")
        #expect(pane.open(url, window.queryPrompts))
        let settings = try #require(pane.savedSettings)
        _ = try write("select 2")
        func again() -> QueryPane { QueryPane(settings: settings, appearance: Appearance(), connections: store) }
        let followed = again()
        #expect(text(followed) == "select 1" && !followed.isEdited)
        await followed.readingFile?.value
        #expect(text(followed) == "select 2" && !followed.isEdited)

        // What is typed meanwhile stays, and saving it asks.
        let typed = again()
        try type("mine", in: typed)
        await typed.readingFile?.value
        #expect(text(typed) == "mine" && typed.isEdited)
        #expect(!typed.save(window.queryPrompts) && answers.asked == ["replace"])
    }

    @Test func aRestoredTabTakesAChangeOfOnlyHowAccentsAreWritten() async throws {
        defer { finish() }
        let url = try write("select '\u{E9}'")
        let pane = window.newQueryTab(connection: "s")
        #expect(pane.open(url, window.queryPrompts))
        let settings = try #require(pane.savedSettings)
        let theirs = "select 'e\u{301}'"
        _ = try write(theirs)
        let restored = QueryPane(settings: settings, appearance: Appearance(), connections: store)
        await restored.readingFile?.value
        #expect(Array(try #require(text(restored)).utf16) == Array(theirs.utf16) && !restored.isEdited)
    }

    /// `URL` adds a slash to a folder's path only when it has looked at the disk.
    @Test func aTabIsRestoredWithoutALookAtTheDisk() {
        defer { finish() }
        let restored = QueryPane(
            settings: ["connection": "s", "text": "select 1", "openedPath": folder.path], appearance: Appearance(), connections: store)
        #expect(restored.openedFile?.url.absoluteString.hasSuffix("/") == false)
    }
}
