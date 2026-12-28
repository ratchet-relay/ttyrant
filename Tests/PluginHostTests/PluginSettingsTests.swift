import Foundation
import os
import PluginKit
import SettingFields
import Testing
@testable import PluginHost

@Suite(.endsWhenStuck) struct PluginSettingsTests {
    private static let jira: JSON = [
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
        // The port breaks its rule, which the form says; the rest is of the wrong kind.
        #expect(values == ["site": "example", "port": "70000"])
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

    @Test func groupsComeAfterTheFieldsInNone() throws {
        let form = try PluginSettings([
            "fields": [["id": "a", "type": "switch", "label": "A"]],
            "groups": [
                ["title": "Server", "description": "Where it is.", "fields": [["id": "b", "type": "text", "label": "B"]]],
                ["title": "More", "fields": [["id": "c", "type": "text", "label": "C", "when": ["field": "a", "is": [true]]]]],
            ],
        ])
        #expect(form.groups.map(\.title) == [nil, "Server", "More"])
        #expect(form.groups[1].description == "Where it is.")
        #expect(form.items.map(\.id) == ["a", "b", "c"])
        #expect(form.applies(form.items[2], in: ["a": "true"]) && !form.applies(form.items[2], in: [:]))
    }

    @Test func saysWhatIsWrongWithAGroup() {
        func problem(_ settings: JSON) -> String? {
            do { _ = try PluginSettings(settings) } catch { return "\(error)" }
            return nil
        }
        let field: JSON = ["id": "a", "type": "text", "label": "A"]
        #expect(problem(["groups": [["title": "G", "fields": [field]]]]) == nil)
        #expect(problem([:]) != nil)
        #expect(problem(["fields": "none", "groups": []]) != nil)
        #expect(problem(["groups": "none"]) == "The \"groups\" of its settings are not a list.")
        #expect(problem(["groups": [["fields": [field]]]]) == "One of the groups of its settings has no title.")
        #expect(problem(["groups": [["title": "G"]]]) == "Its group of settings \"G\" has no list of \"fields\".")
        #expect(
            problem(["fields": [field], "groups": [["title": "G", "fields": [field]]]])
                == "It has two settings with the id \"a\".")
    }

    @Test func refusesRulesThatMakeNoSense() {
        func problem(_ key: String, _ value: JSON) -> String? {
            self.problem([["id": "a", "type": "text", "label": "A", "maxLength": 5, key: value]])
        }
        #expect(problem("pattern", "[a-") == "Its setting \"a\" has a pattern that is not a valid regular expression.")
        #expect(problem("pattern", 5) != nil)
        #expect(problem("minLength", 6) == "Its setting \"a\" has a minLength above its maxLength.")
        #expect(problem("minLength", -1) != nil)
        #expect(problem("step", 0) != nil)
        #expect(problem("format", "from a newer app") == nil)
    }

