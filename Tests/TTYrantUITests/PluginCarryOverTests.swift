import Foundation
import os
import PluginHost
import PluginKit
import Testing
@testable import TTYrantUI

/// Stands in for one Keychain service, and can be made unwilling to be read or written.
private final class Keychain: SecretStore {
    let kept = OSAllocatedUnfairLock(initialState: [String: String]())
    let deniesReads = OSAllocatedUnfairLock(initialState: false)
    let deniesWrites = OSAllocatedUnfairLock(initialState: false)
    /// Every write, as `account=value`, in order.
    let writes = OSAllocatedUnfairLock(initialState: [String]())

    func secret(_ account: String) throws -> String? {
        if deniesReads.withLock({ $0 }) { throw CocoaError(.fileReadNoPermission) }
        return kept.withLock { $0[account] }
    }

    func setSecret(_ value: String?, for account: String) throws {
        if deniesWrites.withLock({ $0 }) { throw CocoaError(.fileWriteNoPermission) }
        writes.withLock { $0.append("\(account)=\(value ?? "nil")") }
        kept.withLock { $0[account] = value }
    }

    subscript(account: String) -> String? {
        get { kept.withLock { $0[account] } }
        set { kept.withLock { $0[account] = newValue } }
    }
}

/// What the app kept for itself before it was a plugin's is given to the plugin, once, so that nobody
/// has to sign in or set anything again. With a plugin that has the id and the fields of the one the
/// old names are listed for, and that is never started: no program of its own is involved.
@MainActor
struct PluginCarryOverTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("plugin-carry-\(UUID().uuidString)")
    private let new = Keychain()
    private let old = Keychain()
    private let asked = OSAllocatedUnfairLock(initialState: [String]())
    private let former = OSAllocatedUnfairLock<JSON?>(initialState: nil)

    private let newName = "github/signIn"
    private let oldName = "github"
    private let signIn = #"{"token":"t0","renewal":"r0"}"#

    private func makeStore() throws -> (PluginStore, PluginStore.Entry) {
        let folder = root.appendingPathComponent("source/github")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let manifest = """
            {"id": "github", "name": "GitHub", "version": "1.0.0", "api": 1, "program": "run.sh", "interpreter": "sh", "logo": "logo",
             "provides": {"test": {}}, "pages": ["example.com"],
             "settings": {"account": {"name": "GitHub", "button": {"id": "connect", "label": "Sign In"},
                "fields": [{"id": "signIn", "type": "kept", "label": "GitHub sign-in"}]},
              "fields": [{"id": "cliFallback", "type": "switch", "label": "Fall back", "default": true}]}}
            """
        try Data(manifest.utf8).write(to: folder.appendingPathComponent("plugin.json"))
        try Data("logo".utf8).write(to: folder.appendingPathComponent("logo"))
        try Data("exit 0".utf8).write(to: folder.appendingPathComponent("run.sh"))
        let store = PluginStore(
            sources: { [.init(folder: folder, isBundled: true)] },
            folders: PluginFolders(root: root.appendingPathComponent("state")),
            settingsFolder: root.appendingPathComponent("settings"), secrets: new,
            formerSecrets: { [old, asked] service in
                asked.withLock { $0.append(service) }
                return old
            },
            openPage: { _ in false })
        store.formerSetting = { [former] asked in
            asked.group == "accounts" && asked.key == "gitHubCLIFallback" ? former.withLock { $0 } : nil
        }
        store.start()
        let entry = try #require(store.entries.first)
        #expect(entry.problem == nil)
        return (store, entry)
    }

    // MARK: The sign-in

    /// Not at launch: only as the plugin's secrets are first read. The text is copied as it is.
    @Test func theOldSignInBecomesThePluginsAndIsThenRemoved() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        old[oldName] = signIn
        let (store, entry) = try makeStore()
        defer { store.stopForQuit() }
        #expect(asked.withLock { $0 }.isEmpty && new[newName] == nil)

        await store.loadSecrets(of: entry)
        #expect(asked.withLock { Set($0) } == ["TTYrant account"])
        #expect(new[newName] == signIn && old[oldName] == nil)
        #expect(entry.secrets["signIn"] == signIn && entry.unreadable.isEmpty && entry.isSignedIn)
        // Written before the old one went.
        #expect(new.writes.withLock { $0 } == ["\(newName)=\(signIn)"] && old.writes.withLock { $0 } == ["\(oldName)=nil"])

        // Once: what an older build signs in to afterwards is not taken again in this run.
        new[newName] = nil
        old[oldName] = "later"
        await store.loadSecrets(of: entry)
        #expect(new[newName] == nil && old[oldName] == "later")
    }

    /// Step 2: cut off between the write and the removal, or renewed by the plugin since. The old one may be dead by now.
    @Test func thePluginsOwnWinsAndTheOldOneGoes() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        old[oldName] = signIn
        new[newName] = "renewed"
        let (store, entry) = try makeStore()
        defer { store.stopForQuit() }
        await store.loadSecrets(of: entry)
        #expect(new[newName] == "renewed" && old[oldName] == nil && entry.secrets["signIn"] == "renewed")
        #expect(new.writes.withLock { $0 }.isEmpty)
    }

    @Test func withNeitherThereIsNothingToDo() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, entry) = try makeStore()
        defer { store.stopForQuit() }
        await store.loadSecrets(of: entry)
        #expect(entry.hasReadSecrets && !entry.isSignedIn && entry.unreadable.isEmpty)
        #expect(new.writes.withLock { $0 }.isEmpty && old.writes.withLock { $0 }.isEmpty)
    }

    /// Step 1: nothing is known of the plugin's own, so nothing is touched.
    @Test func aPluginsOwnThatCannotBeReadStopsItAll() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        old[oldName] = signIn
        new.deniesReads.withLock { $0 = true }
        let (store, entry) = try makeStore()
        defer { store.stopForQuit() }
        await store.loadSecrets(of: entry)
        #expect(entry.unreadable == ["signIn"] && old[oldName] == signIn)
        #expect(asked.withLock { $0 }.isEmpty)
    }

    /// Step 3. Taken for "no sign-in", the plugin might use another user's: it is one that could
    /// not be read, until Try Again gets through.
    @Test func anOldOneThatCannotBeReadCountsAsUnreadableUntilItCan() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        old[oldName] = signIn
        old.deniesReads.withLock { $0 = true }
        let (store, entry) = try makeStore()
        defer { store.stopForQuit() }
        await store.loadSecrets(of: entry)
        #expect(entry.unreadable == ["signIn"] && !entry.isSignedIn)
        #expect(new[newName] == nil && old[oldName] == signIn)
        #expect(store.signInTrouble(of: "github") != nil)

        old.deniesReads.withLock { $0 = false }
        await store.readAgain(entry)
        #expect(entry.unreadable.isEmpty && entry.secrets["signIn"] == signIn)
        #expect(new[newName] == signIn && old[oldName] == nil)
    }

    /// Step 4: the save failed, so the old one stays, and it is still not "no sign-in".
    @Test func aCopyThatCannotBeWrittenLeavesTheOldOneAndCountsAsUnreadable() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        old[oldName] = signIn
        new.deniesWrites.withLock { $0 = true }
        let (store, entry) = try makeStore()
        defer { store.stopForQuit() }
        await store.loadSecrets(of: entry)
        #expect(entry.unreadable == ["signIn"] && (entry.secrets["signIn"] ?? "").isEmpty)
        #expect(new[newName] == nil && old[oldName] == signIn)
        #expect(old.writes.withLock { $0 }.isEmpty)

        new.deniesWrites.withLock { $0 = false }
        await store.readAgain(entry)
        #expect(entry.unreadable.isEmpty && new[newName] == signIn && old[oldName] == nil)
    }

    /// Step 5: both are there, the same, and the next reading is step 2.
    @Test func aRemovalThatFailsIsDoneAtTheNextReading() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        old[oldName] = signIn
        old.deniesWrites.withLock { $0 = true }
        let (store, entry) = try makeStore()
        defer { store.stopForQuit() }
        await store.loadSecrets(of: entry)
        #expect(entry.unreadable.isEmpty && new[newName] == signIn && old[oldName] == signIn)

        old.deniesWrites.withLock { $0 = false }
        await store.loadSecrets(of: entry)
        #expect(new[newName] == signIn && old[oldName] == nil)
        #expect(new.writes.withLock { $0 }.count == 1)
    }

    /// Nothing of the sign-in is in the plugin's log.
    @Test func theLogSaysThatItWasCarriedOverAndNotWhat() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        old[oldName] = signIn
        let (store, entry) = try makeStore()
        defer { store.stopForQuit() }
        await store.loadSecrets(of: entry)
        let log = root.appendingPathComponent("state/logs/github.log")
        #expect(await waitUntil { (try? String(contentsOf: log, encoding: .utf8))?.contains("carried over") == true })
        let text = try String(contentsOf: log, encoding: .utf8)
        #expect(!text.contains("t0") && !text.contains("r0"))
    }

    // MARK: The setting

    /// The plugin's settings as they are in its file.
    private func saved() -> [String: Any]? {
        let file = root.appendingPathComponent("settings/github/settings.json")
        let all = (try? Data(contentsOf: file)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        return all?["settings"] as? [String: Any]
    }

    @Test func whatTheUserHadSetBecomesThePluginsSetting() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        former.withLock { $0 = false }
        let (store, entry) = try makeStore()
        defer { store.stopForQuit() }
        #expect(await waitUntil { entry.values["cliFallback"] == "false" })
        #expect(await waitUntil { (saved()?["cliFallback"] as? Bool) == false })
    }

    @Test func aSettingTheUserNeverTouchedIsLeftToThePluginsDefault() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, entry) = try makeStore()
        defer { store.stopForQuit() }
        try await Task.sleep(for: .milliseconds(200))
        #expect(entry.values["cliFallback"] == nil && saved()?["cliFallback"] == nil)
    }

    @Test func aValueThePluginHasIsNotWrittenOver() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        former.withLock { $0 = false }
        let folder = root.appendingPathComponent("settings/github")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{"version": 1, "settings": {"cliFallback": true}}"#.utf8).write(to: folder.appendingPathComponent("settings.json"))
        let (store, entry) = try makeStore()
        defer { store.stopForQuit() }
        #expect(await waitUntil { entry.values["cliFallback"] == "true" })
        try await Task.sleep(for: .milliseconds(200))
        #expect(entry.values["cliFallback"] == "true")
    }
}
