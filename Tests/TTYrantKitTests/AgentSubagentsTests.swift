import Foundation
import Testing
@testable import TTYrantKit

/// The events are as Claude Code 2.1.356 sends them, cut to what is read.
@Suite struct AgentSubagentsTests {
    private let start = Date(timeIntervalSince1970: 1000)

    private func apply(_ json: String, to roster: inout AgentRoster, at seconds: TimeInterval) throws {
        let event = try #require(AgentEvent(paneID: "p", payload: Data(json.utf8)))
        roster.apply(event, at: start + seconds)
    }

    @Test func aTurnKeepsItsSubagentsEachWithItsCalls() throws {
        var roster = AgentRoster()
        try apply(#"{"hook_event_name":"UserPromptSubmit","prompt":"go","prompt_id":"1"}"#, to: &roster, at: 0)
        try apply(#"{"hook_event_name":"SubagentStart","agent_id":"a","agent_type":"Explore","prompt_id":"1"}"#, to: &roster, at: 1)
        try apply(#"{"hook_event_name":"SubagentStart","agent_id":"b","agent_type":"Plan","prompt_id":"1"}"#, to: &roster, at: 2)
        try apply(#"{"hook_event_name":"PreToolUse","agent_id":"a","tool_name":"Bash","tool_input":{"command":"one"}}"#, to: &roster, at: 3)
        try apply(#"{"hook_event_name":"PreToolUse","agent_id":"b","tool_name":"Bash","tool_input":{"command":"two"}}"#, to: &roster, at: 4)
        // The failure is a's, though b made the latest call of that tool.
        try apply(#"{"hook_event_name":"PostToolUseFailure","agent_id":"a","tool_name":"Bash"}"#, to: &roster, at: 5)
        try apply(#"{"hook_event_name":"SubagentStop","agent_id":"a","background_tasks":[]}"#, to: &roster, at: 6)

        let agent = try #require(roster["p"])
        // Only what still runs is listed as running.
        #expect(agent.subagents.map(\.id) == ["b"])
        #expect(agent.state == .working)
        let turn = try #require(agent.turns.first)
        #expect(turn.subagents.map(\.type) == ["Explore", "Plan"])
        #expect(turn.subagents.map(\.started) == [start + 1, start + 2])
        #expect(turn.subagents.map(\.ended) == [start + 6, nil])
        #expect(turn.subagents.map { $0.tools.map(\.line) } == [["Bash: one"], ["Bash: two"]])
        #expect(turn.subagents.map { $0.tools.map(\.failed) } == [[true], [false]])
        #expect(turn.tools.map(\.subagentID) == ["a", "b"])
        #expect(turn.tools.map(\.failed) == [true, false])
    }

    /// One in the background goes on after its turn, and a workflow starts
    /// its later agents then: both are the turn's whose prompt they name.
    @Test func aSubagentThatOutlastsItsTurnStaysWithIt() throws {
        var roster = AgentRoster()
        try apply(#"{"hook_event_name":"UserPromptSubmit","prompt":"one","prompt_id":"1"}"#, to: &roster, at: 0)
        try apply(#"{"hook_event_name":"SubagentStart","agent_id":"a","prompt_id":"1"}"#, to: &roster, at: 1)
        try apply(#"{"hook_event_name":"Stop"}"#, to: &roster, at: 2)
        try apply(#"{"hook_event_name":"PreToolUse","agent_id":"a","tool_name":"Read","prompt_id":"1"}"#, to: &roster, at: 3)
        try apply(#"{"hook_event_name":"UserPromptSubmit","prompt":"two","prompt_id":"2"}"#, to: &roster, at: 4)
        try apply(#"{"hook_event_name":"SubagentStart","agent_id":"b","prompt_id":"1"}"#, to: &roster, at: 5)
        try apply(#"{"hook_event_name":"PreToolUse","agent_id":"a","tool_name":"Grep","prompt_id":"1"}"#, to: &roster, at: 6)
        try apply(#"{"hook_event_name":"SubagentStop","agent_id":"a","prompt_id":"1"}"#, to: &roster, at: 7)
        let turns = try #require(roster["p"]).turns
        #expect(turns.map { $0.subagents.map(\.id) } == [["a", "b"], []])
        #expect(turns[0].subagents[0].tools.map(\.name) == ["Read", "Grep"])
        #expect(turns[0].subagents[0].ended == start + 7)

        // Its turn removed, a new one goes to no other.
        roster.remove(turn: turns[0].id, paneID: "p")
        try apply(#"{"hook_event_name":"SubagentStart","agent_id":"c","prompt_id":"1"}"#, to: &roster, at: 8)
        #expect(roster["p"]?.turns.map(\.subagents.count) == [0])
        #expect(roster["p"]?.subagents.map(\.id) == ["b", "c"])
    }

    @Test func oneSentMoreWorkRunsAgain() throws {
        var roster = AgentRoster()
        try apply(#"{"hook_event_name":"UserPromptSubmit","prompt":"one","prompt_id":"1"}"#, to: &roster, at: 0)
        for second in [1.0, 3.0] {
            try apply(#"{"hook_event_name":"SubagentStart","agent_id":"a","prompt_id":"1"}"#, to: &roster, at: second)
            #expect(roster["p"]?.turns[0].subagents.map(\.isRunning) == [true])
            try apply(#"{"hook_event_name":"SubagentStop","agent_id":"a","prompt_id":"1"}"#, to: &roster, at: second + 1)
        }
        try apply(#"{"hook_event_name":"UserPromptSubmit","prompt":"two","prompt_id":"2"}"#, to: &roster, at: 5)
        try apply(#"{"hook_event_name":"SubagentStart","agent_id":"a","prompt_id":"2"}"#, to: &roster, at: 6)
        try apply(#"{"hook_event_name":"PreToolUse","agent_id":"a","tool_name":"Read"}"#, to: &roster, at: 7)
        let turns = try #require(roster["p"]).turns
        #expect(turns.map { $0.subagents.map(\.ended) } == [[start + 4], [nil]])
        #expect(turns.map { $0.subagents.map(\.toolCount) } == [[0], [1]])
    }

    /// Claude's own helpers stop without having started.
    @Test func aStopWithNoStartLeavesNothing() throws {
        var roster = AgentRoster()
        try apply(#"{"hook_event_name":"UserPromptSubmit","prompt":"one","prompt_id":"1"}"#, to: &roster, at: 0)
        try apply(#"{"hook_event_name":"SubagentStop","agent_id":"x","agent_type":"","prompt_id":"1"}"#, to: &roster, at: 1)
        #expect(roster["p"]?.turns.first?.subagents.isEmpty == true)
    }

    @Test func aNewSessionEndsThemAndACompactionDoesNot() throws {
        var roster = AgentRoster()
        try apply(#"{"hook_event_name":"UserPromptSubmit","prompt":"one"}"#, to: &roster, at: 0)
        try apply(#"{"hook_event_name":"SubagentStart","agent_id":"a"}"#, to: &roster, at: 1)
        try apply(#"{"hook_event_name":"SessionStart","source":"compact"}"#, to: &roster, at: 2)
        #expect(roster["p"]?.turns[0].subagents.map(\.isRunning) == [true])
        #expect(roster["p"]?.subagents.map(\.id) == ["a"])
        try apply(#"{"hook_event_name":"SessionStart","source":"clear"}"#, to: &roster, at: 3)
        #expect(roster["p"]?.subagents.isEmpty == true)
        #expect(roster["p"]?.turns[0].subagents.map(\.ended) == [start + 3])
    }

    /// One in the background, whose turn is over, with a call made.
    private func rosterWithOneAtWork() throws -> AgentRoster {
        var roster = AgentRoster()
        try apply(#"{"hook_event_name":"UserPromptSubmit","prompt":"one","prompt_id":"1"}"#, to: &roster, at: 0)
        try apply(#"{"hook_event_name":"SubagentStart","agent_id":"a","agent_type":"Explore","prompt_id":"1"}"#, to: &roster, at: 1)
        try apply(#"{"hook_event_name":"PreToolUse","agent_id":"a","tool_name":"Read","prompt_id":"1"}"#, to: &roster, at: 2)
        try apply(
            #"{"hook_event_name":"Stop","background_tasks":[{"id":"a","type":"subagent","status":"running","description":"Look"},{"id":"s","type":"shell","status":"running"}]}"#,
            to: &roster, at: 3)
        return roster
    }

    @Test func oneAtWorkIsKeptWhenItsTurnIsClearedAndUndoBringsItBackAsItIs() throws {
        var roster = try rosterWithOneAtWork()
        roster.removeFinishedTurns(paneID: "p")
        try apply(#"{"hook_event_name":"PreToolUse","agent_id":"a","tool_name":"Grep","prompt_id":"1"}"#, to: &roster, at: 4)
        try apply(#"{"hook_event_name":"PostToolUseFailure","agent_id":"a","tool_name":"Grep"}"#, to: &roster, at: 5)
        #expect(roster["p"]?.turns.isEmpty == true)
        #expect(roster["p"]?.subagent("a")?.tools.map(\.name) == ["Read", "Grep"])
        #expect(roster["p"]?.subagent("a")?.tools.map(\.failed) == [false, true])
        #expect(roster["p"]?.subagent("a")?.toolCount == 2)

        var stopped = roster
        roster.undoClearingTurns(paneID: "p")
        #expect(roster["p"]?.subagents.map(\.id) == ["a"])
        #expect(roster["p"]?.turns.map { $0.subagents.map(\.id) } == [["a"]])
        #expect(roster["p"]?.turns[0].subagents == roster["p"]?.subagents)

        // Stopped while its turn was cleared: nothing is left of it but in Undo.
        try apply(#"{"hook_event_name":"SubagentStop","agent_id":"a","prompt_id":"1"}"#, to: &stopped, at: 6)
        #expect(stopped["p"]?.subagent("a") == nil)
        var again = stopped
        stopped.undoClearingTurns(paneID: "p")
        #expect(stopped["p"]?.turns[0].subagents.map(\.ended) == [start + 6])
        #expect(stopped["p"]?.turns[0].subagents.map(\.toolCount) == [2])

        // Sent more work while its turn was cleared.
        try apply(#"{"hook_event_name":"SubagentStart","agent_id":"a","prompt_id":"1"}"#, to: &again, at: 7)
        #expect(again["p"]?.subagent("a")?.toolCount == 2)
        again.undoClearingTurns(paneID: "p")
        #expect(again["p"]?.turns[0].subagents.map(\.isRunning) == [true])
        #expect(again["p"]?.subagents.count == 1)
    }

    @Test func oneAtWorkIsKeptWhenItsTurnIsRemovedOrPushedOut() throws {
        var removed = try rosterWithOneAtWork()
        removed.remove(turn: try #require(removed["p"]?.turns.first).id, paneID: "p")
        #expect(removed["p"]?.subagent("a")?.toolCount == 1)

        var pushed = try rosterWithOneAtWork()
        for turn in 0..<Agent.turnHistory {
            try apply(#"{"hook_event_name":"UserPromptSubmit","prompt":"next","prompt_id":"n\#(turn)"}"#, to: &pushed, at: 10)
        }
        #expect(pushed["p"]?.turns.contains { !$0.subagents.isEmpty } == false)
        #expect(pushed["p"]?.subagent("a")?.toolCount == 1)
    }

    /// A subagent in the background is listed with the subagents alone.
    @Test func backgroundWorkIsListedApartFromTheSubagents() throws {
        var roster = try rosterWithOneAtWork()
        #expect(roster["p"]?.tasks.map(\.id) == ["a", "s"])
        #expect(roster["p"]?.otherTasks.map(\.id) == ["s"])
        roster.removeFinishedTurns(paneID: "p")
        #expect(roster["p"]?.subagents.map(\.id) == ["a"])
        #expect(roster["p"]?.otherTasks.map(\.id) == ["s"])
        // Its own stop still names it as running.
        var stopped = roster
        try apply(
            #"{"hook_event_name":"SubagentStop","agent_id":"a","background_tasks":[{"id":"a","type":"subagent","status":"running"}]}"#,
            to: &stopped, at: 4)
        #expect(stopped["p"]?.otherTasks.isEmpty == true)
        // One whose start was not seen is listed nowhere else.
        try apply(
            #"{"hook_event_name":"Stop","background_tasks":[{"id":"b","type":"subagent","status":"running"}]}"#, to: &roster, at: 4)
        #expect(roster["p"]?.otherTasks.map(\.id) == ["b"])
    }

    /// As recorded from 2.1.358: a `/clear` leaves it running, and the next
    /// stop names it.
    @Test func oneThatRunsOnAfterAClearIsListedInTheBackground() throws {
        var roster = try rosterWithOneAtWork()
        try apply(#"{"hook_event_name":"SessionEnd","reason":"clear"}"#, to: &roster, at: 4)
        try apply(#"{"hook_event_name":"SessionStart","source":"clear"}"#, to: &roster, at: 5)
        try apply(#"{"hook_event_name":"UserPromptSubmit","prompt":"two","prompt_id":"2"}"#, to: &roster, at: 6)
        try apply(
            #"{"hook_event_name":"Stop","background_tasks":[{"id":"a","type":"subagent","status":"running"}]}"#, to: &roster, at: 7)
        #expect(roster["p"]?.subagents.isEmpty == true)
        #expect(roster["p"]?.otherTasks.map(\.id) == ["a"])
        // Its next call says it is at work: it can be opened again.
        try apply(#"{"hook_event_name":"PreToolUse","agent_id":"a","tool_name":"Grep","prompt_id":"1"}"#, to: &roster, at: 8)
        #expect(roster["p"]?.subagents.map(\.id) == ["a"])
        #expect(roster["p"]?.otherTasks.isEmpty == true)
        #expect(roster["p"]?.turns.map { $0.subagents.map(\.toolCount) } == [[2], []])
    }

    /// As recorded from 2.1.358: TaskStop brings a notification and no `SubagentStop`.
    @Test func oneStoppedWithTaskStopIsOver() throws {
        let roster = try rosterWithOneAtWork()
        var told = roster
        try apply(
            #"{"hook_event_name":"UserPromptSubmit","prompt":"<task-notification>\n<task-id>a</task-id>\n<status>killed</status>\n</task-notification>"}"#,
            to: &told, at: 5)
        #expect(told["p"]?.subagents.isEmpty == true)
        #expect(told["p"]?.turns[0].subagents.map(\.ended) == [start + 5])

        // With no notification either, the next stop leaves it out.
        var untold = roster
        try apply(#"{"hook_event_name":"UserPromptSubmit","prompt":"two","prompt_id":"2"}"#, to: &untold, at: 5)
        #expect(untold["p"]?.subagents.map(\.id) == ["a"])
        try apply(#"{"hook_event_name":"SubagentStart","agent_id":"w","agent_type":"workflow-subagent"}"#, to: &untold, at: 6)
        try apply(#"{"hook_event_name":"Stop","background_tasks":[]}"#, to: &untold, at: 7)
        // A workflow's is never named: that says nothing of it.
        #expect(untold["p"]?.subagents.map(\.id) == ["w"])
        #expect(untold["p"]?.turns[0].subagents.map(\.ended) == [start + 7])
    }

    /// Another hook refused its stop, and the session's own came before its next call.
    @Test func oneWhoseStopWasRefusedIsBackAtItsNextCall() throws {
        var roster = try rosterWithOneAtWork()
        try apply(#"{"hook_event_name":"SubagentStop","agent_id":"a","prompt_id":"1"}"#, to: &roster, at: 4)
        try apply(
            #"{"hook_event_name":"Stop","background_tasks":[{"id":"a","type":"subagent","status":"running"}]}"#, to: &roster, at: 5)
        try apply(#"{"hook_event_name":"PreToolUse","agent_id":"a","tool_name":"Grep","prompt_id":"1"}"#, to: &roster, at: 6)
        #expect(roster["p"]?.subagents.map(\.toolCount) == [2])
        #expect(roster["p"]?.otherTasks.isEmpty == true)
        #expect(roster["p"]?.turns[0].subagents == roster["p"]?.subagents)
    }

    /// As recorded from 2.1.358: SendMessage runs it in the background, and
    /// an interrupt leaves it at work.
    @Test func anInterruptLeavesOneSentMoreWork() throws {
        var roster = try rosterWithOneAtWork()
        try apply(#"{"hook_event_name":"SubagentStop","agent_id":"a","background_tasks":[]}"#, to: &roster, at: 4)
        try apply(#"{"hook_event_name":"UserPromptSubmit","prompt":"two","prompt_id":"2"}"#, to: &roster, at: 5)
        try apply(#"{"hook_event_name":"SubagentStart","agent_id":"a","prompt_id":"2"}"#, to: &roster, at: 6)
        try apply(#"{"hook_event_name":"Interrupt","source":"user"}"#, to: &roster, at: 7)
        #expect(roster["p"]?.subagents.map(\.id) == ["a"])
        #expect(roster["p"]?.subagent("a")?.isRunning == true)
    }

    /// A Claude older than 2.1.335 has no `Interrupt`: the next prompt is the
    /// first word of it. One written while the turn runs looks the same, and
    /// leaves the subagent at work, as recorded from 2.1.358.
    @Test func aTurnLeftOpenEndsItsSubagentsUnlessTheyAreHeardFrom() throws {
        var roster = AgentRoster()
        try apply(#"{"hook_event_name":"UserPromptSubmit","prompt":"one","prompt_id":"1"}"#, to: &roster, at: 0)
        try apply(#"{"hook_event_name":"SubagentStart","agent_id":"a","prompt_id":"1"}"#, to: &roster, at: 1)
        try apply(#"{"hook_event_name":"PreToolUse","agent_id":"a","tool_name":"Read","prompt_id":"1"}"#, to: &roster, at: 2)
        try apply(#"{"hook_event_name":"UserPromptSubmit","prompt":"two","prompt_id":"2"}"#, to: &roster, at: 3)
        #expect(roster["p"]?.subagents.map(\.id) == ["a"])
        var heard = roster
        try apply(#"{"hook_event_name":"Stop"}"#, to: &roster, at: 9)
        #expect(roster["p"]?.subagents.isEmpty == true)
        #expect(roster["p"]?.turns[0].subagents.map(\.ended) == [start + 3])

        try apply(#"{"hook_event_name":"PreToolUse","agent_id":"a","tool_name":"Grep","prompt_id":"1"}"#, to: &heard, at: 4)
        try apply(#"{"hook_event_name":"Stop"}"#, to: &heard, at: 9)
        #expect(heard["p"]?.subagents.map(\.id) == ["a"])
    }

    @Test func oneSentMoreWorkInATurnThatIsRemovedIsStillTheRunningOne() throws {
        var roster = try rosterWithOneAtWork()
        try apply(#"{"hook_event_name":"SubagentStop","agent_id":"a","prompt_id":"1"}"#, to: &roster, at: 4)
        try apply(#"{"hook_event_name":"UserPromptSubmit","prompt":"two","prompt_id":"2"}"#, to: &roster, at: 5)
        try apply(#"{"hook_event_name":"SubagentStart","agent_id":"a","prompt_id":"2"}"#, to: &roster, at: 6)
        try apply(#"{"hook_event_name":"PreToolUse","agent_id":"a","tool_name":"Grep","prompt_id":"2"}"#, to: &roster, at: 7)
        try apply(#"{"hook_event_name":"Stop"}"#, to: &roster, at: 8)
        roster.remove(turn: try #require(roster["p"]?.turns.last).id, paneID: "p")
        try apply(#"{"hook_event_name":"PreToolUse","agent_id":"a","tool_name":"Glob","prompt_id":"2"}"#, to: &roster, at: 9)
        #expect(roster["p"]?.subagent("a")?.isRunning == true)
        #expect(roster["p"]?.subagent("a")?.tools.map(\.name) == ["Grep", "Glob"])
        // The turn it was done in keeps it as it was.
        #expect(roster["p"]?.turns.map { $0.subagents.map(\.toolCount) } == [[1]])
        #expect(roster["p"]?.turns.map { $0.subagents.map(\.ended) } == [[start + 4]])
    }

    /// As recorded from 2.1.358: no `SubagentStop` comes for one the turn
    /// waited on, and one in the background goes on.
    @Test func anInterruptEndsTheOnesTheTurnWaitedOn() throws {
        var roster = try rosterWithOneAtWork()
        try apply(#"{"hook_event_name":"UserPromptSubmit","prompt":"two","prompt_id":"2"}"#, to: &roster, at: 4)
        try apply(#"{"hook_event_name":"SubagentStart","agent_id":"b","prompt_id":"2"}"#, to: &roster, at: 5)
        try apply(#"{"hook_event_name":"PreToolUse","agent_id":"b","tool_name":"Read","prompt_id":"2"}"#, to: &roster, at: 6)
        try apply(#"{"hook_event_name":"Interrupt","source":"user","reason":"stop","prompt_id":"2"}"#, to: &roster, at: 7)
        #expect(roster["p"]?.subagents.map(\.id) == ["a"])
        #expect(roster["p"]?.turns.map { $0.subagents.map(\.ended) } == [[nil], [start + 7]])

        // It was at work after all: listed again, once, with its calls.
        try apply(#"{"hook_event_name":"PreToolUse","agent_id":"b","tool_name":"Grep","prompt_id":"2"}"#, to: &roster, at: 8)
        #expect(roster["p"]?.subagents.map(\.id) == ["a", "b"])
        #expect(roster["p"]?.turns.map { $0.subagents.map(\.toolCount) } == [[1], [2]])
        #expect(roster["p"]?.subagent("b")?.toolCount == 2)
        #expect(roster["p"]?.turns[1].subagents.map(\.isRunning) == [true])
    }

    @Test func onlyTheLatestCallsAreKeptAndAllAreCounted() throws {
        var roster = AgentRoster()
        try apply(#"{"hook_event_name":"UserPromptSubmit","prompt":"one"}"#, to: &roster, at: 0)
        try apply(#"{"hook_event_name":"SubagentStart","agent_id":"a"}"#, to: &roster, at: 1)
        for _ in 0..<(Agent.Subagent.toolHistory + 5) {
            try apply(#"{"hook_event_name":"PreToolUse","agent_id":"a","tool_name":"Read"}"#, to: &roster, at: 2)
        }
        let subagent = try #require(roster["p"]?.turns.first?.subagents.first)
        #expect(subagent.tools.count == Agent.Subagent.toolHistory)
        #expect(subagent.toolCount == Agent.Subagent.toolHistory + 5)
    }

    @Test func savedTurnsKeepTheirSubagentsAndOneSavedRunningIsOver() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ttyrant-subagents-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        var roster = AgentRoster()
        try apply(#"{"hook_event_name":"UserPromptSubmit","prompt":"one","session_id":"s","prompt_id":"1"}"#, to: &roster, at: 0)
        for id in ["a", "b"] {
            try apply(#"{"hook_event_name":"SubagentStart","agent_id":"\#(id)","agent_type":"Plan"}"#, to: &roster, at: 1)
        }
        try apply(#"{"hook_event_name":"PreToolUse","agent_id":"a","tool_name":"Read"}"#, to: &roster, at: 5)
        let turns = try #require(roster["p"]).turns
        try TurnArchive(sessionID: "s", transcriptPath: nil, turns: turns).save(in: dir)
        let saved = try #require(TurnArchive.load(sessionID: "s", from: dir))
        #expect(saved.turns == turns)

        var later = AgentRoster()
        try apply(#"{"hook_event_name":"SessionStart","source":"resume","session_id":"s"}"#, to: &later, at: 90)
        later.restore(saved, paneID: "p")
        #expect(later["p"]?.turns[0].subagents.map(\.ended) == [start + 5, start + 1])
        #expect(later["p"]?.subagents.isEmpty == true)
    }

    @Test func itsFileGivesItsDescriptionAndModel() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ttyrant-subagents-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let run = dir.appendingPathComponent("s/subagents/workflows/wf_1")
        try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true)
        try Data(#"{"agentType":"Plan","description":"Plan it","model":"claude-haiku-5-5","finished":true}"#.utf8)
            .write(to: dir.appendingPathComponent("s/subagents/agent-a.meta.json"))
        try Data(#"{"agentType":"workflow-subagent","description":"Verify","model":"inherit"}"#.utf8)
            .write(to: run.appendingPathComponent("agent-b.meta.json"))
        let transcript = dir.appendingPathComponent("s.jsonl").path
        let plan = try #require(SubagentFile(subagent: "a", transcript: transcript))
        let verify = try #require(SubagentFile(subagent: "b", transcript: transcript))
        #expect(plan.description == "Plan it")
        #expect(plan.model == "Haiku 5.5")
        #expect(verify.inheritsModel)
        #expect(SubagentFile(subagent: "c", transcript: transcript) == nil)
        #expect(SubagentFile(subagent: "../agent-a", transcript: transcript) == nil)
        #expect(SubagentFile(data: Data("no".utf8)) == nil)

        var roster = AgentRoster()
        try apply(#"{"hook_event_name":"UserPromptSubmit","prompt":"one","model":"claude-opus-5-5"}"#, to: &roster, at: 0)
        for id in ["a", "b"] {
            try apply(#"{"hook_event_name":"SubagentStart","agent_id":"\#(id)","agent_type":"Plan"}"#, to: &roster, at: 1)
        }
        // Without its file, its type alone.
        #expect(roster["p"]?.subagents.map(\.title) == ["Plan", "Plan"])
        #expect(roster["p"]?.subagents.map(\.subtitle) == [nil, nil])
        roster.note(plan, subagent: "a", paneID: "p")
        roster.note(verify, subagent: "b", paneID: "p")
        let agent = try #require(roster["p"])
        #expect(agent.subagents.map(\.title) == ["Plan it", "Verify"])
        #expect(agent.subagents.map(\.subtitle) == ["Plan · Haiku 5.5", "Plan · Opus 5.5"])
        #expect(agent.turns[0].subagents.map(\.model) == ["Haiku 5.5", "Opus 5.5"])
    }
}
