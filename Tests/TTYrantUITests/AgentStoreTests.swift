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
}
