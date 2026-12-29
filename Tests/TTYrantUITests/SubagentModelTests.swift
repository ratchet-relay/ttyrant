import Foundation
import Testing
@testable import TTYrantKit
@testable import TTYrantUI

@MainActor @Suite struct SubagentModelTests {
    private func wait(until done: () -> Bool) async throws {
        await waitUntil(done)
    }

    private let asked = #"{"type":"user","isSidechain":true,"message":{"role":"user","content":"Find the parser"}}"#

    private func said(_ id: String, _ block: String) -> String {
        #"{"type":"assistant","isSidechain":true,"timestamp":"2026-12-22T23:09:57.701Z","message":{"id":"\#(id)","model":"claude-haiku-5-5","content":[\#(block)],"usage":{"input_tokens":2,"output_tokens":10,"cache_read_input_tokens":100,"cache_creation_input_tokens":1000}}}"#
    }

    @Test func followsARunningSubagentAndComesBackAsItWasSaved() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ttyrant-subagent-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let folder = dir.appendingPathComponent("s/subagents")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let transcript = folder.appendingPathComponent("agent-a.jsonl")
        func write(_ lines: [String]) throws {
            try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: transcript)
        }

        let store = AgentStore()
        func apply(_ name: String, tool: String? = nil) {
            var event = AgentEvent(paneID: "p", name: name)
            event.sessionID = "s"
            event.subagentID = name == "UserPromptSubmit" ? nil : "a"
            event.subagentType = "Explore"
            event.toolName = tool
            event.transcriptPath = dir.appendingPathComponent("s.jsonl").path
            store.apply(event)
        }
        apply("UserPromptSubmit")
        apply("SubagentStart")
        apply("PreToolUse", tool: "Grep")

        let agent = try #require(store.roster["p"])
        let model = SubagentModel(
            agentPane: "p", subagent: try #require(agent.subagent("a")), agentTitle: "repo",
            sessionTranscript: agent.sessionTranscript(ofSubagent: "a"), store: store, pace: .milliseconds(20))
        defer { model.stop() }

        // No transcript yet: what the hooks gave is all there is.
        try await wait { model.hasLooked }
        #expect(model.activity == nil)
        #expect(model.subagent.isRunning)
        #expect(model.subagent.tools.map(\.name) == ["Grep"])

        let call = said("m1", #"{"type":"tool_use","id":"t1","name":"Grep","input":{"pattern":"parse"}}"#)
        try write([asked, call])
        try await wait { model.activity?.calls.count == 1 }
        #expect(model.activity?.prompt == "Find the parser")
        #expect(model.activity?.tokens?.total.output == 10)
        #expect(model.activity?.report == nil)

        // Its report is written as it stops: the model reads again once it has.
        apply("SubagentStop")
        try write([asked, call, said("m2", #"{"type":"text","text":"It is in a.swift."}"#)])
        try await wait { model.activity?.report != nil }
        #expect(!model.subagent.isRunning)
        #expect(model.activity?.report == "It is in a.swift.")
        #expect(model.activity?.tokens?.replies.count == 2)

        // Find stops at the prompt, each call and each block of the report that has the words.
        #expect(model.places.isEmpty)
        model.find(.showFindInterface)
        #expect(model.isFinding)
        model.findText = "PARSE"
        #expect(model.places == [.prompt, .call("t1")])
        #expect(model.current == .prompt)
        model.find(.nextMatch)
        #expect(model.current == .call("t1"))
        model.find(.nextMatch)
        #expect(model.current == .prompt)
        model.find(.previousMatch)
        #expect(model.current == .call("t1"))
        model.findText = "a.swift"
        #expect(model.places == [.block(0)])
        #expect(model.current == .block(0))
        model.findOptions.isWholeWord = true
        model.findText = "pars"
        #expect(model.places.isEmpty)
        model.findText = "parse"
        #expect(model.places == [.call("t1")])
        model.endFind()
        #expect(model.query == nil)
        #expect(model.current == nil)

        let saved = try JSONDecoder().decode(SubagentModel.Saved.self, from: JSONEncoder().encode(model.saved))
        let again = SubagentModel(saved: saved, store: nil, pace: .milliseconds(20))
        defer { again.stop() }
        #expect(again.subagent == model.subagent)
        try await wait { again.activity != nil }
        #expect(again.activity == model.activity)
    }

    /// A tab goes on following through a compaction and the clearing of the
    /// turn, and sees the subagent stop though nothing is kept of it then.
    @Test func followsOneWhoseTurnIsCleared() async throws {
        let store = AgentStore()
        func apply(_ name: String, subagent: String? = nil, tool: String? = nil, reason: String? = nil) {
            var event = AgentEvent(paneID: "p", name: name)
            event.sessionID = "s"
            event.subagentID = subagent
            event.toolName = tool
            event.reason = reason
            store.apply(event)
        }
        apply("UserPromptSubmit")
        apply("SubagentStart", subagent: "a")
        apply("Stop")
        let model = SubagentModel(
            agentPane: "p", subagent: try #require(store.roster["p"]?.subagent("a")), agentTitle: "repo",
            sessionTranscript: nil, store: store, pace: .milliseconds(20))
        defer { model.stop() }

        apply("SessionStart", reason: "compact")
        #expect(store.removeFinishedTurns(paneID: "p") == 1)
        apply("PreToolUse", subagent: "a", tool: "Grep")
        try await wait { model.subagent.toolCount == 1 }
        #expect(model.subagent.isRunning)
        #expect(model.subagent.toolCount == 1)

        apply("SubagentStop", subagent: "a")
        try await wait { !model.subagent.isRunning }
        #expect(!model.subagent.isRunning)
        #expect(model.subagent.tools.map(\.name) == ["Grep"])
    }

    /// Ctrl-Z brings the shell's prompt back, which drops the agent. The one
    /// that `fg` brings does not know the subagent, but hears it stop.
    /// With an archive, that one has the subagent from its file, as over.
    @Test(arguments: [false, true]) func goesOnWhileClaudeIsSuspended(archived: Bool) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ttyrant-subagent-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = AgentStore(archive: archived ? dir : nil)
        let pane = PaneID()
        let name = pane.rawValue.uuidString
        func apply(_ event: String, subagent: String? = nil, tool: String? = nil) {
            var event = AgentEvent(paneID: name, name: event)
            event.sessionID = "s"
            event.subagentID = subagent
            event.toolName = tool
            store.apply(event)
        }
        apply("UserPromptSubmit")
        apply("SubagentStart", subagent: "a")
        let model = SubagentModel(
            agentPane: name, subagent: try #require(store.roster[name]?.subagent("a")), agentTitle: "repo",
            sessionTranscript: nil, store: store, pace: .milliseconds(20))
        defer { model.stop() }

        if archived {
            let turns = try #require(store.roster[name]?.turns)
            try TurnArchive(sessionID: "s", transcriptPath: nil, turns: turns).save(in: dir)
        }
        store.forget(pane: pane)
        #expect(store.roster[name] == nil)
        try await Task.sleep(for: .milliseconds(100))
        #expect(model.subagent.isRunning)
        apply("PostToolUse", subagent: "a", tool: "Grep")
        if archived {
            try await wait { store.roster[name]?.subagent("a") != nil }
            #expect(store.roster[name]?.subagent("a")?.isRunning == false)
        } else {
            #expect(store.roster[name]?.subagent("a") == nil)
        }
        try await Task.sleep(for: .milliseconds(100))
        #expect(model.subagent.isRunning)
        apply("PreToolUse", subagent: "a", tool: "Read")
        if archived {
            try await wait { model.subagent.toolCount == 1 }
            #expect(model.subagent.toolCount == 1)
            #expect(store.roster[name]?.subagents.map(\.id) == ["a"])
        }
        apply("SubagentStop", subagent: "a")
        try await wait { !model.subagent.isRunning }
        #expect(!model.subagent.isRunning)
    }

    @Test func oneSavedWhileItRanComesBackOver() throws {
        var subagent = Agent.Subagent(id: "a", type: "Explore", started: Date(timeIntervalSince1970: 10))
        subagent.tools = [Agent.ToolCall(id: 1, name: "Grep", detail: nil, date: Date(timeIntervalSince1970: 15), isSubagent: true)]
        let model = SubagentModel(
            saved: .init(agentPane: "p", agentTitle: "repo", subagent: subagent, sessionTranscript: nil), store: nil)
        defer { model.stop() }
        #expect(model.subagent.ended == Date(timeIntervalSince1970: 15))
        // With no transcript, Find looks through the calls the hooks reported.
        model.find(.showFindInterface)
        model.findText = "grep"
        #expect(model.places == [.call("1")])
    }
}
