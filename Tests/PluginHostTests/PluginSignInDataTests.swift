import Foundation
import os
import PluginKit
import Testing
@testable import PluginHost

/// What a manifest says for a sign-in the plugin does itself, and how a run gives way to the next.
@Suite(.endsWhenStuck) struct PluginSignInDataTests {
    private func manifest(_ changes: [String: JSON]) throws -> PluginManifest {
        var fields: [String: JSON] = [
            "id": "desk", "name": "Desk", "version": "1", "api": 1, "program": "run", "logo": "logo",
            "provides": ["pulls": [:]],
        ]
        fields.merge(changes) { $1 }
        return try PluginManifest(JSONEncoder().encode(fields))
    }

    private func problem(_ changes: [String: JSON]) -> String? {
        do {
            _ = try manifest(changes)
            return nil
        } catch {
            return (error as? PluginManifest.Problem)?.detail ?? "\(error)"
        }
    }

    private func account(_ parts: [String: JSON]) -> [String: JSON] {
        var account: [String: JSON] = ["name": "Desk"]
        account.merge(parts) { $1 }
        return ["settings": ["account": .object(account)]]
    }

    @Test func anAccountCanHaveAButtonAndASecretOnlyThePluginWrites() throws {
        let form = try #require(
            try manifest(
                account([
                    "button": ["id": "signIn", "label": "Sign In"],
                    "fields": [["id": "session", "type": "kept", "label": "Session"], ["id": "renewal", "type": "kept", "label": "Renewal"]],
                ])
            ).settings)
        let account = try #require(form.account)
        #expect(account.button == .init(id: "signIn", label: "Sign In"))
        // Never drawn: the form has nothing to type in.
        #expect(account.fields.isEmpty)
        #expect(account.kept.map(\.id) == ["session", "renewal"])
        #expect(form.secretFields.map(\.id) == ["session", "renewal"])
        #expect(form.hasStatus && form.asksPlugin)
        // Signed in to once the plugin has had any one of them kept: not every sign-in has them all.
        #expect(!form.isSignedIn([:]))
        #expect(!form.isSignedIn(["session": "", "renewal": ""]))
        #expect(form.isSignedIn(["session": "s"]))
        #expect(form.isSignedIn(["renewal": "r"]))
        #expect(form.isSignedIn(["session": "s", "renewal": "r"]))
        // Handed over like any other.
        #expect(form.handed(["session": "s"]) == ["session": "s"])
        // Never in the settings file.
        #expect(form.stored("s", for: account.kept[0]) == nil)
        #expect(form.values(from: ["session": "s", "renewal": "r"]).isEmpty)
    }

    @Test func aButtonAndAKeptSecretGoTogether() {
        let button: JSON = ["id": "signIn", "label": "Sign In"]
        let kept: JSON = ["id": "session", "type": "kept", "label": "Session"]
        let typed: JSON = ["id": "token", "type": "secret", "label": "Token", "required": true]
        #expect(problem(account(["button": button, "fields": [kept]])) == nil)
        #expect(problem(account(["fields": [typed]])) == nil)
        #expect(problem(account(["fields": [kept]])) == "Its account \"Desk\" needs a button and a kept field, or neither.")
        #expect(problem(account(["button": button, "fields": [typed]])) == "Its account \"Desk\" needs a button and a kept field, or neither.")
        // The button is all that is drawn of such an account, so nothing could be typed into these.
        let text: JSON = ["id": "site", "type": "text", "label": "Site"]
        for field in [typed, text, ["id": "site", "type": "text", "label": "Site", "required": true]] {
            #expect(
                problem(account(["button": button, "fields": [kept, field]]))
                    == "Its account \"Desk\" has a button, and so cannot have fields that are typed in.")
        }
        #expect(problem(account(["button": ["id": "signIn"], "fields": [kept]])) == "The button of its account \"Desk\" needs an id and a label.")
        #expect(
            problem(account(["button": ["id": "session", "label": "Sign In"], "fields": [kept]]))
                == "It has two settings with the id \"session\".")
        #expect(problem(account(["fields": [["id": "site", "type": "text", "label": "Site"]]])) == "Its account \"Desk\" has no secret that is required.")
        // Outside of an account there is nobody to have it written.
        #expect(try! manifest(["settings": ["fields": [kept]]]).settings?.fields.isEmpty == true)
    }

    @Test func theHostsItMayOpenPagesOnAreListedWordForWord() throws {
        #expect(try manifest([:]).pages.hosts.isEmpty)
        #expect(try manifest(["pages": ["github.com", "id.example.co.uk"]]).pages.hosts == ["github.com", "id.example.co.uk"])
        for bad: JSON in [
            "*.github.com", "github.com:443", "https://github.com", "github.com/login", "GitHub.com", "localhost", "", ".com",
            "github..com", "-a.com", "user@github.com", 7,
        ] {
            #expect(problem(["pages": [bad]]) != nil, "\(bad)")
        }
        #expect(problem(["pages": "github.com"]) == "Its \"pages\" are not a list.")
    }

    @Test func theCommandsThatPublishAreData() throws {
        #expect(try manifest([:]).pullCommands.isEmpty)
        let listed = try manifest(["provides": ["pulls": ["commands": [["gh", "pr", "create"], ["glab", "mr", "create"]]]]])
        #expect(listed.pullCommands == [["gh", "pr", "create"], ["glab", "mr", "create"]])
        for bad: JSON in [["gh pr create"], [[]], [["gh", 1]], [["gh", ""]], [["gh", "pr create"]], "gh"] {
            #expect(problem(["provides": ["pulls": ["commands": bad]]]) != nil, "\(bad)")
        }
    }

    @Test func aStatusCanCarryALinkWhichIsHeldToTheRulesOfAPage() throws {
        let form = try #require(
            try manifest(
                account(["button": ["id": "signIn", "label": "Sign In"], "fields": [["id": "session", "type": "kept", "label": "S"]]])
            ).settings)
        let pages = PluginPages(hosts: ["example.com"])
        func answer(_ link: JSON) -> PluginSettings.Answer? {
            form.answers(["account": ["text": "Kept out", "problem": true, "signIn": true, "link": link]], pages: pages)["account"]
        }
        let good = try #require(answer(["label": "Approve", "url": "https://example.com/orgs/o/approve"]))
        #expect(good.link == .init(label: "Approve", url: try #require(URL(string: "https://example.com/orgs/o/approve"))))
        #expect(good.isProblem && good.needsSignIn && good.text == "Kept out")
        // Whether there is a sign-in to end is the plugin's to say, and it has to say so.
        #expect(!good.canSignOut)
        #expect(form.answers(["account": ["text": "Expired", "signOut": true]], pages: pages)["account"]?.canSignOut == true)
        // The row is still shown, without the link.
        for bad: JSON in [
            ["label": "Approve", "url": "https://evil.test/"], ["label": "Approve", "url": "http://example.com/"],
            ["label": "Approve", "url": "https://user@example.com/"], ["label": "Approve", "url": "https://example.com:8443/"],
            ["label": "", "url": "https://example.com/"], ["url": "https://example.com/"], "https://example.com/",
        ] {
            let answer = try #require(answer(bad))
            #expect(answer.link == nil && answer.text == "Kept out", "\(bad)")
        }
        // No host listed, no link.
        #expect(form.answers(["account": ["text": "a", "link": ["label": "b", "url": "https://example.com/"]]])["account"]?.link == nil)
        #expect(form.answers(["account": ["text": "a"]])["account"] == .init(text: "a"))
    }

    // MARK: One run after another

    @Test func aNewRunStartsOnlyOnceTheLastOnesProcessIsGoneAndIsGivenWhatThatKept() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("plugin-host-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let seen = OSAllocatedUnfairLock(initialState: [String]())
        let kept = OSAllocatedUnfairLock<String?>(initialState: nil)
        var limits = PluginConnection.Limits()
        limits.finish = 5
        let supervisor = PluginSupervisor(
            try Rig.makePlugin(in: root, manifest: Rig.account), isOn: true, folders: PluginFolders(root: root),
            appVersion: "0.0.0", limits: limits,
            settings: {
                seen.withLock { $0.append("settings") }
                return PluginSettingValues(kept.withLock { $0 }.map { ["session": .string($0)] } ?? [:])
            },
            onKeep: { _, value, done in
                seen.withLock { $0.append("keep \(value ?? "nil")") }
                kept.withLock { $0 = value }
                done(nil)
            })
        defer { supervisor.turn(on: false) }
        // As it is stopped, it takes its time and then has a secret kept, as with a token it was just renewing.
        let data = root.appendingPathComponent("data/test-plugin")
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        try Data("sleep 400\nkeep session renewed\n".utf8).write(to: data.appendingPathComponent("last-words"))
        func pid() async throws -> pid_t { pid_t(try #require(try await supervisor.call(method("pid")).integer)) }

        let first = try await pid()
        #expect(try await supervisor.call(method("settings")) == [:])
        supervisor.restart()
        #expect(try await supervisor.call(method("settings")) == ["session": "renewed"])
        #expect(!isRunning(first))
        #expect(seen.withLock { $0 } == ["settings", "keep renewed", "settings"])

        // Turned off and on again.
        let second = try await pid()
        try Data("sleep 400\nkeep session again\n".utf8).write(to: data.appendingPathComponent("last-words"))
        supervisor.turn(on: false)
        supervisor.turn(on: true)
        #expect(try await supervisor.call(method("settings")) == ["session": "again"])
        #expect(!isRunning(second))
        #expect(seen.withLock { $0 }.suffix(2) == ["keep again", "settings"])

        // Turned off to have something done once it is gone: nothing starts it meanwhile.
        let third = try await pid()
        try Data("sleep 400\nkeep session last\n".utf8).write(to: data.appendingPathComponent("last-words"))
        supervisor.turn(on: false)
        let early = Task { await failure { try await supervisor.call(method("pid")) } }
        await supervisor.gone()
        #expect(!isRunning(third))
        #expect(kept.withLock { $0 } == "last")
        #expect(await early.value == .off)
        supervisor.turn(on: true)
        #expect(try await pid() != third)
    }

    /// The proposal: outside of a quit, 15 seconds to finish before it is asked to end.
    @Test func aStoppedPluginHasFifteenSecondsToFinish() {
        #expect(PluginConnection.Limits().finish == 15)
        #expect(PluginConnection.Limits().stop == 1)
    }

    @Test func oneWithNothingToFinishEndsAtOnceAndOneThatHangsIsMadeTo() async throws {
        let clock = ContinuousClock()
        let quick = try Rig(manifest: Rig.account) { $0.finish = 30 }
        _ = try await quick.pid()
        quick.connection.stop()
        #expect(await clock.measure { await quick.connection.gone() } < .seconds(5))

        let frozen = try Rig(manifest: Rig.account) {
            $0.finish = 0.5
            $0.stop = 0.2
        }
        let pid = try await frozen.pid()
        async let call = failure { try await frozen.connection.call(method("freeze")) }
        try await Task.sleep(for: .milliseconds(200))
        frozen.connection.stop()
        let took = await clock.measure { await frozen.connection.gone() }
        _ = await call
        #expect(!isRunning(pid))
        // Not before it was given its time to finish, and not long after.
        #expect(took > .milliseconds(400) && took < .seconds(5), "\(took)")
    }
}
