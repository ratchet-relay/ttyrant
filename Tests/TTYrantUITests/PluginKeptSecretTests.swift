import Foundation
import os
import PluginHost
import PluginKit
import Testing
@testable import TTYrantUI

private final class Here {}

/// The name the kept secret has in the store.
private let sessionName = "test-plugin/session"

/// Stands in for the Keychain: slow, in order, and sometimes unwilling.
private final class SlowSecrets: SecretStore {
    let kept = OSAllocatedUnfairLock(initialState: [String: String]())
    /// Every write, as `account=value`, in the order the store got them.
    let writes = OSAllocatedUnfairLock(initialState: [String]())
    let isDenied = OSAllocatedUnfairLock(initialState: false)
    let failsWrites = OSAllocatedUnfairLock(initialState: false)
    /// How long each write takes.
    let delay = OSAllocatedUnfairLock(initialState: 0.0)

    func secret(_ account: String) throws -> String? {
        if isDenied.withLock({ $0 }) { throw CocoaError(.fileReadNoPermission) }
        return kept.withLock { $0[account] }
    }

    func setSecret(_ value: String?, for account: String) throws {
        Thread.sleep(forTimeInterval: delay.withLock { $0 })
        if failsWrites.withLock({ $0 }) { throw CocoaError(.fileWriteNoPermission) }
        writes.withLock { $0.append("\(account)=\(value ?? "nil")") }
        kept.withLock { $0[account] = value }
    }
}

