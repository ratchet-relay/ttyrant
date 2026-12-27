import Foundation
import Testing
import TTYrantKit

@Suite struct FileFormatTests {
    struct Refused: Error {}

    /// Version 1 → 2 renames `server` to `host`; 2 → 3 fills in a port.
    let format = FileFormat(name: "test", migrations: [
        { object in object["host"] = object.removeValue(forKey: "server") },
        { object in object["port"] = object["port"] ?? 5432 },
    ])

    func object(_ data: Data?) -> [String: Any]? {
        data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    func json(_ text: String) -> Data { Data(text.utf8) }

    @Test func theCurrentVersionFollowsTheMigrations() {
        #expect(FileFormat(name: "none").currentVersion == 1)
        #expect(format.currentVersion == 3)
    }

    @Test func aFileWithoutAVersionIsVersionOneAndRunsEveryMigration() {
        let read = format.read(json(#"{"server": "db"}"#))
        #expect(read.status == .upgraded(from: 1))
        let body = object(read.body)
        #expect(body?["host"] as? String == "db")
        #expect(body?["server"] == nil)
        #expect(body?["port"] as? Int == 5432)
    }

    @Test func onlyTheMigrationsAfterTheFilesVersionRun() {
        // At version 2 `server` is just another key: the rename is not run again.
        let read = format.read(json(#"{"version": 2, "server": "kept", "host": "db", "port": 6000}"#))
        #expect(read.status == .upgraded(from: 2))
        let body = object(read.body)
        #expect(body?["server"] as? String == "kept")
        #expect(body?["port"] as? Int == 6000)
    }

    @Test func theReaderNeverSeesTheVersionField() {
        let read = format.read(json(#"{"version": 3, "host": "db"}"#))
        #expect(read.status == .current)
        #expect(object(read.body)?["version"] == nil)
        #expect(object(read.body)?["host"] as? String == "db")
    }

    @Test func aFileFromANewerBuildIsReadAsItIsAndNotSavedOver() {
        let data = json(#"{"version": 9, "host": "db", "shiny": true}"#)
        let read = format.read(data)
        #expect(read.status == .newer(9))
        #expect(object(read.body)?["shiny"] as? Bool == true)
        #expect(!format.allowsWriting(over: data))
    }

    @Test(arguments: [#""2""#, "0", "-1", "1.5", "true", "null"])
    func aVersionThatIsNotAWholeNumberFromOneUpIsNotSavedOver(_ version: String) {
        let read = format.read(json(#"{"version": \#(version)}"#))
        #expect(read.status == .unknownVersion)
        #expect(!read.status.allowsWriting)
    }

    @Test func aFailedMigrationLeavesTheFileAsItWasAndNotSavedOver() {
        let failing = FileFormat(name: "test", migrations: [
            { object in object["half"] = true },
            { _ in throw Refused() },
        ])
        let read = failing.read(json(#"{"host": "db"}"#))
        guard case .failed(from: 1, _) = read.status else {
            Issue.record("expected a failure from version 1, got \(read.status)")
            return
        }
        #expect(object(read.body)?["half"] == nil)
        #expect(!read.status.allowsWriting)
    }

    @Test func noFileOrOneThatIsNotAnObjectIsLeftToItsReader() {
        #expect(format.read(nil).status == .current)
        #expect(format.read(nil).body == nil)
        let broken = json("not json")
        #expect(format.read(broken).status == .notAnObject)
        #expect(format.read(broken).body == broken)
        #expect(format.allowsWriting(over: nil))
        #expect(format.allowsWriting(over: broken))
    }

    @Test func stampingWritesTheCurrentVersion() {
        let stamped = format.stamped(json(#"{"host": "db"}"#))
        #expect(object(stamped)?["version"] as? Int == 3)
        #expect(format.read(stamped).status == .current)
        #expect(format.stamped(json("[1]")) == json("[1]"))
    }

    @Test func upgradingInPlaceKeepsTheOriginalBesideIt() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("connections.json")
        let original = json(#"{"server": "db"}"#)
        try original.write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)

        let read = try format.upgradeInPlace(at: url)
        #expect(read.status == .upgraded(from: 1))
        let saved = try Data(contentsOf: url)
        #expect(object(saved)?["version"] as? Int == 3)
        #expect(object(saved)?["host"] as? String == "db")

        let backup = FileFormat.backupURL(of: url, version: 1)
        #expect(backup.lastPathComponent == "connections.json.v1.bak")
        #expect(try Data(contentsOf: backup) == original)
        for path in [url.path, backup.path] {
            let permissions = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int
            #expect(permissions == 0o600)
        }

        // Once upgraded there is nothing more to do, and the backup stays as it was.
        #expect(try format.upgradeInPlace(at: url).status == .current)
        #expect(try Data(contentsOf: backup) == original)
    }

    // MARK: The app's files

    /// Every file written before files had versions still reads as it did.
    @Test func theAppsFilesFromBeforeVersionsStillRead() throws {
        let keybindings = FileFormat.keybindings.read(json(#"{"cmd+k": null, "ctrl+t": {"send": "x"}}"#))
        #expect(keybindings.status.allowsWriting)
        #expect(Keybindings(userJSON: keybindings.body).problems.isEmpty)

        let config = FileFormat.config.read(json(#"{"font": {"size": 14}}"#))
        #expect(config.status.allowsWriting)
        #expect(Appearance(json: config.body).terminalFont.size == 14)

        let connections = FileFormat.connections.read(json(
            #"{"connections": [{"id": "a", "name": "Local", "driver": "postgres", "values": {}}]}"#))
        #expect(connections.status.allowsWriting)
        #expect(SavedConnections(json: connections.body).connections.map(\.id) == ["a"])
    }

    /// The version field is not taken for a key combination.
    @Test func aStampedKeybindingsFileHasNoProblems() {
        let stamped = FileFormat.keybindings.stamped(Keybindings().encoded())
        #expect(Keybindings(userJSON: FileFormat.keybindings.read(stamped).body).problems.isEmpty)
    }

    /// As the version before wrote it: the ticket on show was the window's, and no pane had one.
    @Test func savedStateOfTheVersionBeforeStillOpens() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("state.json")
        let pane = "6F1B2C3D-0000-4000-8000-000000000001"
        let old = """
            {"endedCleanly": true, "version": 3,
             "windows": [{"frame": {"height": 600, "width": 900, "x": 10, "y": 20},
               "layout": {
                 "docks": ["right", {"isVisible": true, "length": 416, "panels": ["agentDetail", "tickets"], "selectedPanel": "tickets"}],
                 "selectedWorkspace": {"rawValue": "6F1B2C3D-0000-4000-8000-000000000002"},
                 "workspaces": [{"id": {"rawValue": "6F1B2C3D-0000-4000-8000-000000000002"},
                   "selectedTab": {"rawValue": "6F1B2C3D-0000-4000-8000-000000000003"},
                   "tabs": [{"activePane": {"rawValue": "\(pane)"}, "id": {"rawValue": "6F1B2C3D-0000-4000-8000-000000000003"},
                             "root": {"pane": {"_0": {"rawValue": "\(pane)"}}}}],
                   "title": "Workspace 1"}]},
               "panes": [{"claudeSession": "s", "directory": "/tmp", "id": {"rawValue": "\(pane)"}}],
               "ticket": {"plugin": "made-up", "ticket": "A-1", "key": "A-1", "title": "Title",
                 "url": "https://example.com/A-1", "status": "Open", "progress": "toDo", "reason": "branch",
                 "isRemoved": false}}]}
            """
        try json(old).write(to: url)

        let state = try #require(SavedState.load(from: url))
        let window = try #require(state.windows.first)
        #expect(window.panes.map(\.id.rawValue.uuidString) == [pane])
        #expect(window.panes.first?.claudeSession == "s" && window.panes.first?.ticket == nil)
        let written = try #require(object(try Data(contentsOf: url)))
        #expect(written["version"] as? Int == 4)
        #expect((written["windows"] as? [[String: Any]])?.first?["ticket"] == nil)
        // What it was is kept beside it.
        let backup = try #require(object(try Data(contentsOf: directory.appendingPathComponent("state.json.v3.bak"))))
        #expect((backup["windows"] as? [[String: Any]])?.first?["ticket"] != nil)

        // A pane's ticket is written and read.
        var kept = state
        kept.windows[0].panes[0].ticket = AgentTicket(
            plugin: "made-up", ticket: "A-1", key: "A-1", title: "Title", url: "https://example.com/A-1", status: "Open",
            progress: .toDo, reason: .branch)
        kept.windows[0].panes[0].ticketSession = "s"
        try kept.save(to: url)
        #expect(SavedState.load(from: url) == kept)
    }

    @Test func savedStateIsStampedAndNotSavedOverANewerOne() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("state.json")

        let state = SavedState(endedCleanly: false)
        try state.save(to: url)
        #expect(object(try Data(contentsOf: url))?["version"] as? Int == FileFormat.state.currentVersion)
        #expect(SavedState.load(from: url) == state)

        let newer = json(#"{"version": 99, "windows": []}"#)
        try newer.write(to: url)
        #expect(throws: SavedState.NotSavedOver.self) { try SavedState(endedCleanly: true).save(to: url) }
        #expect(try Data(contentsOf: url) == newer)
    }
}
