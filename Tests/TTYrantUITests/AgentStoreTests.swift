import Foundation
import Testing
import TTYrantKit
@testable import TTYrantUI

@MainActor
@Suite struct AgentStoreTests {
    private func event(_ name: String, pane: String) -> AgentEvent {
        AgentEvent(paneID: pane, name: name)
    }

    @Test func anAgentCallsForTheUserUnlessTheyAreLooking() {
        let store = AgentStore()
        var called: [String] = []
        var changes = 0
        store.isWatched = { $0 == "watched" }
        store.onNeedsUser = { called.append($0.paneID) }
        store.onAttentionChange = { changes += 1 }

        store.apply(event("UserPromptSubmit", pane: "watched"))
        store.apply(event("UserPromptSubmit", pane: "elsewhere"))
        store.apply(event("Stop", pane: "watched"))
        #expect(called.isEmpty)
        #expect(store.roster.needingAttention.isEmpty)
        #expect(changes == 0)

        store.apply(event("Stop", pane: "elsewhere"))
        #expect(called == ["elsewhere"])
        #expect(store.roster.needingAttention == ["elsewhere"])
        #expect(changes == 1)

        // Looked at: quiet again, and still done.
        store.seen(pane: "elsewhere")
        #expect(store.roster.needingAttention.isEmpty)
        #expect(store.roster["elsewhere"]?.state == .done)
        #expect(changes == 2)

        // Working again takes the call back too.
        store.apply(event("UserPromptSubmit", pane: "elsewhere"))
        store.apply(event("PermissionRequest", pane: "elsewhere"))
        #expect(called == ["elsewhere", "elsewhere"])
        store.apply(event("PostToolUse", pane: "elsewhere"))
        #expect(store.roster.needingAttention.isEmpty)
    }

    @Test func asksGitAboutAnAgentsDirectory() async throws {
        let repo = FileManager.default.temporaryDirectory
            .appendingPathComponent("ttyrant-agent-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: repo) }
        try #require(Git.run(["init", "--quiet", "--initial-branch=trunk"], in: repo.path) != nil)
        try "one\ntwo\n".write(to: repo.appendingPathComponent("new.txt"), atomically: true, encoding: .utf8)
        try #require(Git.run(["add", "new.txt"], in: repo.path) != nil)

        let store = AgentStore()
        var start = AgentEvent(paneID: "pane-1", name: "SessionStart")
        start.directory = repo.path
        store.apply(start)
        let deadline = Date().addingTimeInterval(10)
        while store.git["pane-1"] == nil, Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        let git = try #require(store.git["pane-1"])
        #expect(git.branch == "trunk")
        #expect(git.worktree == nil)
        #expect(git.files == 1)
        #expect(git.added == 2)

        // The agent gone, so is what git said of it.
        var end = AgentEvent(paneID: "pane-1", name: "SessionEnd")
        end.reason = "prompt_input_exit"
        store.apply(end)
        #expect(store.git["pane-1"] == nil)
    }

    @Test func aResumedSessionShowsItsModelAndContextWithoutAPrompt() async throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("ttyrant-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let transcript = scratch.appendingPathComponent("t.jsonl")
        let reply = #"{"type":"assistant","isSidechain":false,"message":{"model":"claude-opus-5-5","usage":{"input_tokens":2,"cache_creation_input_tokens":8,"cache_read_input_tokens":49990}}}"#
        try Data((reply + "\n").utf8).write(to: transcript)
        // What Claude gives a SessionStart hook on resume: no model, no window.
        let payload = """
            {"hook_event_name":"SessionStart","source":"resume","session_id":"s1","cwd":"\(scratch.path)",
             "transcript_path":"\(transcript.path)","context_tokens":50000}
            """
        let store = AgentStore()
        var changes = 0
        store.onChange = { changes += 1 }
        store.apply(try #require(AgentEvent(paneID: "p", payload: Data(payload.utf8))))
        for _ in 0..<100 where store.roster["p"]?.model == nil {
            try await Task.sleep(for: .milliseconds(30))
        }
        #expect(store.roster["p"]?.model == "Opus 5.5")
        #expect(store.roster["p"]?.contextPercent == 25)
        #expect(changes >= 2)
    }
}
