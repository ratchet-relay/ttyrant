import Foundation
import os
import PluginHost
import SettingFields
import Testing
@testable import TTYrantUI

/// A Keychain in memory that can refuse to be read.
private final class MemorySecrets: SecretStore {
    struct Refused: Error {}
    let kept = OSAllocatedUnfairLock(initialState: [String: String]())
    let refuses = OSAllocatedUnfairLock(initialState: false)

    func secret(_ account: String) throws -> String? {
        if refuses.withLock({ $0 }) { throw Refused() }
        return kept.withLock { $0[account] }
    }
    func setSecret(_ value: String?, for account: String) { kept.withLock { $0[account] = value } }
}

@MainActor
struct PluginSettingsPageTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("plugin-page-\(UUID().uuidString)")
    private let secrets = MemorySecrets()

    /// Writes down every message it gets, and answers each call.
    private static let script = """
        while read -r line; do
          printf '%s\\n' "$line" >> "$(dirname "$0")/got"
          id=$(printf '%s' "$line" | sed -n 's/.*"id":\\([0-9]*\\).*/\\1/p')
          case "$line" in
            *'"method":"initialize"'*) result='{"api":1,"id":"ID","version":"1"}' ;;
            *'"method":"settings/status"'*) result='{"account":{"text":"Signed in","problem":false}}' ;;
            *'"method":"settings/press"'*)
              printf '{"jsonrpc":"2.0","id":%s,"error":{"code":1,"message":"The site did not answer."}}\\n' "$id"
              continue ;;
            *) continue ;;
          esac
          printf '{"jsonrpc":"2.0","id":%s,"result":%s}\\n' "$id" "$result"
        done
        """

    private func folder(_ id: String) -> URL { root.appendingPathComponent("source/\(id)") }

    private func addPlugin(_ id: String, provides: String = #"{"tickets": {}}"#, section: String = #""ticketing""#) throws {
        try FileManager.default.createDirectory(at: folder(id), withIntermediateDirectories: true)
        let manifest = """
            {"id": "\(id)", "name": "\(id)", "version": "1", "api": 1, "program": "run.sh", "interpreter": "sh",
             "provides": \(provides), "settings": {"section": \(section), "fields": [
                {"id": "site", "type": "text", "label": "Site"}, {"id": "token", "type": "secret", "label": "Token"},
                {"id": "account", "type": "status", "label": "Account"}, {"id": "check", "type": "button", "label": "Check"}]}}
            """
        try Data(manifest.utf8).write(to: folder(id).appendingPathComponent("plugin.json"))
        try Data(Self.script.replacingOccurrences(of: "ID", with: id).utf8)
            .write(to: folder(id).appendingPathComponent("run.sh"))
    }

    private func makeStore() -> PluginStore {
        let source = root.appendingPathComponent("source")
        let store = PluginStore(
            sources: { PluginStore.plugins(in: source) }, folders: PluginFolders(root: root.appendingPathComponent("state")),
            settingsFolder: root.appendingPathComponent("settings"), secrets: secrets)
        store.start()
        return store
    }

    private var file: URL { root.appendingPathComponent("settings/jira/settings.json") }
    private func text(_ url: URL) -> String { (try? String(contentsOf: url, encoding: .utf8)) ?? "" }
    private var got: String { text(folder("jira").appendingPathComponent("got")) }

    private func eventually(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<500 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
        return condition()
    }

    private func field(_ id: String, _ entry: PluginStore.Entry) throws -> SettingField {
        try #require(entry.form?.fields.first { $0.id == id })
    }

    @Test func settingsAreKeptWithoutStartingThePluginAndTheSecretIsNotInTheFile() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try addPlugin("jira")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        // A secret somebody put there by hand goes with the next save.
        try Data(#"{"version": 1, "settings": {"later": 1, "token": "by-hand"}}"#.utf8).write(to: file)
        let store = makeStore()
        let entry = try #require(store.entries.first)
        store.set("hunter2", for: try field("token", entry), of: entry)
        store.set("example", for: try field("site", entry), of: entry)
        #expect(entry.status == .idle)
        store.stopForQuit()

        #expect(secrets.kept.withLock { $0 } == ["jira/token": "hunter2"])
        #expect(!text(file).contains("hunter2") && !text(file).contains("by-hand"))
        #expect(text(file).contains("later"))
        #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)
        #expect(got.isEmpty)

        let next = try #require(makeStore().entries.first)
        #expect(next.values == ["site": "example"])
    }

    @Test func aFolderDeletedWhileTheAppRunsComesBack() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try addPlugin("jira")
        let store = makeStore()
        let entry = try #require(store.entries.first)
        store.set("one", for: try field("site", entry), of: entry)
        #expect(await eventually { text(file).contains("one") })
        try await Task.sleep(for: .milliseconds(300))
        try FileManager.default.removeItem(at: file.deletingLastPathComponent())
        #expect(await eventually { entry.values.isEmpty })
        store.set("two", for: try field("site", entry), of: entry)
        #expect(await eventually { text(file).contains("two") })
        // Still watched.
        try await Task.sleep(for: .milliseconds(300))
        try Data(#"{"version": 1, "settings": {"site": "three"}}"#.utf8).write(to: file, options: .atomic)
        #expect(await eventually { entry.values == ["site": "three"] })
    }

    @Test func aRunningPluginHearsOfAChangeWithoutARestart() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try addPlugin("jira")
        secrets.kept.withLock { $0 = ["jira/token": "hunter2", "github/token": "not yours"] }
        let store = makeStore()
        defer { store.stopForQuit() }
        let entry = try #require(store.entries.first)
        await store.ask(entry)
        #expect(entry.standing == .success(["account": .init(text: "Signed in")]))
        #expect(got.contains(#""settings":{"token":"hunter2"}"#))

        store.set("example", for: try field("site", entry), of: entry)
        #expect(await eventually { got.contains(#""site":"example""#) })
        // By hand, in the file.
        store.entries.first?.supervisor.map { #expect($0.status == .running) }
        try await Task.sleep(for: .milliseconds(600))
        try Data(#"{"version": 1, "settings": {"site": "edited"}}"#.utf8).write(to: file)
        #expect(await eventually { got.contains(#""site":"edited""#) })
        #expect(got.components(separatedBy: #""method":"initialize""#).count == 2)
        #expect(!got.contains("not yours"))
    }

    @Test func saysWhatCameOfAButtonThatFailed() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try addPlugin("jira")
        let store = makeStore()
        defer { store.stopForQuit() }
        let entry = try #require(store.entries.first)
        guard case .button(let button) = entry.form?.items.last else { throw CocoaError(.coderReadCorrupt) }
        store.press(button, of: entry)
        #expect(entry.pressed == "check")
        #expect(await eventually { entry.pressed == nil })
        #expect(entry.pressProblem == .init(button: "check", text: "The site did not answer."))
        #expect(await eventually { entry.standing != nil })
        #expect(got.contains(#""button":"check""#))
    }

    @Test func aSecretThatCannotBeReadIsSaidAndCanBeEnteredAgain() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try addPlugin("jira")
        secrets.refuses.withLock { $0 = true }
        let store = makeStore()
        let entry = try #require(store.entries.first)
        await store.loadSecrets(of: entry)
        #expect(entry.unreadable == ["token"])
        store.set("again", for: try field("token", entry), of: entry)
        #expect(entry.unreadable.isEmpty)
        await store.loadSecrets(of: entry)
        #expect(entry.secrets == ["token": "again"])
    }

    @Test func ticketPluginsShareASectionAndOthersHaveAPage() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try addPlugin("jira")
        try addPlugin("github")
        try addPlugin("weather", provides: "{}", section: "null")
        // Not a source of tickets, whatever it says.
        try addPlugin("impostor", provides: "{}")
        let store = makeStore()
        #expect(store.ticketSources.map(\.id) == ["github", "jira"])
        #expect(store.withOwnPage.map(\.id) == ["impostor", "weather"])
        let titles = SettingsSection.all(plugins: store.withOwnPage).map(\.title)
        #expect(titles.suffix(5) == ["Ticketing", "Plugins", "impostor", "weather", "Keyboard Shortcuts"])

        for entry in store.entries { store.turn(entry, on: false) }
        #expect(store.ticketSources.isEmpty && store.withOwnPage.isEmpty)
    }

    @Test func arrowsStayInTheRange() {
        let count = SettingField(id: "n", label: "N", kind: .number, range: 5...20, step: 10)
        #expect(count.stepped("8", up: true) == "18")
        #expect(count.stepped("18", up: true) == "20")
        #expect(count.stepped("8", up: false) == "5")
        #expect(count.stepped("", up: true) == "5")
        #expect(count.stepped("many", up: true) == "many")
        let large = SettingField(id: "n", label: "N", kind: .number, placeholder: "30", step: 10)
        #expect(large.stepped("", up: true) == "40")
        #expect(large.stepped(String(Int.max), up: true) == String(Int.max))
    }

    @Test func aTypedValueIsTidied() {
        let port = SettingField(id: "port", label: "Port", kind: .number, range: 1...65535)
        #expect(port.tidied(" 80 ", was: "") == "80")
        #expect(port.tidied("70000", was: "80") == "65535")
        #expect(port.tidied("many", was: "80") == "80")
        #expect(port.tidied("", was: "80") == "")
        #expect(port.stepped("80", up: true) == "80")
        let model = SettingField(id: "m", label: "M", kind: .combo([.init("l", "Large")]))
        #expect(model.shown("l") == "Large" && model.shown("other") == "other")
        #expect(model.tidied(" Large ", was: "") == "l" && model.tidied("other", was: "l") == "other")
        #expect(SettingField(id: "a", label: "A").tidied(" x\n", was: "") == "x")
        #expect(SettingField(id: "a", label: "A", kind: .secret).tidied(" x ", was: "") == " x ")
    }
}
