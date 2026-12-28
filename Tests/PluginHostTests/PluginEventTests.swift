import Foundation
import os
import PluginKit
import Testing
@testable import PluginHost

/// What a plugin hears of unasked, and what it says unasked.
@Suite(.endsWhenStuck) struct PluginEventTests {
    private final class Fed: Sendable {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("plugin-events-\(UUID().uuidString)")
        let supervisor: PluginSupervisor
        private let news = OSAllocatedUnfairLock(initialState: [PluginUpdate]())

        init(events: [JSON], provides: JSON? = nil) throws {
            var manifest: [String: JSON] = ["events": .array(events)]
            if let provides { manifest["provides"] = provides }
            let plugin = try Rig.makePlugin(in: root, manifest: manifest)
            supervisor = PluginSupervisor(
                plugin, isOn: true, folders: PluginFolders(root: root), appVersion: "0.0.0",
                onUpdate: { [news] update in news.withLock { $0.append(update) } })
        }

        deinit {
            supervisor.turn(on: false)
            try? FileManager.default.removeItem(at: root)
        }

        var record: [String] {
            let text = try? String(contentsOf: root.appendingPathComponent("data/test-plugin/record"), encoding: .utf8)
            return (text ?? "").split(separator: "\n").map(String.init)
        }
        var updates: [PluginUpdate] { news.withLock { $0 } }
        var log: String { (try? String(contentsOf: supervisor.log.url, encoding: .utf8)) ?? "" }
    }

    private func context(_ agents: String..., isInFront: Bool = false) -> PluginContext {
        PluginContext(isInFront: isInFront, agents: agents.map { .init(id: $0, state: .idle) })
    }

    private func command(_ text: String) -> PluginEvent {
        var event = PluginEvent(.commandFinished)
        event.command = text
        return event
    }

    @Test func anEventItListsStartsItAndComesAfterTheContextInOrder() async throws {
        let fed = try Fed(events: ["session.started", "command.finished"])
        fed.supervisor.update(context("a", "b", isInFront: true))
        #expect(fed.supervisor.status == .idle)
        fed.supervisor.send(PluginEvent(.sessionStarted))
        for number in 1...3 { fed.supervisor.send(command("\(number)")) }
        let expected = [
            "context true a,b", "event session.started ", "event command.finished 1", "event command.finished 2",
            "event command.finished 3",
        ]
        #expect(await eventually { fed.record.count >= expected.count })
        #expect(fed.record == expected)
    }

    @Test func oneItDoesNotListNeitherReachesNorStartsIt() async throws {
        let fed = try Fed(events: ["session.started"])
        fed.supervisor.send(command("secret"))
        #expect(!fed.supervisor.isUp)
        fed.supervisor.send(PluginEvent(.sessionStarted))
        #expect(await eventually { fed.record.contains("event session.started ") })
        fed.supervisor.send(command("secret"))
        _ = try await fed.supervisor.call(method("echo"))
        #expect(!fed.record.contains { $0.contains("command") })
    }

    @Test func aPluginWithoutEventsIsNotToldHowThingsStand() async throws {
        let fed = try Fed(events: [])
        fed.supervisor.update(context("a"))
        _ = try await fed.supervisor.call(method("echo"))
        fed.supervisor.update(context("a", "b"))
        // The second answer comes after whatever the update would have sent.
        _ = try await fed.supervisor.call(method("echo"))
        #expect(!fed.record.contains { $0.hasPrefix("context") })
    }

    /// It needs no events for that, and no other plugin is told of them.
    @Test func onlyAPluginWithPullRequestsIsToldOfThem() async throws {
        let agent = PluginContext.Agent(id: "a", state: .idle, pulls: ["u"], awaitedPulls: ["u"])
        let context = PluginContext(agents: [agent])
        #expect(context.withoutPulls == PluginContext(agents: [.init(id: "a", state: .idle)]))
        for (events, provides, expected) in [
            ([], ["test": [:], "pulls": [:]], "pulls a u u"), (["session.started"], nil, "context false a"),
        ] as [([JSON], JSON?, String)] {
            let fed = try Fed(events: events, provides: provides)
            fed.supervisor.update(context)
            _ = try await fed.supervisor.call(method("echo"))
            #expect(await eventually { fed.record.contains(expected) })
            #expect(fed.record.contains { $0.hasPrefix("pulls") } == (provides != nil))
        }
    }