    @Test func aValueThatBreaksItsRuleIsKeptButNotHandedOver() throws {
        let form = try PluginSettings(["fields": [
            ["id": "key", "type": "text", "label": "Key", "pattern": "[A-Z]+|[A-Z]+-", "message": "Use capitals."],
            ["id": "port", "type": "number", "label": "Port", "min": 1, "max": 9, "step": 2],
            ["id": "url", "type": "text", "label": "Address", "format": "url"],
            ["id": "token", "type": "secret", "label": "Token", "minLength": 3, "maxLength": 4],
            ["id": "model", "type": "choice", "label": "Model", "custom": true, "pattern": "x.*", "choices": [
                ["value": "large", "label": "The Large One"],
            ]],
        ]])
        #expect(form.fields[1].step == 2)
        let stored: JSON = ["key": "abc", "port": 10, "url": "example.com", "model": "small"]
        let wrong = form.values(from: stored).merging(["token": "12345"]) { $1 }
        #expect(form.fields.map { $0.problem(with: wrong[$0.id] ?? "") } == [
            "Use capitals.", "Port must be a number from 1 to 9.",
            "Address must be a web address, such as https://example.com.", "Token must have at most 4 characters.",
            "Model is not in the right form.",
        ])
        #expect(form.handed(wrong) == [:])

        let right = form.values(from: ["key": " AB- ", "port": 9, "url": "https://example.com/a", "model": "xl"])
            .merging(["token": "1 3 "]) { $1 }
        #expect(form.fields.allSatisfy { $0.problem(with: right[$0.id] ?? "") == nil })
        #expect(form.handed(right) == ["key": "AB-", "port": 9, "url": "https://example.com/a", "model": "xl", "token": "1 3 "])
        // A listed choice is right whatever the pattern, and the first stands for none.
        #expect(form.handed([:]) == ["model": "large"])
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
@Suite(.endsWhenStuck) struct PluginSettingsHandoverTests {
    /// Settings that wait until they are let through, as behind a Keychain prompt.
    private final class Gate: Sendable {
        let isOpen = OSAllocatedUnfairLock(initialState: false)
        /// What they are now. A reading that began before a change has the old ones.
        let latest = OSAllocatedUnfairLock(initialState: ["site": JSON.string("old")])
        func settings() async -> PluginSettingValues {
            let read = latest.withLock { $0 }
            while !isOpen.withLock({ $0 }) { try? await Task.sleep(for: .milliseconds(5)) }
            return PluginSettingValues(read)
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
        let supervisor = try makeSupervisor(root) { PluginSettingValues(latest.withLock { $0 }) }
        defer { supervisor.turn(on: false) }
        #expect(!supervisor.isUp)
        let pid = try await supervisor.call(method("pid"))
        #expect(supervisor.isUp)
        #expect(try await supervisor.call(method("settings")) == ["site": "one"])

        latest.withLock { $0 = ["site": "two"] }
        supervisor.update(PluginSettingValues(["site": "two"]))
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
        gate.latest.withLock { $0 = ["site": "new"] }
        supervisor.update(PluginSettingValues(["site": "new"]))
        try await Task.sleep(for: .milliseconds(50))
        gate.isOpen.withLock { $0 = true }
        // The greeting has what was read. What it was told meanwhile is not kept for it, as that may be
        // older than what the run before this one had kept last: they are read again once it has started,
        // and the call that waited goes to it only behind them.
        #expect(try await call.value == ["site": "new"])
    }

    /// As a status asked right after a sign-in, of a plugin that is just starting.
    @Test func aCallMadeAfterAChangeNeverGetsThereAheadOfIt() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let gate = Gate()
        let supervisor = try makeSupervisor(root) {
            // The reading after the greeting takes a while too.
            let read = await gate.settings()
            try? await Task.sleep(for: .milliseconds(200))
            return read
        }
        defer { supervisor.turn(on: false) }
        let first = Task { try await supervisor.call(method("pid")) }
        #expect(await eventually { supervisor.isUp })
        try await Task.sleep(for: .milliseconds(50))
        gate.latest.withLock { $0 = ["site": "new"] }
        supervisor.update(PluginSettingValues(["site": "new"]))
        let asked = Task { try await supervisor.call(method("settings")) }
        try await Task.sleep(for: .milliseconds(50))
        gate.isOpen.withLock { $0 = true }
        _ = try await first.value
        #expect(try await asked.value == ["site": "new"])
        // And those made while they were read again.
        #expect(try await supervisor.call(method("settings")) == ["site": "new"])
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
            objection: { gate.isOpen.withLock { $0 } ? .unfit("Changed.") : nil }, settings: { await gate.settings() })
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

    // MARK: An account

    private static func account(_ fields: JSON, link: JSON? = nil) -> JSON {
        var account: [String: JSON] = ["name": "Jira", "fields": fields]
        account["link"] = link
        return ["account": .object(account)]
    }
    private static let site: JSON = ["id": "site", "type": "text", "label": "Site", "required": true]
    private static let token: JSON = ["id": "token", "type": "secret", "label": "Token", "required": true]

    @Test func anAccountIsApartFromTheOtherSettings() throws {
        let form = try PluginSettings(Self.account([Self.site, Self.token], link: ["label": "Get one", "url": "https://example.com"]))
        #expect(form.groups.isEmpty)
        #expect(form.account?.link?.url.absoluteString == "https://example.com")
        #expect(form.items.map(\.id) == ["site", "token", PluginSettings.accountStatus])
        #expect(form.hasStatus)
        #expect(form.handed(["site": "a", "token": "b"]) == ["site": "a", "token": "b"])
        #expect(!form.isSignedIn(["site": "a"]))
        #expect(form.isSignedIn(["site": "a", "token": "b"]))
    }

    @Test(arguments: [
        account([]), account([site]), account([token, token]), account([token], link: ["label": "x", "url": "file:///etc"]),
        account([token, ["id": "on", "type": "switch", "label": "On"]]),
        account([["id": "account", "type": "secret", "label": "Token", "required": true]]),
    ])
    func anAccountThatCannotBeSignedInTo(_ json: JSON) {
        #expect(throws: PluginManifest.Problem.self) { try PluginSettings(json) }
    }
}