/// An account that is signed in to with a button, whose secret only the plugin writes: with the test plugin,
/// a store in memory and a browser that only notes what it was asked to open.
@MainActor
struct PluginKeptSecretTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("plugin-kept-\(UUID().uuidString)")
    private let secrets = SlowSecrets()
    private let opened = OSAllocatedUnfairLock(initialState: [String]())

    private var data: URL { root.appendingPathComponent("state/data/test-plugin") }
    private var record: [String] {
        ((try? String(contentsOf: data.appendingPathComponent("record"), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }
    private var log: String {
        (try? String(contentsOf: root.appendingPathComponent("state/logs/test-plugin.log"), encoding: .utf8)) ?? ""
    }

    private func leave(_ text: String, as name: String) throws {
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: data.appendingPathComponent(name))
    }

    private func makeStore() throws -> (PluginStore, PluginStore.Entry) {
        let folder = root.appendingPathComponent("source/test-plugin")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let manifest = """
            {"id": "test-plugin", "name": "Test", "version": "1.0.0", "api": 1, "program": "test-plugin", "logo": "logo",
             "provides": {"test": {}}, "pages": ["example.com"],
             "settings": {"account": {"name": "Test", "button": {"id": "signIn", "label": "Sign In"},
                "fields": [{"id": "session", "type": "kept", "label": "Session"}]},
              "fields": [{"id": "wait", "type": "button", "label": "Wait"}]}}
            """
        try Data(manifest.utf8).write(to: folder.appendingPathComponent("plugin.json"))
        try Data("logo".utf8).write(to: folder.appendingPathComponent("logo"))
        let products = Bundle(for: Here.self).bundleURL.deletingLastPathComponent()
        let store = PluginStore(
            sources: { [.init(folder: folder, programFolder: products, isBundled: true)] },
            folders: PluginFolders(root: root.appendingPathComponent("state")),
            settingsFolder: root.appendingPathComponent("settings"), secrets: secrets,
            openPage: { [opened] url in
                opened.withLock { $0.append(url.absoluteString) }
                return true
            })
        store.start()
        let entry = try #require(store.entries.first)
        #expect(entry.problem == nil)
        return (store, entry)
    }

    /// With far more time than any of it takes: in CI all the tests run at once on few cores, and a
    /// hundred saves have taken more than a minute there. None of these tests is about how long a call takes.
    private func call(_ entry: PluginStore.Entry, _ name: String, _ params: JSON = [:]) async throws -> JSON {
        try await #require(entry.supervisor).call(PluginMethod(role: "test", name: name, timeLimit: 600), params)
    }

    private func signIn(_ store: PluginStore, _ entry: PluginStore.Entry) async throws {
        let button = try #require(entry.ownAccount?.button)
        store.press(button, of: entry)
        #expect(await waitUntil { entry.pressed == nil && entry.isSignedIn && !entry.isAsking && entry.standing != nil })
    }

    @Test func theButtonSignsInAndThePluginSignsOut() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, entry) = try makeStore()
        defer { store.stopForQuit() }
        var changed: [String] = []
        store.onAccountChanged = { changed.append($0) }
        #expect(entry.abilities.contains("Open pages on example.com in your browser"))

        // Asked how it stands though nobody is signed in: it may be using another sign-in, and says so.
        // The page reads the secrets and asks, as here.
        await store.loadSecrets(of: entry)
        #expect(entry.accountUse == .init(text: "Not signed in", needsSignIn: true))
        await store.ask(entry)
        #expect(entry.accountUse == .init(text: "Signed in to nothing", needsSignIn: true))
        #expect(opened.withLock { $0 }.isEmpty)

        try await signIn(store, entry)
        #expect(opened.withLock { $0 } == ["https://example.com/login?state=1"])
        #expect(secrets.kept.withLock { $0 } == [sessionName: "token-1"])
        #expect(record == ["opened", "signed in"])
        #expect(entry.pressProblem == nil)
        #expect(entry.accountUse == .init(text: "Session token-1"))
        #expect(changed.contains("test-plugin"))
        // Never in a file.
        let settings = try? String(contentsOf: root.appendingPathComponent("settings/test-plugin/settings.json"), encoding: .utf8)
        #expect(settings?.contains("token-1") != true)

        await store.signOut(of: entry)
        #expect(record.last == "signed out")
        #expect(secrets.kept.withLock { $0 }.isEmpty)
        #expect(!entry.isSignedIn)
        #expect(entry.accountUse.needsSignIn)
        #expect(!log.contains("token-1"))
    }

    /// A sign-in the app keeps nothing of, such as one that has expired or could not be saved,
    /// can be signed out of all the same: the plugin says that there is one to end.
    @Test func aSignInThatIsNotKeptCanBeSignedOutOfWhenThePluginSaysSo() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let data = root.appendingPathComponent("state/data/test-plugin")
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        func says(_ row: String) throws { try Data(#"{"account": \#(row)}"#.utf8).write(to: data.appendingPathComponent("status")) }
        try says(#"{"text": "Expired", "problem": true, "signIn": true, "signOut": true}"#)
        let (store, entry) = try makeStore()
        defer { store.stopForQuit() }
        await store.loadSecrets(of: entry)
        await store.ask(entry)
        #expect(!entry.isSignedIn)
        #expect(entry.accountUse == .init(text: "Expired", isProblem: true, needsSignIn: true, canSignOut: true))

        // Signed in by the plugin's word, with nothing kept: there is no call to sign in again.
        try says(#"{"text": "Signed in, not saved", "problem": true, "signOut": true}"#)
        await store.ask(entry)
        #expect(entry.accountUse == .init(text: "Signed in, not saved", isProblem: true, canSignOut: true))

        try FileManager.default.removeItem(at: data.appendingPathComponent("status"))
        await store.signOut(of: entry)
        #expect(record.last == "signed out")
        #expect(entry.accountUse.needsSignIn && !entry.accountUse.canSignOut)
    }

    @Test func cancelingTheButtonCancelsThePluginsWork() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, entry) = try makeStore()
        defer { store.stopForQuit() }
        _ = try await call(entry, "pid")
        let items = entry.form?.groups.flatMap(\.items) ?? []
        let button = try #require(items.compactMap { if case .button(let button) = $0 { button } else { nil } }.first)
        store.press(button, of: entry)
        #expect(entry.pressed == "wait")
        try await Task.sleep(for: .milliseconds(300))
        store.cancelPress(of: entry)
        #expect(await waitUntil { entry.pressed == nil })
        #expect(entry.pressProblem == nil)
        #expect(await waitUntil { record == ["press canceled"] })
    }

    /// The plugin refuses, and has a save on its way as it is stopped: that must not bring the sign-in back.
    @Test func signingOutWorksAlsoWhenThePluginWillNot() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, entry) = try makeStore()
        defer { store.stopForQuit() }
        try await signIn(store, entry)
        try leave("", as: "stubborn")
        try leave("sleep 300\nkeep session late\n", as: "last-words")
        let pid = pid_t(try #require(try await call(entry, "pid").integer))

        await store.signOut(of: entry)
        #expect(kill(pid, 0) != 0)
        // Removed by the app, behind what the plugin still had kept.
        #expect(secrets.writes.withLock { $0 }.suffix(2) == ["\(sessionName)=late", "\(sessionName)=nil"])
        #expect(secrets.kept.withLock { $0 }.isEmpty)
        #expect(!entry.isSignedIn)
        #expect(await waitUntil { log.contains("It did not sign out, so TTYrant removes the sign-in itself") })
        // It starts again when it is needed, and is not given what was removed.
        #expect(try await call(entry, "settings") == [:])
        #expect(try await call(entry, "pid") != .integer(Int(pid)))
        #expect(entry.isOn)
    }

    /// Calls and the context go on while it is being stopped, for up to 16 seconds if it hangs.
    /// None of them may start a run that is handed the sign-in before it is removed.
    @Test func nothingStartsItAgainBeforeTheSignInIsGone() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, entry) = try makeStore()
        defer { store.stopForQuit() }
        try await signIn(store, entry)
        try leave("", as: "stubborn")
        try leave("sleep 600\n", as: "last-words")
        _ = try await call(entry, "pid")
        let supervisor = try #require(entry.supervisor)
        let given = OSAllocatedUnfairLock(initialState: [JSON]())
        let asking = Task.detached {
            // From another thread, all the while.
            while !Task.isCancelled {
                if let settings = try? await supervisor.call(PluginMethod(role: "test", name: "settings")) {
                    given.withLock { $0.append(settings) }
                }
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        try await Task.sleep(for: .milliseconds(100))
        given.withLock { $0 = [] }
        await store.signOut(of: entry)
        try await Task.sleep(for: .milliseconds(300))
        asking.cancel()
        _ = await asking.value
        // What a run was given from the moment the plugin refused: the old run's own, and then nothing.
        let seen = given.withLock { $0 }
        let firstWithout = seen.firstIndex(of: [:]) ?? seen.endIndex
        #expect(seen[firstWithout...].allSatisfy { $0 == [:] }, "\(seen)")
        #expect(seen.last == [:])
        #expect(secrets.kept.withLock { $0 }.isEmpty)
    }

    /// The Keychain would not give the old sign-in, and the user signs in anew.
    @Test func aNewSignInEndsWhatCouldNotBeRead() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        secrets.kept.withLock { $0[sessionName] = "old" }
        secrets.isDenied.withLock { $0 = true }
        let (store, entry) = try makeStore()
        defer { store.stopForQuit() }
        #expect(try await call(entry, "unreadable") == ["session"])
        try await signIn(store, entry)
        #expect(try await call(entry, "unreadable") == [])
        #expect(entry.unreadable.isEmpty)
        #expect(entry.accountUse == .init(text: "Session token-1"))
        #expect(secrets.kept.withLock { $0 } == [sessionName: "token-1"])
    }

    @Test func savesAreWrittenInTheOrderThePluginSentThem() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, entry) = try makeStore()
        defer { store.stopForQuit() }
        secrets.delay.withLock { $0 = 0.002 }
        #expect(try await call(entry, "keepMany", ["field": "session", "count": 100]) == "kept")
        #expect(secrets.writes.withLock { $0 } == (0...100).map { "\(sessionName)=value-\($0)" })
        #expect(secrets.kept.withLock { $0 } == [sessionName: "value-100"])
        #expect(entry.secrets["session"] == "value-100")
    }

    @Test func aWriteTheKeychainRefusesIsAnsweredAndNothingIsTakenForSaved() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, entry) = try makeStore()
        defer { store.stopForQuit() }
        secrets.failsWrites.withLock { $0 = true }
        do {
            _ = try await call(entry, "keep", ["field": "session", "value": "MARKED"])
            Issue.record("It was answered as kept.")
        } catch {
            #expect(error as? PluginError == .refused(code: PluginMessage.failedCode, message: "TTYrant could not write it to the Keychain."))
        }
        #expect(!entry.isSignedIn)
        #expect(await waitUntil { log.contains("could not write") })
        #expect(!log.contains("MARKED"))
    }

    /// As a token renewed just as the plugin is restarted: the old one is dead, and the Keychain is slow.
    @Test func aNewRunIsGivenWhatTheLastOneHadKeptAsItWasStopped() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        secrets.kept.withLock { $0[sessionName] = "old" }
        let (store, entry) = try makeStore()
        defer { store.stopForQuit() }
        try leave("sleep 300\nkeep session renewed\n", as: "last-words")
        #expect(try await call(entry, "settings") == ["session": "old"])
        let first = try await call(entry, "pid")
        secrets.delay.withLock { $0 = 0.4 }

        try #require(entry.supervisor).restart()
        #expect(try await call(entry, "settings") == ["session": "renewed"])
        #expect(try await call(entry, "pid") != first)
        #expect(secrets.kept.withLock { $0 } == [sessionName: "renewed"])
    }

    @Test func aSecretThatCouldNotBeReadIsNamedToThePluginUntilItCan() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        secrets.kept.withLock { $0[sessionName] = "old" }
        secrets.isDenied.withLock { $0 = true }
        let (store, entry) = try makeStore()
        defer { store.stopForQuit() }
        #expect(try await call(entry, "unreadable") == ["session"])
        #expect(try await call(entry, "settings") == [:])
        // The words are the plugin's, which may be using another sign-in.
        await store.loadSecrets(of: entry)
        #expect(entry.accountUse == .init(text: "The sign-in could not be read from the Keychain.", isProblem: true, needsSignIn: true))
        await store.ask(entry)
        #expect(entry.accountUse == .init(text: "Unreadable, using another", isProblem: true, needsSignIn: true))

        secrets.isDenied.withLock { $0 = false }
        await store.readAgain(entry)
        #expect(entry.unreadable.isEmpty)
        var told: JSON = .null
        for _ in 0..<500 where told != [] {
            told = try await call(entry, "unreadable")
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(told == [])
        #expect(try await call(entry, "settings") == ["session": "old"])
        #expect(await waitUntil { entry.accountUse == .init(text: "Session old") })
    }
}