    /// They are kept up with also while nothing happens, and once it is turned on again.
    @Test func pullRequestsStartAPluginThatHasThem() async throws {
        let fed = try Fed(events: [], provides: ["pulls": [:]])
        fed.supervisor.update(PluginContext(agents: [.init(id: "a", state: .idle, pulls: [])]))
        #expect(!fed.supervisor.isUp)
        fed.supervisor.update(PluginContext(agents: [.init(id: "a", state: .idle, pulls: ["u"])]))
        #expect(await eventually { fed.record.filter { $0 == "pulls a u " }.count == 1 })
        fed.supervisor.turn(on: false)
        fed.supervisor.update(PluginContext(agents: [.init(id: "b", state: .idle, pulls: ["u"])]))
        #expect(!fed.supervisor.isUp)
        fed.supervisor.turn(on: true)
        #expect(await eventually { fed.record.contains("pulls b u ") })
    }

    /// One with tickets alone is not told where the agents work, as the user is not told that it is.
    @Test func ticketsOnScreenStartAPluginThatHasThem() async throws {
        let agent = PluginContext.Agent(
            id: "a", session: "s", state: .idle, folders: [.init(path: "/a", branch: "fix")], pulls: ["u"], tickets: ["t"])
        let (hidden, shown) = (
            PluginContext(agents: [agent], shownTickets: [], openTickets: []),
            PluginContext(agents: [agent], shownTickets: ["t"], openTickets: ["o"]))
        for (events, expected) in [([], "tickets a:t:-:0 t o"), (["session.started"], "tickets a:t:s:1 t o")] as [([JSON], String)] {
            let fed = try Fed(events: events, provides: ["tickets": [:]])
            fed.supervisor.update(hidden)
            #expect(!fed.supervisor.isUp)
            fed.supervisor.update(shown)
            #expect(await eventually { fed.record.contains(expected) })
            #expect(!fed.record.contains { $0.hasPrefix("pulls") })
        }
        // Another is neither told of them nor started for them.
        let other = try Fed(events: ["session.started"])
        other.supervisor.update(shown)
        #expect(!other.supervisor.isUp)
        _ = try await other.supervisor.call(method("echo"))
        #expect(await eventually { other.record.contains("context false a") })
        #expect(!other.record.contains { $0.hasPrefix("tickets") })
    }

    @Test func aChangedContextIsSentAndTheSameOneIsNot() async throws {
        let fed = try Fed(events: ["session.started"])
        fed.supervisor.update(context("a"))
        _ = try await fed.supervisor.call(method("echo"))
        fed.supervisor.update(context("a"))
        fed.supervisor.update(context("a", isInFront: true))
        #expect(await eventually { fed.record.contains("context true a") })
        #expect(fed.record == ["context false a", "context true a"])
    }

    @Test func afterACrashItIsToldAgainHowThingsStand() async throws {
        let fed = try Fed(events: ["system.woke"])
        fed.supervisor.update(context("a"))
        fed.supervisor.send(PluginEvent(.systemWoke))
        #expect(await eventually { fed.record.count >= 3 })
        #expect(fed.record == ["context false a", "event system.woke ", "context false a"])
    }

    @Test func oneThatIsOffMissesEventsAndKnowsHowThingsStandOnceItIsOn() async throws {
        let fed = try Fed(events: ["session.started"])
        fed.supervisor.turn(on: false)
        fed.supervisor.send(PluginEvent(.sessionStarted))
        fed.supervisor.update(context("a"))
        #expect(!fed.supervisor.isUp)
        fed.supervisor.turn(on: true)
        _ = try await fed.supervisor.call(method("echo"))
        #expect(await eventually { !fed.record.isEmpty })
        #expect(fed.record == ["context false a"])
    }

    /// Neither the app nor its calls wait for a plugin that does not read.
    @Test func oneThatDoesNotReadMissesEventsAndCanStillBeCalled() async throws {
        let rig = try Rig(manifest: ["events": ["command.finished"]]) {
            $0.queued = 1 << 20
            $0.silence = 60
        }
        _ = try await rig.connection.call(method("echo"))
        async let frozen = failure { try await rig.connection.call(method("freeze", timeLimit: 1)) }
        let text = String(repeating: "x", count: 1 << 16)
        for _ in 0..<40 { rig.connection.send(command(text)) }
        #expect(await eventually { rig.logged.contains("misses events") })
        // Taken, not turned away: it only has no answer.
        #expect(await failure { try await rig.connection.call(method("echo", timeLimit: 0.2)) } != .busy)
        _ = await frozen
        #expect(rig.ended.isEmpty)
    }

