import Foundation
import Testing
@testable import TTYrantKit

/// A turn that ends with background work running waits on that work, not on
/// the user: Claude takes a turn of its own when the work is done.
@Suite struct AgentBackgroundTasksTests {
    private func event(_ json: String, pane: String = "pane-1") throws -> AgentEvent {
        try #require(AgentEvent(message: Data("\(pane)\n\(json)".utf8)))
    }

    private let notification = #"""
        <task-notification>\n<task-id>bx97</task-id>\n<tool-use-id>toolu_1</tool-use-id>\n<status>completed</status>\n<summary>Background command \"Run the tests\" completed (exit code 0)</summary>\n</task-notification>
        """#

    @Test func readsTheRunningTasksAStopLists() throws {
        let stop = try event(
            #"""
            {"hook_event_name":"Stop","background_tasks":[
             {"id":"bx97","type":"shell","status":"running","description":"Run the tests","command":"swift test"},
             {"id":"a1","type":"subagent","status":"completed","description":"Done already"}]}
            """#)
        #expect(stop.backgroundTasks == [Agent.BackgroundTask(id: "bx97", kind: "shell", description: "Run the tests")])
        #expect(try event(#"{"hook_event_name":"Interrupt"}"#).backgroundTasks == nil)
    }

    @Test func readsTheTaskAToolCallStarted() throws {
        let bash = try event(
            #"""
            {"hook_event_name":"PostToolUse","tool_name":"Bash",
             "tool_input":{"command":"swift test","description":"Run the tests","run_in_background":true},
             "tool_response":{"backgroundTaskId":"bx97"}}
            """#)
        #expect(bash.startedTask == Agent.BackgroundTask(id: "bx97", kind: "shell", description: "Run the tests"))
        let monitor = try event(
            #"{"hook_event_name":"PostToolUse","tool_name":"Monitor","tool_input":{"description":"Watch CI"},"tool_response":{"taskId":"m1"}}"#)
        #expect(monitor.startedTask?.kind == "monitor")
        let agent = try event(
            #"{"hook_event_name":"PostToolUse","tool_name":"Agent","tool_input":{"description":"Review"},"tool_response":{"agentId":"a1","status":"async_launched"}}"#)
        #expect(agent.startedTask == Agent.BackgroundTask(id: "a1", kind: "subagent", description: "Review"))
        // A subagent that ran in the foreground has finished by now.
        let foreground = try event(
            #"{"hook_event_name":"PostToolUse","tool_name":"Agent","tool_response":{"agentId":"a2","status":"completed"}}"#)
        #expect(foreground.startedTask == nil)
    }

    @Test func readsANotificationPrompt() {
        let notes = Agent.TaskNotification.all(in: notification.replacingOccurrences(of: "\\n", with: "\n").replacingOccurrences(of: "\\\"", with: "\""))
        #expect(notes == [.init(taskID: "bx97", status: "completed", summary: #"Background command "Run the tests" completed (exit code 0)"#)])
        #expect(Agent.TaskNotification.all(in: "please read <task-notification> docs").isEmpty)
    }

    @Test func readsTheEndOfWhatACommandPrinted() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("ttyrant-task-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        try "first last".write(to: file, atomically: true, encoding: .utf8)
        let note = try #require(Agent.TaskNotification.all(
            in: "<task-notification>\n<task-id>b1</task-id>\n<output-file>\(file.path)</output-file>\n</task-notification>").first)
        #expect(note.outputPath == file.path)
        #expect(note.output() == "first last")
        #expect(note.output(limit: 4) == "last")
        try Data().write(to: file)
        #expect(note.output() == "")
        try FileManager.default.removeItem(at: file)
        #expect(note.output() == nil)
    }

    @Test func aTurnThatLeavesWorkRunningWaitsOnItAndNotTheUser() throws {
        var roster = AgentRoster()
        roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","prompt":"run the tests"}"#))
        roster.apply(try event(
            #"{"hook_event_name":"PostToolUse","tool_name":"Bash","tool_input":{"description":"Run the tests"},"tool_response":{"backgroundTaskId":"bx97"}}"#))
        #expect(roster["pane-1"]?.tasks.map(\.id) == ["bx97"])
        roster.apply(try event(
            #"{"hook_event_name":"Stop","background_tasks":[{"id":"bx97","type":"shell","status":"running","description":"Run the tests"}]}"#))
        var agent = try #require(roster["pane-1"])
        #expect(agent.state == .done)
        #expect(agent.isWaitingOnTasks)
        #expect(!agent.needsAttention)
        #expect(roster.attention["pane-1"] == nil)

        // The idle reminder a minute later changes nothing.
        roster.apply(try event(#"{"hook_event_name":"Notification","notification_type":"idle_prompt"}"#))
        #expect(roster["pane-1"]?.needsAttention == false)

        // Esc does not stop the work.
        roster.apply(try event(#"{"hook_event_name":"Interrupt"}"#))
        #expect(roster["pane-1"]?.tasks.count == 1)

        // The work ends and Claude takes a turn over it, named by its summary.
        roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","prompt":"\#(notification)"}"#))
        agent = try #require(roster["pane-1"])
        #expect(agent.tasks.isEmpty)
        #expect(agent.state == .working)
        #expect(agent.turns.last?.prompt == #"Background command "Run the tests" completed (exit code 0)"#)
        #expect(agent.prompt == "run the tests")

        // That turn's end is the user's.
        roster.apply(try event(#"{"hook_event_name":"Stop","background_tasks":[]}"#))
        agent = try #require(roster["pane-1"])
        #expect(agent.state == .done)
        #expect(!agent.isWaitingOnTasks)
        #expect(agent.needsAttention)
    }

    @Test func eachStopSaysWhatStillRuns() throws {
        var roster = AgentRoster()
        roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","prompt":"go"}"#))
        roster.apply(try event(
            #"{"hook_event_name":"Stop","background_tasks":[{"id":"m1","type":"monitor","status":"running"},{"id":"a1","type":"subagent","status":"running"}]}"#))
        #expect(roster["pane-1"]?.tasks.count == 2)
        // A subagent stopping brings its own list.
        roster.apply(try event(
            #"{"hook_event_name":"SubagentStop","agent_id":"a1","background_tasks":[{"id":"m1","type":"monitor","status":"running"}]}"#))
        #expect(roster["pane-1"]?.tasks.map(\.id) == ["m1"])
        // One stopped with TaskStop sends no notification: the next Stop drops it.
        roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","prompt":"stop watching"}"#))
        roster.apply(try event(#"{"hook_event_name":"Stop","background_tasks":[]}"#))
        #expect(roster["pane-1"]?.tasks.isEmpty == true)
        #expect(roster["pane-1"]?.needsAttention == true)
    }

    @Test func aClearDropsTheTasks() throws {
        var roster = AgentRoster()
        roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","prompt":"go"}"#))
        roster.apply(try event(#"{"hook_event_name":"Stop","background_tasks":[{"id":"m1","status":"running"}]}"#))
        roster.apply(try event(#"{"hook_event_name":"SessionEnd","reason":"clear"}"#))
        #expect(roster["pane-1"]?.tasks.isEmpty == true)
    }
}
