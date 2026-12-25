import Foundation
import os
import PluginHost
import Testing
@testable import TTYrantUI

private final class MemorySecrets: SecretStore {
    let kept = OSAllocatedUnfairLock(initialState: [String: String]())
    func secret(_ account: String) throws -> String? { kept.withLock { $0[account] } }
    func setSecret(_ value: String?, for account: String) { kept.withLock { $0[account] = value } }
}

/// An account a plugin adds, from signing in to signing out.
@MainActor
struct PluginOwnAccountTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("plugin-account-\(UUID().uuidString)")
    private let secrets = MemorySecrets()

    /// Says whose token it was given last, and knows one project.
    private static let script = """
        while read -r line; do
          printf '%s\\n' "$line" >> "$(dirname "$0")/got"
          id=$(printf '%s' "$line" | sed -n 's/.*"id":\\([0-9]*\\).*/\\1/p')
          case "$line" in *'"token":"good"'*) row='{"text":"Signed in","problem":false}' ;;
            *'"token":'*) row='{"text":"Refused","problem":true}' ;; esac
          case "$line" in
            *'"method":"initialize"'*) result='{"api":1,"id":"desk","version":"1"}' ;;
            *'"method":"settings/status"'*) result="{\\"account\\":$row}" ;;
            *'"method":"tickets/blanks"'*) result='{"project":["APP"]}' ;;
            *) continue ;;
          esac
          printf '{"jsonrpc":"2.0","id":%s,"result":%s}\\n' "$id" "$result"
        done
        """

    private var folder: URL { root.appendingPathComponent("source/desk") }
    private var got: String { (try? String(contentsOf: folder.appendingPathComponent("got"), encoding: .utf8)) ?? "" }

    private func makeStore(isBundled: Bool = true) throws -> PluginStore {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let manifest = """
            {"id": "desk", "name": "Desk", "version": "1", "api": 1, "program": "run.sh", "logo": "logo", "interpreter": "sh",
             "provides": {"tickets": {"patterns": [{"label": "Keys", "match": "{project}-[0-9]+", "in": ["prompt"]}]}},
             "settings": {"account": {"name": "Desk", "fields": [
                {"id": "site", "type": "text", "label": "Site", "required": true},
                {"id": "token", "type": "secret", "label": "Token", "required": true}]}}}
            """
        try Data(manifest.utf8).write(to: folder.appendingPathComponent("plugin.json"))
        try Data("logo".utf8).write(to: folder.appendingPathComponent("logo"))
        try Data(Self.script.utf8).write(to: folder.appendingPathComponent("run.sh"))
        let folder = folder
        let store = PluginStore(
            sources: { [.init(folder: folder, isBundled: isBundled)] },
            folders: PluginFolders(root: root.appendingPathComponent("state")),
            settingsFolder: root.appendingPathComponent("settings"), secrets: secrets)
        store.start()
        return store
    }

    private func finds(_ entry: PluginStore.Entry) -> Bool {
        entry.tickets?.find(in: "do APP-1", at: .prompt).matches == ["APP-1"]
    }

    @Test func signingInFillsThePatternAndSigningOutEmptiesIt() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try makeStore()
        defer { store.stopForQuit() }
        let entry = try #require(store.entries.first)
        #expect(entry.ownAccount?.name == "Desk")
        #expect(!entry.hasSettings)
        await store.loadSecrets(of: entry)
        #expect(entry.accountUse == .init(text: "Not signed in", needsSignIn: true))
        // Not started for an account there is not.
        #expect(got.isEmpty)

        await store.signIn(to: entry, with: ["site": " example ", "token": "good\n"])
        #expect(entry.accountUse == .init(text: "Signed in"))
        #expect(secrets.kept.withLock { $0 } == ["desk/token": "good"])
        #expect(await waitUntil { finds(entry) })
        #expect(try String(contentsOf: saved, encoding: .utf8).contains("APP"))
        #expect(try !String(contentsOf: saved, encoding: .utf8).contains("good"))
        #expect(try FileManager.default.attributesOfItem(atPath: saved.path)[.posixPermissions] as? Int == 0o600)

        await store.signIn(to: entry, with: ["site": "example", "token": "bad"])
        #expect(entry.accountUse == .init(text: "Refused", isProblem: true))

        await store.signOut(of: entry)
        #expect(entry.accountUse.needsSignIn)
        #expect(await waitUntil { secrets.kept.withLock { $0.isEmpty } })
        #expect(await waitUntil { !finds(entry) })
        #expect(entry.values == ["site": "example"])
        #expect(!FileManager.default.fileExists(atPath: saved.path))
    }

    private var saved: URL { root.appendingPathComponent("state/blanks/desk.json") }

    /// As at a launch after the user signed in to `site`.
    private func leave(site: String, blanksOf other: String, version: Int = 1, at time: String = "2126-01-01T00:00:00Z") throws {
        secrets.kept.withLock { $0 = ["desk/token": "good"] }
        let settings = root.appendingPathComponent("settings/desk/settings.json")
        for file in [settings, saved] {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        try Data(#"{"version": 1, "settings": {"site": "\#(site)"}}"#.utf8).write(to: settings)
        // Version 1 of the file, as it was first released.
        try Data(#"{"version": \#(version), "at": "\#(time)", "blanks": {"project": ["APP"]}, "settings": {"site": "\#(other)"}}"#.utf8)
            .write(to: saved)
    }

    @Test func whatWasSavedFillsThePatternAtLaunchWithoutStartingThePlugin() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try leave(site: "example", blanksOf: "example", at: "2026-01-01T00:00:00Z")
        let store = try makeStore()
        defer { store.stopForQuit() }
        let entry = try #require(store.entries.first)
        #expect(await waitUntil { finds(entry) })
        try await Task.sleep(for: .milliseconds(300))
        // Old as it is, asking anew waits until the plugin runs.
        #expect(got.isEmpty && entry.status == .idle && !entry.hasReadSecrets)
        await store.ask(entry)
        #expect(await waitUntil { got.contains("tickets/blanks") })
        #expect(await waitUntil { !((try? String(contentsOf: saved, encoding: .utf8)) ?? "").contains("2026-01-01") })

        store.turn(entry, on: false)
        #expect(entry.ownAccount == nil)
        #expect(await waitUntil { !finds(entry) })
        store.turn(entry, on: true)
        #expect(await waitUntil { finds(entry) })
    }

    @Test(arguments: [("other", 1), ("example", 99)])
    func whatWasSavedForAnotherSiteOrByANewerBuildIsNotUsed(_ site: String, _ version: Int) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try leave(site: "example", blanksOf: site, version: version)
        let store = try makeStore()
        defer { store.stopForQuit() }
        let entry = try #require(store.entries.first)
        #expect(await waitUntil { entry.tickets != nil })
        #expect(!finds(entry))
        await store.ask(entry)
        #expect(await waitUntil { finds(entry) })
        #expect(try String(contentsOf: saved, encoding: .utf8).contains("99") == (version == 99))
    }

    @Test func onlyAPluginThatComesWithTheAppAddsAnAccount() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let entry = try #require(try makeStore(isBundled: false).entries.first)
        #expect(entry.supervisor == nil)
        #expect(entry.problem?.contains("adds an account") == true)
    }

    @Test func theWelcomeNamesTheAccountsPluginsAdd() {
        #expect(WelcomeView.more([]) == "Your accounts are in Settings, under Accounts.")
        #expect(WelcomeView.more(["Desk"]).contains("Desk"))
    }
}