    @Test func itsNewsOfARoleItHasIsHeard() async throws {
        let fed = try Fed(events: [])
        _ = try await fed.supervisor.call(method("update"), ["role": "test", "content": ["n": 1]])
        #expect(await eventually { !fed.updates.isEmpty })
        #expect(fed.updates == [PluginUpdate(role: "test", cause: "e1", content: ["n": 1])])
    }

    @Test func itsNewsOfARoleItDoesNotHaveIsIgnored() async throws {
        let fed = try Fed(events: [])
        _ = try await fed.supervisor.call(method("update"), ["role": "tickets", "content": 1])
        #expect(await eventually { fed.log.contains("Ignored") })
        #expect(fed.updates.isEmpty)
    }

    @Test func farTooMuchNewsEndsIt() async throws {
        let rig = try Rig { $0.junk = 1 << 16 }
        let much = JSON.string(String(repeating: "x", count: 1 << 15))
        for _ in 0..<4 { _ = await failure { try await rig.connection.call(method("update"), ["role": "test", "content": much]) } }
        #expect(await eventually { rig.ended == [.flooded] })
    }

    @Test func anEventTheAppDoesNotHaveIsLoggedAndTheRestWork() async throws {
        let fed = try Fed(events: ["moon.rose", "session.started"])
        #expect(fed.supervisor.plugin.manifest.events == [.sessionStarted])
        fed.supervisor.send(PluginEvent(.sessionStarted))
        #expect(await eventually { fed.record.contains("event session.started ") })
        #expect(await eventually { fed.log.contains("does not have the event \"moon.rose\"") })
    }

    @Test func aPluginWithoutAProgramCannotListEvents() throws {
        let manifest = #"{"id":"a","name":"A","version":"1","api":1,"logo":"l","events":["session.started"]}"#
        let problem = #expect(throws: PluginManifest.Problem.self) { try PluginManifest(Data(manifest.utf8)) }
        #expect(problem?.detail?.contains("events") == true)
    }

    // MARK: Defaults of settings

    private func settings(_ fields: String) throws -> PluginSettings {
        try PluginSettings(try JSONDecoder().decode(JSON.self, from: Data(#"{"fields":[\#(fields)]}"#.utf8)))
    }

    @Test func aFieldThatIsNotSetHasItsDefault() throws {
        let settings = try settings(
            #"""
            {"id":"auto","type":"switch","label":"Auto","default":true},
            {"id":"every","type":"number","label":"Every","min":10,"default":30,"required":true,
             "when":{"field":"auto","is":[true]}},
            {"id":"how","type":"choice","label":"How","default":"b",
             "choices":[{"value":"a","label":"A"},{"value":"b","label":"B"}]}
            """#)
        #expect(settings.handed([:]) == ["auto": true, "every": 30, "how": "b"])
        #expect(settings.handed(["every": "60", "how": "a"]) == ["auto": true, "every": 60, "how": "a"])
        // Turned off by the user, which is not the same as not set.
        #expect(settings.handed(["auto": "false"]) == ["auto": false, "how": "b"])
        #expect(settings.fields[1].placeholder == "30")
        #expect(settings.fields[1].problem(with: "") == nil)
    }

    @Test(arguments: [
        #"{"id":"a","type":"number","label":"A","min":10,"default":5}"#, #"{"id":"a","type":"number","label":"A","default":"5"}"#,
        #"{"id":"a","type":"switch","label":"A","default":"true"}"#, #"{"id":"a","type":"secret","label":"A","default":"x"}"#,
        #"{"id":"a","type":"choice","label":"A","default":"z","choices":[{"value":"a","label":"A"}]}"#,
    ]) func aDefaultTheFieldCannotHaveIsRefused(_ field: String) {
        #expect(throws: PluginManifest.Problem.self) { try settings(field) }
    }

    /// Any plugin may say what it has asked of its platform.
    @Test func itsUsageIsHeardWithoutAPlaceInTheManifest() async throws {
        let fed = try Fed(events: [])
        _ = try await fed.supervisor.call(method("update"), ["role": "usage", "content": ["n": 1]])
        #expect(await eventually { !fed.updates.isEmpty })
        #expect(fed.updates.map(\.role) == [PluginUsage.role])
    }
}
