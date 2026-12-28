import Foundation
import os
import PluginHost
import PluginKit
import Testing
@testable import TTYrantUI

@MainActor
struct PluginStoreTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("plugin-store-\(UUID().uuidString)")

    private func addPlugin(_ id: String, name: String, api: Int = 1, script: String = "", provides: String = #"{"test": {}}"#,
        accounts: String = "[]"
    ) throws {
        let folder = root.appendingPathComponent("source/\(id)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let manifest = """
            {"id": "\(id)", "name": "\(name)", "version": "1.2.0", "api": \(api), "program": "run.sh", "logo": "logo.svg", "interpreter": "sh",
             "provides": \(provides), "accounts": \(accounts)}
            """
        try Data(manifest.utf8).write(to: folder.appendingPathComponent("plugin.json"))
        try Data(script.utf8).write(to: folder.appendingPathComponent("run.sh"))
        try Data("<svg/>".utf8).write(to: folder.appendingPathComponent("logo.svg"))
    }

    private func makeStore(_ sources: [PluginStore.Source]? = nil, patience: PluginSupervisor.Patience = .init()) -> PluginStore {
        PluginStore(
            sources: { [root] in sources ?? PluginStore.plugins(in: root.appendingPathComponent("source")) }, folders: PluginFolders(root: root.appendingPathComponent("state")),
            settingsFolder: root.appendingPathComponent("settings"), patience: patience)
    }

    private var settings: URL { root.appendingPathComponent("settings/one/settings.json") }

    private func eventually(_ condition: () -> Bool) async -> Bool {
        await waitUntil(condition)
    }

    @Test func listsPluginsByNameWithWhatIsWrongWithThem() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try addPlugin("one", name: "Zebra")
        try addPlugin("two", name: "Aardvark", api: 9)
        let store = makeStore()
        #expect(store.entries.isEmpty)
        store.start()
        #expect(store.entries.map(\.name) == ["two", "Zebra"])
        #expect(store.entries.map(\.statusText) == ["It needs a newer version of TTYrant.", "Starts when it is needed"])
        #expect(store.entries.map(\.version) == [nil, "1.2.0"])
    }

    /// What was saved for `github-issues` is the plugin `github`'s, once and only when it has nothing of its own.
    @Test func aRenamedPluginKeepsWhatWasSavedForIt() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        func write(_ text: String, _ path: String) throws {
            let file = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: file)
        }
        func read(_ path: String) -> String? { try? String(contentsOf: root.appendingPathComponent(path), encoding: .utf8) }
        try write("{}", "settings/github-issues/settings.json")
        try write("old", "state/data/github-issues/memory")
        try write("new", "state/data/github/memory")
        makeStore([]).start()
        #expect(read("settings/github/settings.json") == "{}")
        // Another copy of the app may still go by the old id.
        #expect(read("settings/github-issues/settings.json") == "{}")
        #expect(read("state/data/github/memory") == "new")
        #expect(read("state/data/github-issues/memory") == "old")
    }

    @Test func thePluginsWithPullRequestsAreThoseThatAreOn() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try addPlugin(
            "one", name: "One",
            provides: #"{"pulls": {"patterns": [{"match": "https://one/[0-9]+"}], "commands": [["one", "open"]]}}"#)
        try addPlugin("two", name: "Two")
        let store = makeStore()
        var heard: [Set<String>] = []
        store.onPullPluginsChanged = { [weak store] in heard.append(store?.pullPlugins ?? []) }
        store.start()
        #expect(heard.last == ["one"])
        // The commands that publish from a tree are those of the plugins that are on.
        #expect(store.pullCommands == [["one", "open"]])
        let entry = try #require(store.entries.first)
        #expect(entry.abilities.contains("Find your agents’ pull requests and follow them"))
        store.turn(entry, on: false)
        #expect(await eventually { heard.last == [] })
        #expect(store.pullCommands.isEmpty)
        // A link still names one.
        #expect(store.pullURLs.find(in: "https://one/7") == ["https://one/7"])
    }

    /// Such as when it is updated while an agent has a pull request listed.
    @Test(arguments: [true, false]) func aPluginThatIsAddedStartsForPullRequestsOnlyWhenItIsOn(isOn: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let ran = root.appendingPathComponent("ran")
        try addPlugin("one", name: "One", script: "touch '\(ran.path)'; sleep 30", provides: #"{"pulls": {}}"#)
        try FileManager.default.createDirectory(at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"enabled": \#(isOn)}"#.utf8).write(to: settings)
        let store = makeStore()
        store.update(PluginContext(agents: [.init(id: "a", state: .idle, pulls: ["u"])]))
        store.start()
        let entry = try #require(store.entries.first)
        #expect(entry.isOn == isOn)
        if isOn {
            #expect(await eventually { FileManager.default.fileExists(atPath: ran.path) })
            store.turn(entry, on: false)
        } else {
            #expect(entry.supervisor?.isUp == false)
            try await Task.sleep(for: .milliseconds(500))
            // Nor was it started and stopped at once.
            let log = try #require(entry.supervisor?.log.url)
            #expect((try? String(contentsOf: log, encoding: .utf8))?.contains("Started") != true)
        }
    }

    @Test func saysWhatAPluginCanDoWithoutWhatIsRefused() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try addPlugin("one", name: "One", provides: """
            {"tickets": {"capabilities": ["search", "later"],
                         "patterns": [{"label": "Keys", "match": "T-[0-9]+", "in": ["branch", "prompt"]},
                                      {"label": "All", "match": ".*", "in": ["title"]}]}}
            """)
        let store = makeStore()
        store.start()
        let entry = try #require(store.entries.first)
        #expect(await eventually { entry.tickets != nil })
        #expect(
            entry.abilities.dropFirst() == [
                "Know when your agents work and when TTYrant is in front", "Keep tickets up to date while they are on screen",
                "Find tickets in your messages to Claude and branch names", "Search tickets",
            ])
        #expect(entry.tickets?.find(in: "on T-1", at: .prompt).matches == ["T-1"])
    }

    @Test func aPluginWithoutAProgramIsInstalledSwitchedAndRemovedAndNeverStarted() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("data")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{"id": "one", "name": "One", "version": "1", "api": 1, "logo": "logo.svg"}"#.utf8)
            .write(to: folder.appendingPathComponent("plugin.json"))
        try Data(#"<svg xmlns="http://www.w3.org/2000/svg" width="8" height="8"><rect width="8" height="8"/></svg>"#.utf8)
            .write(to: folder.appendingPathComponent("logo.svg"))
        let archive = root.appendingPathComponent("one.zip")
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.currentDirectoryURL = root
        zip.arguments = ["-qr", archive.path, "data"]
        try zip.run()
        zip.waitUntilExit()

        let store = makeStore([])
        store.start()
        try await store.install(try await store.examine(archive))
        let entry = try #require(store.entries.first)
        #expect(entry.isInstalled && entry.name == "One")
        #expect(entry.statusText == "On" && !entry.needsAttention && entry.abilities.isEmpty)
        store.turn(entry, on: false)
        #expect(entry.statusText == "Off")
        store.turn(entry, on: true)
        #expect(entry.statusText == "On")

        let supervisor = try #require(entry.supervisor)
        for role in ["test", "tickets", "settings"] {
            await #expect(throws: PluginError.self) { try await supervisor.call(PluginMethod(role: role, name: "x")) }
        }
        supervisor.restart()
        #expect(entry.statusText == "On" && supervisor.status == .idle)
        // Made as a plugin starts.
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("state/data/one").path))

        try await store.remove(entry)
        #expect(store.entries.isEmpty)
    }

    @Test func theSwitchIsSavedAndKeepsTheOtherSettings() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try addPlugin("one", name: "One")
        try FileManager.default.createDirectory(at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"version": 1, "enabled": true, "later": "kept"}"#.utf8).write(to: settings)
        let store = makeStore()
        store.start()
        let entry = try #require(store.entries.first)
        #expect(entry.isOn)
        store.turn(entry, on: false)
        #expect(entry.statusText == "Off")
        store.stopForQuit()
        let saved = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: settings)) as? [String: Any])
        #expect(saved["enabled"] as? Bool == false)
        #expect(saved["later"] as? String == "kept")

        let next = makeStore()
        next.start()
        #expect(next.entries.first?.isOn == false)
        // Changed by hand while the app runs.
        try Data(#"{"version": 1, "enabled": true}"#.utf8).write(to: settings)
        #expect(await eventually { next.entries.first?.isOn == true })
    }

    @Test func onlyTheAppsOwnPluginsAreBundledAndOnlyWhileItIsUnchanged() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        // An app as far as its signature goes, with a program that came signed.
        let app = root.appendingPathComponent("Mock.app")
        let programs = app.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: programs, withIntermediateDirectories: true)
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: programs.appendingPathComponent("Mock").path)
        let info: [String: Any] = ["CFBundleExecutable": "Mock", "CFBundleIdentifier": "test.mock", "CFBundlePackageType": "APPL"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))
        let bundled = BundledPlugins.folder(in: app)
        try FileManager.default.createDirectory(at: bundled, withIntermediateDirectories: true)
        let id = try #require(BundledPlugins.ids.first)
        try addPlugin(id, name: "Ours", script: "exit 4")
        for other in BundledPlugins.ids.dropFirst() { try addPlugin(other, name: "Ours too") }
        let source = root.appendingPathComponent("source")
        for id in BundledPlugins.ids {
            try FileManager.default.moveItem(at: source.appendingPathComponent(id), to: bundled.appendingPathComponent(id))
        }
        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["--force", "--sign", "-", app.path]
        sign.standardError = FileHandle.nullDevice
        try sign.run()
        sign.waitUntilExit()
        #expect(BundledPlugins.problem(in: app) == nil)

        // Put there later, and one from elsewhere with a bundled one's id.
        try addPlugin("evil", name: "Evil")
        try FileManager.default.moveItem(at: source.appendingPathComponent("evil"), to: bundled.appendingPathComponent("evil"))
        try addPlugin(id, name: "Impostor")
        let store = makeStore(PluginStore.bundled(in: app) + PluginStore.plugins(in: source))
        store.start()
        #expect(store.entries.map(\.name) == ["Ours"] + BundledPlugins.ids.dropFirst().map { _ in "Ours too" })

        let entry = try #require(store.entries.first)
        try await Task.sleep(for: .milliseconds(300))
        #expect(!entry.isOurs)
        _ = try? await entry.supervisor?.call(PluginMethod(role: "test", name: "anything"))
        #expect(await eventually { entry.canRestart })
        #expect(entry.statusText.contains("TTYrant was changed after it was signed"))

        try FileManager.default.removeItem(at: bundled.appendingPathComponent("evil"))
        #expect(BundledPlugins.problem(in: app) == nil)
        // This has timed out on CI, for a reason not known yet: says whether the
        // check never answered, or took the app for a changed one.
        let checks = OSAllocatedUnfairLock(initialState: [String]())
        let watched = PluginStore.bundled(in: app).map { bundled in
            var watched = bundled
            watched.objection = {
                checks.withLock { $0.append("asked") }
                let problem = bundled.objection()
                checks.withLock { $0.append(problem.map { "\($0)" } ?? "intact") }
                return problem
            }
            return watched
        }
        let intact = makeStore(watched + PluginStore.plugins(in: source))
        intact.start()
        let isOurs = await eventually { intact.entries.first?.isOurs == true }
        #expect(isOurs, "The checks: \(checks.withLock { $0 })")
        entry.supervisor?.restart()
        #expect(await eventually { entry.statusText.contains("with code 4") })
    }

    @Test func aBundledPluginAndItsBadgeRecoverFromACheckThatCouldNotBeDone() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try addPlugin("one", name: "One", script: """
            read -r line
            echo '{"jsonrpc":"2.0","id":0,"result":{"api":1,"id":"one","version":"1.2.0"}}'
            cat > /dev/null
            """)
        let answer = OSAllocatedUnfairLock<PluginObjection?>(initialState: .unknown("Not now."))
        var patience = PluginSupervisor.Patience()
        patience.retry = 0.05
        patience.longestRetry = 0.1
        let store = makeStore(
            [.init(folder: root.appendingPathComponent("source/one"), isBundled: true, objection: { answer.withLock { $0 } })],
            patience: patience)
        var recoveries = 0
        store.onTicketsReady = { recoveries += 1 }
        store.start()
        defer { store.stopForQuit() }
        let entry = try #require(store.entries.first)
        _ = try? await entry.supervisor?.call(PluginMethod(role: "test", name: "anything"))
        #expect(await eventually { entry.statusText == "Not now." })
        #expect(entry.needsAttention && !entry.canRestart && !entry.isOurs && recoveries == 0)

        answer.withLock { $0 = nil }
        #expect(await eventually { entry.isOurs && entry.status == .running && recoveries == 1 })
        #expect(!entry.needsAttention)
    }

    @Test func onlyABundledPluginGetsTheUsersAccounts() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        // Keeps what the app says first, which is where the token is.
        let keep = "read -r line; printf '%s' \"$line\" > \"$(dirname \"$0\")/greeting\""
        try addPlugin("one", name: "One", script: keep, accounts: #"["github"]"#)
        try addPlugin("two", name: "Two", script: keep)
        let source = root.appendingPathComponent("source")
        func greeting(_ id: String) -> String? {
            try? String(contentsOf: source.appendingPathComponent("\(id)/greeting"), encoding: .utf8)
        }
        func start(_ store: PluginStore) async {
            store.tokens = { _ in .init(token: "s3cret") }
            store.start()
            for entry in store.entries { _ = try? await entry.supervisor?.call(PluginMethod(role: "test", name: "anything")) }
        }

        let added = makeStore()
        await start(added)
        #expect(added.entries.map(\.supervisor?.plugin.manifest.id) == [nil, "two"])
        #expect(added.entries.first?.statusText
            == "It asks for your GitHub account, which only the plugins that come with TTYrant can use.")
        #expect(await eventually { greeting("two")?.hasSuffix("}") == true })
        #expect(greeting("two")?.contains("s3cret") == false)
        #expect(greeting("one") == nil)

        let bundled = makeStore([.init(folder: source.appendingPathComponent("one"), isBundled: true)])
        await start(bundled)
        #expect(await eventually { greeting("one")?.contains("s3cret") == true })
        added.stopForQuit()
        bundled.stopForQuit()
    }

    /// What `swift run` finds: the manifests in the sources.
    @Test func everyBundledPluginHasAManifestInTheSources() throws {
        #expect(!BundledPlugins.ids.isEmpty)
        for source in PluginStore.bundled {
            let manifest = try Plugin(folder: source.folder).manifest
            #expect(manifest.id == source.folder.lastPathComponent)
            #expect(BundledPlugins.ids.contains(manifest.id))
        }
    }

    /// The app no longer spells out `gh pr create`: the GitHub plugin lists it.
    @Test func theGitHubPluginListsTheCommandThatOpensAPullRequest() throws {
        let source = try #require(PluginStore.bundled.first { $0.folder.lastPathComponent == "github" })
        #expect(try Plugin(folder: source.folder).manifest.pullCommands == [["gh", "pr", "create"]])
    }

    @Test func showsThatAPluginStoppedWorking() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try addPlugin("one", name: "One", script: "exit 4")
        let store = makeStore()
        store.start()
        let entry = try #require(store.entries.first)
        _ = try? await entry.supervisor?.call(PluginMethod(role: "test", name: "anything"))
        #expect(await eventually { entry.canRestart })
        #expect(entry.statusText == "One stopped working. It ended by itself, with code 4.")
    }
}
