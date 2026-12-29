import Foundation
import PluginHost
import PluginKit
import Testing
import TTYrantKit
@testable import TTYrantUI

/// What the plugins are told of the agents.
@MainActor
struct PluginFeedTests {
    private final class Heard {
        var events: [PluginEvent] = []
        var contexts: [PluginContext] = []
    }

    private func listen(to feed: PluginFeed) -> Heard {
        let heard = Heard()
        feed.onEvent = { heard.events.append($0) }
        feed.onContext = { context, _ in heard.contexts.append(context) }
        return heard
    }

    private func hook(_ json: String) throws -> AgentEvent {
        try #require(AgentEvent(paneID: "p", payload: Data(json.utf8)))
    }

    @Test func aTurnIsToldFromItsPromptToItsEnd() throws {
        let store = AgentStore()
        let heard = listen(to: store.feed)
        store.apply(try hook(#"{"hook_event_name":"SessionStart","source":"startup","session_id":"s","cwd":"/nowhere"}"#))
        store.apply(try hook(#"{"hook_event_name":"UserPromptSubmit","prompt":"Go","session_id":"s","prompt_id":"t"}"#))
        store.apply(try hook(
            #"""
            {"hook_event_name":"PostToolUse","tool_name":"Bash","session_id":"s","prompt_id":"t","cwd":"/nowhere",
             "tool_input":{"command":"git push\necho done"},"tool_response":{"stdout":"done","stderr":"warned"}}
            """#))
        store.apply(try hook(#"{"hook_event_name":"Stop","session_id":"s","prompt_id":"t"}"#))

        // Which of the last two comes first is not promised.
        #expect(heard.events.map(\.name).prefix(3) == [.sessionStarted, .promptSent, .commandFinished])
        #expect(Set(heard.events.dropFirst(3).map(\.name)) == [.agentIdle, .turnEnded])
        #expect(heard.events.allSatisfy { $0.agent == "p" && $0.session == "s" })
        #expect(heard.events[0].reason == "startup")
        #expect(heard.events[0].folder == "/nowhere")
        #expect(heard.events[1].text == "Go")
        #expect(heard.events[2].command == "git push\necho done")
        #expect(heard.events[2].output == "done")
        #expect(heard.events[2].errors == "warned")
        #expect(heard.events[2].outcome == .finished)
        #expect(heard.events[2].turn == "t")
        #expect(heard.events.first { $0.name == .turnEnded }?.outcome == .finished)
        #expect(Set(heard.events.map(\.id)).count == heard.events.count)
        #expect(heard.contexts.last?.agents.map(\.state) == [.done])
    }

    /// It is over only once Claude hears so, which can be in the middle of a turn or in a later one.
    @Test(arguments: [("completed", PluginEvent.Outcome.finished), ("failed", .failed), ("killed", .interrupted)])
    func aBackgroundCommandIsToldOnceItEnds(status: String, outcome: PluginEvent.Outcome) async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("ttyrant-task-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        try "opened\n".write(to: file, atomically: true, encoding: .utf8)
        let store = AgentStore()
        let heard = listen(to: store.feed)
        let start = Date() - 60
        func commands() -> [PluginEvent] { heard.events.filter { $0.name == .commandFinished } }
        func notify(_ task: String) throws {
            store.apply(try hook(
                #"{"hook_event_name":"UserPromptSubmit","session_id":"s","prompt_id":"t2","prompt":"<task-notification>\n<task-id>\#(task)</task-id>\n<output-file>\#(file.path)</output-file>\n<status>\#(status)</status>\n</task-notification>"}"#))
        }
        store.apply(try hook(#"{"hook_event_name":"UserPromptSubmit","prompt":"Go","session_id":"s","prompt_id":"t"}"#))
        store.apply(try hook(
            #"""
            {"hook_event_name":"PostToolUse","tool_name":"Bash","session_id":"s","prompt_id":"t",
             "tool_input":{"command":"git push"},"tool_response":{"stdout":"","backgroundTaskId":"b1"},"duration_ms":2000}
            """#), at: start)
        try notify("another")
        #expect(commands().isEmpty)
        try notify("b1")
        try notify("b1")
        try await waitUntil { !commands().isEmpty }
        try await Task.sleep(for: .milliseconds(100))
        #expect(commands().count == 1)
        #expect(commands().first?.command == "git push")
        #expect(commands().first?.output == "opened\n")
        #expect(commands().first?.outcome == outcome)
        #expect(commands().first?.turn == "t")
        #expect(commands().first?.began == start.timeIntervalSince1970 - 2)
        #expect(commands().first.map { $0.time > start.timeIntervalSince1970 + 50 } == true)
    }

    /// Claude gives no notice of these, and lists them no more. One of a subagent that
    /// still runs may be left out of the session's list, and is not over for that.
    @Test func aBackgroundCommandOfASubagentIsToldOnceItIsNotListed() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("ttyrant-task-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        try "opened\n".write(to: file, atomically: true, encoding: .utf8)
        let store = AgentStore()
        let heard = listen(to: store.feed)
        func commands() -> [PluginEvent] { heard.events.filter { $0.name == .commandFinished } }
        func settle() async throws { try await Task.sleep(for: .milliseconds(100)) }
        store.apply(try hook(#"{"hook_event_name":"UserPromptSubmit","prompt":"Go","session_id":"s","prompt_id":"t"}"#))
        for (task, agent) in [("b1", #""agent_id":"a1","#), ("b2", "")] {
            store.apply(try hook(
                #"{"hook_event_name":"PostToolUse","tool_name":"Bash","session_id":"s","prompt_id":"t",\#(agent)"tool_input":{"command":"push \#(task)"},"tool_response":{"backgroundTaskId":"\#(task)","backgroundOutputPath":"\#(file.path)"}}"#))
        }
        for json in [
            #"{"hook_event_name":"SubagentStop","session_id":"s","agent_id":"a2","background_tasks":[]}"#,
            #"{"hook_event_name":"SubagentStop","session_id":"s","agent_id":"a1","background_tasks":[{"id":"b1","type":"shell","status":"running"}]}"#,
            #"{"hook_event_name":"Stop","session_id":"s","background_tasks":[{"id":"a1","type":"subagent","status":"running"}]}"#,
        ] { store.apply(try hook(json)) }
        try await settle()
        #expect(commands().isEmpty)
        store.apply(try hook(#"{"hook_event_name":"Stop","session_id":"s","background_tasks":[]}"#))
        await waitUntil { !commands().isEmpty }
        try await settle()
        // The session's own waits for its notice.
        #expect(commands().map(\.command) == ["push b1"])
        #expect(commands().first?.output == "opened\n")
    }

    @Test func whatIsNoCommandAndWhatTheUserDidNotAskAreNotTold() throws {
        let read = try hook(
            #"{"hook_event_name":"PostToolUse","tool_name":"Read","tool_input":{"file_path":"/a"},"tool_response":{}}"#)
        #expect(PluginFeed.event(read, at: Date()) == nil)
        var asked = try hook(#"{"hook_event_name":"UserPromptSubmit","prompt":"Go"}"#)
        #expect(PluginFeed.event(asked, at: Date()) != nil)
        asked.subagentID = "a"
        #expect(PluginFeed.event(asked, at: Date()) == nil)
        #expect(PluginFeed.event(try hook(#"{"hook_event_name":"PreToolUse","tool_name":"Bash"}"#), at: Date()) == nil)
    }

    @Test(arguments: ["Stop", "StopFailure", "Interrupt"]) func aSubagentThatStopsEndsNoTurn(_ name: String) throws {
        let json = #"{"hook_event_name":"\#(name)","session_id":"s","prompt_id":"t""#
        #expect(PluginFeed.event(try hook(json + "}"), at: Date())?.name == .turnEnded)
        #expect(PluginFeed.event(try hook(json + #","agent_id":"a"}"#), at: Date()) == nil)
    }

    /// The folder it is in is read more often than those it was in.
    @Test func aFolderTheAgentLeftKeepsTheBranchItWasLastSeenOn() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ttyrant-feed-\(UUID().uuidString)").resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        var folders: [String] = []
        for folder in [root.appendingPathComponent("a").path, root.appendingPathComponent("b").path] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            try #require(await git(["init", "--quiet", "--initial-branch=main"], in: folder) != nil)
            try #require(
                await git(
                    ["-c", "user.name=T", "-c", "user.email=t@example.com", "commit", "--quiet", "--allow-empty", "-m", "One"],
                    in: folder) != nil)
            // As git names it, which is not how the folder was made.
            let named = try #require(await git(["rev-parse", "--show-toplevel"], in: folder))
            folders.append(String(decoding: named, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let (a, b) = (folders[0], folders[1])
        let store = AgentStore()
        let heard = listen(to: store.feed)
        var now = Date()
        func report(_ name: String, in folder: String, _ more: String = "") throws {
            store.apply(
                try hook(#"{"hook_event_name":"\#(name)","session_id":"s","prompt_id":"t","cwd":"\#(folder)"\#(more)}"#), at: now)
        }
        func branch(of folder: String) -> String? {
            store.feed.context.agents.first?.folders.first { $0.path == folder }?.branch
        }
        let write = #","tool_name":"Bash","tool_input":{"command":"true"},"tool_response":{}"#

        try report("SessionStart", in: a, #","source":"startup""#)
        try report("UserPromptSubmit", in: a, #","prompt":"Go""#)
        try #require(await waitUntil { store.roster["p"]?.sessionRoots == [a] })
        try report("Stop", in: a)
        try #require(await waitUntil { branch(of: a) == "main" })
        // The session's folders too, which are not read again for a minute.
        try #require(await waitUntil { !store.isAskingGit })

        try #require(await git(["checkout", "--quiet", "-b", "other"], in: a) != nil)
        now += 20
        try report("PostToolUse", in: a, write)
        try #require(await waitUntil { branch(of: a) == "other" })
        now += 20
        try report("PostToolUse", in: b, write)
        try #require(await waitUntil { branch(of: b) == "main" })
        #expect(branch(of: a) == "other")
        #expect(heard.events.filter { $0.name == .branchChanged && $0.folder == a }.map(\.branch) == ["main", "other"])
    }

    @Test func anEarlierReadingDoesNotReplaceALaterOne() {
        var readings = FolderReadings()
        let now = Date()
        readings.note(.init(path: "/a", branch: "new"), at: now)
        readings.note(.init(path: "/a", branch: "old"), at: now - 1)
        #expect(readings["/a"]?.branch == "new")
        readings.note(.init(path: "/a", branch: "newer"), at: now + 1)
        #expect(readings["/a"]?.branch == "newer")
        readings.keep(only: [])
        #expect(readings["/a"] == nil)
    }

    @Test func aCommandThatFailedSaysSo() throws {
        let failed = try hook(
            #"""
            {"hook_event_name":"PostToolUseFailure","tool_name":"Bash","tool_input":{"command":"false"},"error":"Exit code 1"}
            """#)
        let event = try #require(PluginFeed.event(failed, at: Date()))
        #expect(event.outcome == .failed)
        #expect(event.output == nil && event.errors == "Exit code 1")
    }

    @Test func aBranchIsToldWhenItIsAnotherOrInANewFolder() {
        let feed = PluginFeed()
        let heard = listen(to: feed)
        func works(_ folders: (String, String?)...) {
            feed.update(agents: [.init(id: "p", state: .working, folders: folders.map { .init(path: $0.0, branch: $0.1) })])
        }
        works(("/a", nil))
        #expect(heard.events.isEmpty)
        works(("/a", "main"))
        works(("/a", "main"))
        works(("/b", "fix"), ("/a", "main"))
        works(("/b", "fix"), ("/a", "other"))
        #expect(heard.events.map(\.name) == [.branchChanged, .branchChanged, .branchChanged])
        #expect(heard.events.map(\.folder) == ["/a", "/b", "/a"])
        #expect(heard.events.map(\.branch) == ["main", "fix", "other"])
        #expect(heard.contexts.count == 4)
    }

    @Test func comingToTheFrontIsToldOnce() {
        let feed = PluginFeed()
        let heard = listen(to: feed)
        feed.isInFront(true)
        feed.isInFront(true)
        feed.isInFront(false)
        #expect(heard.events.map(\.name) == [.appActivated, .appDeactivated])
        #expect(heard.contexts.map(\.isInFront) == [true, false])
    }

    @Test func theUserIsShownWhatAPluginHearsOf() throws {
        func abilities(_ events: [PluginEvent.Name]) throws -> [String] {
            let names = events.map { "\"\($0.rawValue)\"" }.joined(separator: ",")
            let manifest = """
                {"id":"a","name":"A","version":"1","api":1,"program":"p","logo":"l","events":[\(names)]}
                """
            return try PluginManifest(Data(manifest.utf8)).abilities()
        }
        let none = try abilities([])
        let agents = "See what your agents are doing, and the folders and branches they work in"
        #expect(!none.contains(agents))
        #expect(try abilities([.turnEnded]) == none + [agents])
        #expect(try abilities([.commandFinished]).contains("See the commands your agents run, and their output"))
        #expect(try abilities([.promptSent]).contains("See your messages to Claude"))
        // Every one adds something the user can read.
        for event in PluginEvent.Name.allCases { #expect(try abilities([event]).count > none.count) }
    }
}
