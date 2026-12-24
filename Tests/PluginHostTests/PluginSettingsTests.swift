import Foundation
import os
import PluginKit
import SettingFields
import Testing
@testable import PluginHost

struct PluginSettingsTests {
    private static let jira: JSON = [
        "section": "ticketing",
        "fields": [
            ["id": "site", "type": "text", "label": "Site", "required": true, "placeholder": "such as example.atlassian.net"],
            ["id": "token", "type": "secret", "label": "API Token"],
            ["id": "via", "type": "choice", "label": "Through", "choices": [
                ["value": "direct", "label": "Directly"], ["value": "proxy", "label": "A proxy", "note": "Slower."],
            ]],
            ["id": "port", "type": "number", "label": "Port", "min": 1, "max": 65535, "when": ["field": "via", "is": ["proxy"]]],
            ["id": "checks", "type": "switch", "label": "Check"],
            ["id": "ca", "type": "file", "label": "Certificate", "when": ["field": "checks", "is": [true], "otherwise": "dim"]],
            ["id": "hologram", "type": "hologram", "label": "From a newer app"],
            ["id": "account", "type": "status", "label": "Account"],
            ["id": "check", "type": "button", "label": "Check Again"],
        ],
    ]

    private func problem(_ fields: JSON) -> String? {
        do {
            _ = try PluginSettings(["fields": fields])
            return nil
        } catch {
            return "\(error)"
        }
    }

    @Test func readsWhatIsDeclaredAndLeavesOutWhatItDoesNotKnow() throws {
        let form = try PluginSettings(Self.jira)
        #expect(form.section == "ticketing")
        #expect(form.items.map(\.id) == ["site", "token", "via", "port", "checks", "ca", "account", "check"])
        #expect(form.fields[0].isRequired)
        #expect(form.fields[3].range == 1...65535)
        #expect(form.fields[3].condition == .init("via", in: ["proxy"]))
        #expect(form.fields[5].condition == .init("checks", in: ["true"], hides: false))
        #expect(form.hasStatus)
    }

    @Test func saysWhatIsWrong() {
        #expect(problem("none") == "Its settings have no list of \"fields\".")
        #expect(problem([["type": "text", "label": "A"]]) == "One of its settings has no id.")
        #expect(problem([["id": "a", "label": "A"]]) == "Its setting \"a\" has no type.")
        #expect(problem([["id": "a", "type": "text"]]) == "Its setting \"a\" has no label.")
        #expect(problem([["id": "a", "type": "choice", "label": "A"]]) == "Its setting \"a\" has no choices.")
        #expect(problem([["id": "a", "type": "number", "label": "A", "min": 2, "max": 1]]) != nil)
        let twice: JSON = ["id": "a", "type": "text", "label": "A"]
        #expect(problem([twice, twice]) == "It has two settings with the id \"a\".")
        // One that depends on itself, one below it or a secret.
        let depends: JSON = ["id": "b", "type": "text", "label": "B", "when": ["field": "a", "is": ["x"]]]
        #expect(problem([depends, twice]) != nil)
        #expect(problem([twice, depends]) == nil)
        #expect(problem([["id": "a", "type": "secret", "label": "A"], depends]) != nil)
    }

    @Test func takesOnlyWhatIsRightFromTheFile() throws {
        let form = try PluginSettings(Self.jira)
        let values = form.values(from: [
            "site": "example", "token": "typed in by hand", "via": "pigeon", "port": 70000, "checks": "yes", "other": 1,
        ])
        #expect(values == ["site": "example"])
        #expect(form.values(from: ["via": "proxy", "port": 80, "checks": true]) == ["via": "proxy", "port": "80", "checks": "true"])
        #expect(form.values(from: nil) == [:])
    }

    @Test func aSecretIsNeverForTheFile() throws {
        let form = try PluginSettings(Self.jira)
        #expect(form.stored("hunter2", for: form.fields[1]) == nil)
        #expect(form.stored("example", for: form.fields[0]) == "example")
        #expect(form.stored("80", for: form.fields[3]) == 80)
        #expect(form.stored("false", for: form.fields[4]) == false)
        #expect(form.stored("", for: form.fields[0]) == nil)
    }

    @Test func handsOverWhatAppliesWithItsDefaults() throws {
        let form = try PluginSettings(Self.jira)
        #expect(form.handed(["port": "80", "ca": "/ca.pem"]) == ["via": "direct", "checks": false])
        #expect(
            form.handed(["site": "x", "token": " s ", "via": "proxy", "port": "80", "checks": "true", "ca": "~/ca.pem"]) == [
                "site": "x", "token": " s ", "via": "proxy", "port": 80, "checks": true,
                "ca": .string(NSHomeDirectory() + "/ca.pem"),
            ])
    }

    @Test func whatDependsOnAFieldThatDoesNotApplyDoesNotEither() throws {
        let form = try PluginSettings(["fields": [
            ["id": "a", "type": "switch", "label": "A"],
            ["id": "b", "type": "switch", "label": "B", "when": ["field": "a", "is": [true]]],
            ["id": "c", "type": "text", "label": "C", "when": ["field": "b", "is": [true]]],
        ]])
        #expect(form.applies(form.items[2], in: ["a": "true", "b": "true"]))
        #expect(!form.applies(form.items[2], in: ["b": "true"]))
    }

    @Test func aStatusIsOnlyAskedOfAPluginThatHasSomethingToAnswer() async throws {
        let plain = try Rig(manifest: ["settings": ["fields": [["id": "a", "type": "text", "label": "A"]]]])
        #expect(await failure { try await plain.connection.call(PluginSettings.status) } == .notDeclared)
        let rig = try Rig(manifest: ["settings": Self.jira])
        let answer = try await rig.connection.call(PluginSettings.status)
        let form = try PluginSettings(Self.jira)
        #expect(form.answers(answer) == ["account": .init(text: "Signed in to nothing")])
    }
}

