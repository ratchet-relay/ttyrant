import AppKit
import Foundation
import PluginHost
import Testing
@testable import TTYrantUI

private final class Here {}

/// With the test plugin as one that came with the app and has an account with a button.
@MainActor
final class WelcomeTests {
    private let suite = "ttyrant-welcome-\(UUID().uuidString)"
    private var defaults: UserDefaults { UserDefaults(suiteName: suite)! }
    private var isClear = true
    private let host = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("ttyrant-welcome-\(UUID().uuidString)")
    private var stores: [PluginStore] = []

    init() {
        host.isReleasedWhenClosed = false
        host.orderFront(nil)
    }

    deinit {
        UserDefaults.standard.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }

    /// The plugins of a launch. `canSignIn` is what the plugin says of its button when asked how its account stands.
    private func plugins(canSignIn: Bool = true) throws -> PluginStore {
        let folder = root.appendingPathComponent("source/test-plugin")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let manifest = """
            {"id": "test-plugin", "name": "Test", "version": "1.0.0", "api": 1, "program": "test-plugin", "logo": "logo",
             "welcome": "See your work here.", "provides": {"test": {}}, "pages": ["example.com"],
             "settings": {"account": {"name": "Test", "button": {"id": "signIn", "label": "Sign In"},
                "fields": [{"id": "session", "type": "kept", "label": "Session"}]}}}
            """
        try Data(manifest.utf8).write(to: folder.appendingPathComponent("plugin.json"))
        try Data("logo".utf8).write(to: folder.appendingPathComponent("logo"))
        let data = root.appendingPathComponent("state/data/test-plugin")
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        try Data(#"{"account": {"text": "Not signed in", "canSignIn": \#(canSignIn)}}"#.utf8).write(to: data.appendingPathComponent("status"))
        let products = Bundle(for: Here.self).bundleURL.deletingLastPathComponent()
        let store = PluginStore(
            sources: { [.init(folder: folder, programFolder: products, isBundled: true)] },
            folders: PluginFolders(root: root.appendingPathComponent("state")),
            settingsFolder: root.appendingPathComponent("settings"), secrets: MemorySecrets(), openPage: { _ in true })
        store.start()
        stores.append(store)
        return store
    }

    /// The welcome of a launch, with nothing left of an earlier one but what was saved.
    private func launch(canSignIn: Bool = true) throws -> Welcome {
        let welcome = Welcome(defaults: defaults, plugins: try plugins(canSignIn: canSignIn)) { [weak self] in
            self.flatMap { $0.isClear ? $0.host : nil }
        }
        welcome.start(every: 0.01)
        return welcome
    }

    private func stop() {
        for store in stores { store.stopForQuit() }
    }

    private func opens(_ welcome: Welcome) async throws -> Bool {
        await waitUntil { welcome.isOpen }
    }

    private func closes(_ welcome: Welcome) async throws -> Bool {
        await waitUntil { !welcome.isOpen }
    }

    /// Long enough for the plugin to have been started and asked.
    private func staysClosed(_ welcome: Welcome) async throws -> Bool {
        try await Task.sleep(for: .milliseconds(700))
        return !welcome.isOpen
    }

    @Test func firstLaunchShowsItAndTheSecondDoesNot() async throws {
        defer { stop() }
        let first = try launch()
        #expect(try await opens(first))
        var closed = 0
        first.onClose = { closed += 1 }
        #expect(host.attachedSheet === first.window)
        // No button has the keyboard: this can come up while the user types in a terminal, and
        // Space or Return must not start a sign-in.
        try await Task.sleep(for: .milliseconds(300))
        #expect(first.window?.firstResponder === first.window)
        first.close()
        #expect(try await closes(first))
        #expect(closed == 1)
        #expect(!first.bringForward())
        first.start(every: 0.01)
        #expect(try await staysClosed(first))
        #expect(try await staysClosed(launch()))
    }

    @Test func updateFromAVersionWithoutItShowsIt() async throws {
        defer { stop() }
        // What an earlier version leaves behind.
        defaults.set(["git"], forKey: "panelsOff")
        let welcome = try launch()
        #expect(try await opens(welcome))
        welcome.close()
    }

    /// Nothing gets to run at a crash, so it must be saved while it is open.
    @Test func crashWhileItIsOpenDoesNotBringItBack() async throws {
        defer { stop() }
        let crashed = try launch()
        #expect(try await opens(crashed))
        #expect(try await staysClosed(launch()))
        crashed.close()
    }

    @Test func waitsForAnotherDialogAndIsNotSeenUntilThen() async throws {
        defer { stop() }
        isClear = false
        let welcome = try launch()
        #expect(try await staysClosed(welcome))
        #expect(!defaults.bool(forKey: Welcome.seenKey))
        isClear = true
        #expect(try await opens(welcome))
        welcome.close()
    }

    /// The plugin is asked, and says that this build cannot sign anybody in: no window, and
    /// not marked as seen, so that a build that can still shows it.
    @Test func buildThatCannotSignInLeavesItToOneThatCan() async throws {
        defer { stop() }
        #expect(try await staysClosed(launch(canSignIn: false)))
        #expect(!defaults.bool(forKey: Welcome.seenKey))
        let welcome = try launch()
        #expect(try await opens(welcome))
        welcome.close()
    }

    /// What it offers is the plugin's own: its account, with the line from its manifest.
    @Test func offersTheAccountsOfThePluginsThatCameWithTheApp() async throws {
        defer { stop() }
        let store = try plugins()
        #expect(store.offeredAccounts.map(\.id) == ["test-plugin"])
        #expect(store.offeredAccounts.first?.supervisor?.plugin.manifest.welcome == "See your work here.")
        #expect(await store.canSignInByButton())
    }

    /// At a launch others ask the plugin how its account stands too, and only the last answer is
    /// kept. Its question overtaken, the welcome must not take that for "cannot sign in".
    @Test func aQuestionThatAnotherOvertakesStillGetsItsAnswer() async throws {
        defer { stop() }
        let store = try plugins()
        let entry = try #require(store.offeredAccounts.first)
        let asked = Task { await store.canSignInByButton() }
        await Task.yield()
        await store.ask(entry)
        #expect(await asked.value)
    }
}

/// Stands in for the Keychain.
private final class MemorySecrets: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var kept: [String: String] = [:]

    func secret(_ account: String) throws -> String? { lock.withLock { kept[account] } }
    func setSecret(_ value: String?, for account: String) throws { lock.withLock { kept[account] = value } }
}
