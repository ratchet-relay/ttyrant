import Foundation
import Testing
@testable import TTYrantKit

@Suite struct AgentPreviewTests {
    private func agent(_ state: Agent.State, _ change: (inout Agent) -> Void = { _ in }) -> Agent {
        var agent = Agent(paneID: "pane-1", since: Date())
        agent.state = state
        change(&agent)
        return agent
    }

    private func call(_ id: Int, _ name: String, _ detail: String?, subagent: Bool = false) -> Agent.ToolCall {
        Agent.ToolCall(id: id, name: name, detail: detail, date: Date(), isSubagent: subagent)
    }

    @Test func atWorkItShowsTheCallAndWhatWasAsked() {
        let working = agent(.working) {
            $0.toolName = "Bash"
            $0.toolDetail = "swift test"
            $0.prompt = "  fix the rows\n"
            $0.lastMessage = "earlier"
        }
        #expect(working.preview == .working(tool: "Bash: swift test", prompt: "fix the rows"))
        #expect(agent(.working) { $0.prompt = "think" }.preview == .working(tool: nil, prompt: "think"))
    }

    @Test func doneItShowsTheMessageThenThePromptThenTheTools() {
        let tools = [call(1, "Read", "a.swift"), call(2, "Grep", nil, subagent: true), call(3, "Edit", "b.swift"),
                     call(4, "Bash", "ls"), call(5, "Read", "c.swift")]
        #expect(agent(.done) { $0.lastMessage = "All set."; $0.prompt = "go" }.preview == .message("All set."))
        #expect(agent(.done) { $0.lastMessage = " "; $0.prompt = "go" }.preview == .prompt("go"))
        #expect(agent(.idle) { $0.recentTools = tools }.preview == .tools("Edit: b.swift · Bash: ls · Read: c.swift"))
        #expect(agent(.working) { $0.recentTools = tools }.preview == .tools("Edit: b.swift · Bash: ls · Read: c.swift"))
        #expect(agent(.idle).preview == .nothing)
    }
}
