import AppKit
import os
import PluginHost
import SettingFields
import SwiftUI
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

    private static let logo =
        #"<svg xmlns="http://www.w3.org/2000/svg" width="8" height="8"><rect width="8" height="8"/></svg>"#

    private func folder(_ id: String) -> URL { root.appendingPathComponent("source/\(id)") }

    private func addPlugin(_ id: String) throws {
        try FileManager.default.createDirectory(at: folder(id), withIntermediateDirectories: true)
        let manifest = """
            {"id": "\(id)", "name": "\(id)", "version": "1", "api": 1, "program": "run.sh", "logo": "logo.svg", "interpreter": "sh",
             "provides": {"tickets": {}}, "settings": {"fields": [
                {"id": "site", "type": "text", "label": "Site"}, {"id": "token", "type": "secret", "label": "Token"},
                {"id": "account", "type": "status", "label": "Account"}, {"id": "check", "type": "button", "label": "Check"}]}}
            """
        try Data(manifest.utf8).write(to: folder(id).appendingPathComponent("plugin.json"))
        try Data(Self.logo.utf8).write(to: folder(id).appendingPathComponent("logo.svg"))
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
        await waitUntil(condition)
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

    private func archive(_ id: String) throws -> URL {
        let file = root.appendingPathComponent("\(id).zip")
        try? FileManager.default.removeItem(at: file)
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.currentDirectoryURL = folder(id).deletingLastPathComponent()
        zip.arguments = ["-qr", file.path, id]
        try zip.run()
        zip.waitUntilExit()
        try FileManager.default.removeItem(at: folder(id))
        return file
    }

    @Test func aPluginIsInstalledUpdatedAndRemovedWhileTheAppRuns() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try addPlugin("other")
        let store = makeStore()
        defer { store.stopForQuit() }
        #expect(store.entries.map(\.id) == ["other"])

        try addPlugin("jira")
        try await store.install(try await store.examine(try archive("jira")))
        #expect(store.entries.map(\.id) == ["jira", "other"])
        let first = try #require(store.entries.first)
        #expect(first.isInstalled && !store.entries[1].isInstalled)
        store.set("example", for: try field("site", first), of: first)
        store.set("hunter2", for: try field("token", first), of: first)
        await store.ask(first)
        #expect(await eventually { first.status == .running })

        // An update, with the first still running.
        try addPlugin("jira")
        let manifest = folder("jira").appendingPathComponent("plugin.json")
        try Data(text(manifest).replacingOccurrences(of: #""version": "1""#, with: #""version": "2""#).utf8).write(to: manifest)
        let update = try await store.examine(try archive("jira"))
        #expect(update.installed?.version == "1")
        try await store.install(update)
        #expect(await eventually { first.status == .off })
        let second = try #require(store.entries.first)
        #expect(store.entries.count == 2 && second !== first && second.version == "2")
        #expect(second.values == ["site": "example"])
        await store.ask(second)
        #expect(await eventually { second.status == .running })
        #expect(second.secrets == ["token": "hunter2"])
        // It is there after a launch too.
        #expect(makeStore().entries.map(\.version) == ["2", "1"])

        try await store.remove(second)
        #expect(store.entries.map(\.id) == ["other"])
        #expect(await eventually { second.status == .off })
        #expect(await eventually { secrets.kept.withLock { $0.isEmpty } })
        // Past the time in which a change of settings would be saved or read.
        try await Task.sleep(for: .milliseconds(500))
        for left in ["settings/jira", "state/installed/jira", "state/data/jira", "state/logs/jira.log"] {
            #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(left).path), "\(left)")
        }

        // A plugin has to have an icon that can be shown.
        try addPlugin("jira")
        try Data("not a picture".utf8).write(to: folder("jira").appendingPathComponent("logo.svg"))
        let pictureless = try archive("jira")
        await #expect(throws: PluginManifest.Problem.self) { try await store.examine(pictureless) }
        await store.problems.prepareToShow()
        #expect(text(store.problems.url).contains("jira.zip: Its icon, logo.svg, is not a picture TTYrant can show."))

        // One that was not installed from a file stays as it is.
        try addPlugin("other")
        let taken = try archive("other")
        try addPlugin("other")
        await #expect(throws: PluginManifest.Problem.self) { try await store.examine(taken) }
        try await store.remove(try #require(store.entries.first))
        #expect(store.entries.map(\.id) == ["other"])
    }

    @Test func settingsShowOnlyWhileThePluginIsOn() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try addPlugin("jira")
        let store = makeStore()
        let entry = try #require(store.entries.first)
        #expect(entry.hasSettings)
        store.turn(entry, on: false)
        #expect(!entry.hasSettings)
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

    /// A setting that is typed or chosen, in the form of the settings window.
    @Test func aSettingIsPickedOrTypedInAComboBox() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try addPlugin("jira")
        let manifest = """
            {"id": "jira", "name": "jira", "version": "1", "api": 1, "program": "run.sh", "logo": "logo.svg", "interpreter": "sh",
             "provides": {"tickets": {}}, "settings": {"fields": [
                {"id": "site", "type": "text", "label": "Site"},
                {"id": "model", "type": "choice", "label": "Model", "custom": true, "choices": [
                    {"value": "s", "label": "Small", "note": "Quick."}, {"value": "l", "label": "Large", "note": "Slow."}]},
                {"id": "size", "type": "choice", "label": "Size", "custom": true, "choices": [{"value": "1", "label": "One"}],
                 "when": {"field": "site", "is": ["never"], "otherwise": "dim"}}]}}
            """
        try Data(manifest.utf8).write(to: folder("jira").appendingPathComponent("plugin.json"))
        let store = makeStore()
        let entry = try #require(store.entries.first)
        let view = NSHostingView(
            rootView: Form { PluginSettingsRows(store: store, entry: entry) }.formStyle(.grouped).frame(width: 520, height: 300))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = view
        window.orderFrontRegardless()

        func boxes(in view: NSView) -> [NSComboBox] {
            (view as? NSComboBox).map { [$0] } ?? view.subviews.flatMap(boxes)
        }
        func box(_ label: String) -> NSComboBox? { boxes(in: view).first { $0.accessibilityLabel() == label } }
        #expect(await eventually { box("Model") != nil && box("Size") != nil })
        let model = try #require(box("Model"))
        #expect(model.placeholderString == "Small" && model.stringValue.isEmpty)
        #expect(await eventually { model.isEnabled && box("Size")?.isEnabled == false })

        // Picked: kept at once, by its value.
        model.selectItem(at: 1)
        #expect(entry.values["model"] == "l")
        #expect(await eventually { model.stringValue == "Large" })

        func gap() -> CGFloat? {
            box("Size").map { abs($0.convert($0.bounds, to: nil).midY - model.convert(model.bounds, to: nil).midY) }
        }
        let noted = try #require(gap())

        // Typed: kept once the field is left, without the spaces around it.
        func type(_ text: String) throws {
            #expect(window.makeFirstResponder(model))
            let editor = try #require(model.currentEditor() as? NSTextView)
            editor.selectAll(nil)
            editor.insertText(text, replacementRange: editor.selectedRange())
        }
        try type(" mine ")
        #expect(entry.values["model"] == "l")
        window.makeFirstResponder(nil)
        #expect(entry.values["model"] == "mine")
        #expect(model.stringValue == "mine")
        // It has no note, so the row below moves up. The form is up to date then.
        #expect(await eventually { gap().map { $0 < noted - 5 } ?? false })

        // Escape puts back what is set, and leaves the field.
        try type("other")
        model.currentEditor()?.doCommand(by: #selector(NSResponder.cancelOperation))
        #expect(model.stringValue == "mine")
        #expect(model.currentEditor() == nil)
        #expect(entry.values["model"] == "mine")

        // A label typed out is that choice.
        try type("Small")
        window.makeFirstResponder(nil)
        #expect(entry.values["model"] == "s")
        #expect(await eventually { model.stringValue == "Small" })
    }
}