/// How settings reach a plugin.
struct PluginSettingsHandoverTests {
    /// Settings that wait until they are let through, as behind a Keychain prompt.
    private final class Gate: Sendable {
        let isOpen = OSAllocatedUnfairLock(initialState: false)
        func settings() async -> [String: JSON] {
            while !isOpen.withLock({ $0 }) { try? await Task.sleep(for: .milliseconds(5)) }
            return ["site": "old"]
        }
    }

    private func makeSupervisor(_ root: URL, settings: @escaping PluginConnection.Settings) throws -> PluginSupervisor {
        PluginSupervisor(
            try Rig.makePlugin(in: root), isOn: true, folders: PluginFolders(root: root), appVersion: "0.0.0",
            settings: settings)
    }

    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("plugin-host-\(UUID().uuidString)")

    @Test func comeWithTheGreetingAndAgainWhenTheyChange() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let latest = OSAllocatedUnfairLock(initialState: ["site": JSON.string("one")])
        let supervisor = try makeSupervisor(root) { latest.withLock { $0 } }
        defer { supervisor.turn(on: false) }
        #expect(!supervisor.isUp)
        let pid = try await supervisor.call(method("pid"))
        #expect(supervisor.isUp)
        #expect(try await supervisor.call(method("settings")) == ["site": "one"])

        latest.withLock { $0 = ["site": "two"] }
        supervisor.update(["site": "two"])
        #expect(try await supervisor.call(method("settings")) == ["site": "two"])
        #expect(try await supervisor.call(method("pid")) == pid)

        // One started again after a crash has them too.
        _ = await failure { try await supervisor.call(method("crash")) }
        #expect(try await supervisor.call(method("settings")) == ["site": "two"])
    }

    @Test func aChangeWhileTheyAreReadIsNotLost() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let gate = Gate()
        let supervisor = try makeSupervisor(root) { await gate.settings() }
        defer { supervisor.turn(on: false) }
        let call = Task { try await supervisor.call(method("settings")) }
        #expect(await eventually { supervisor.isUp })
        try await Task.sleep(for: .milliseconds(50))
        supervisor.update(["site": "new"])
        try await Task.sleep(for: .milliseconds(50))
        gate.isOpen.withLock { $0 = true }
        #expect(try await call.value == ["site": "new"])
    }

    /// The user may take a while over the Keychain's prompt, which is not the plugin's doing.
    @Test func theTimeTheyTakeToReadIsNotTheCalls() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let gate = Gate()
        let supervisor = try makeSupervisor(root) { await gate.settings() }
        let call = Task { await failure { try await supervisor.call(method("pid", timeLimit: 0.1)) } }
        #expect(await eventually { supervisor.isUp })
        try await Task.sleep(for: .milliseconds(500))
        supervisor.turn(on: false)
        // Still waiting until then, and not timed out.
        #expect(await call.value == .ended(.stopped, .notSent))
        gate.isOpen.withLock { $0 = true }
    }

    /// The Keychain's prompt can be up for long enough to change the app's files.
    @Test func whetherItMayStartIsAskedAfterTheyAreRead() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let gate = Gate()
        let supervisor = PluginSupervisor(
            try Rig.makePlugin(in: root), isOn: true, folders: PluginFolders(root: root), appVersion: "0.0.0",
            objection: { gate.isOpen.withLock { $0 } ? "Changed." : nil }, settings: { await gate.settings() })
        let call = Task { await failure { try await supervisor.call(method("pid")) } }
        #expect(await eventually { supervisor.isUp })
        try await Task.sleep(for: .milliseconds(100))
        gate.isOpen.withLock { $0 = true }
        #expect(await call.value == .ended(.unfit("Changed."), .notSent))
    }

    @Test func oneTurnedOffWhileTheyAreReadNeverStarts() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let gate = Gate()
        let supervisor = try makeSupervisor(root) { await gate.settings() }
        let call = Task { await failure { try await supervisor.call(method("pid")) } }
        #expect(await eventually { supervisor.isUp })
        supervisor.turn(on: false)
        #expect(await call.value == .ended(.stopped, .notSent))
        gate.isOpen.withLock { $0 = true }
        try await Task.sleep(for: .milliseconds(200))
        let runs = try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("running").path)
        #expect((runs ?? []).isEmpty)
    }
}
