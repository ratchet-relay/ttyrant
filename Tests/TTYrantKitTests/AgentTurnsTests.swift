import Foundation
import Testing
@testable import TTYrantKit

@Suite struct AgentTurnsTests {
    private func event(_ json: String) throws -> AgentEvent {
        try #require(AgentEvent(paneID: "p", payload: Data(json.utf8)))
    }

    @Test func eachPromptIsATurnWithItsToolsAndHowItEnded() throws {
        var roster = AgentRoster()
        let start = Date(timeIntervalSince1970: 1000)
        roster.apply(try event(#"{"hook_event_name":"SessionStart","source":"startup","cwd":"/x","session_id":"a"}"#), at: start)
        roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","prompt":"  fix it \n","session_id":"a"}"#), at: start)
        roster.apply(try event(#"{"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"make"}}"#))
        roster.apply(try event(#"{"hook_event_name":"PostToolUseFailure","tool_name":"Bash","tool_input":{"command":"make"}}"#))
        roster.apply(try event(#"{"hook_event_name":"PreToolUse","tool_name":"Edit","tool_input":{"file_path":"/x/a"}}"#))
        let end = start.addingTimeInterval(30)
        roster.apply(try event(#"{"hook_event_name":"Stop","last_assistant_message":"done"}"#), at: end)

        let turn = try #require(roster["p"]?.turns.first)
        #expect(roster["p"]?.turns.count == 1)
        #expect(turn.prompt == "fix it")
        #expect(turn.sessionID == "a")
        #expect(turn.started == start)
        #expect(turn.ended == end)
        #expect(turn.end == .finished)
        #expect(turn.message == "done")
        #expect(turn.toolCount == 2)
        #expect(turn.failedCommands.map(\.line) == ["Bash: make"])

        // Tools after the turn ended belong to no turn.
        roster.apply(try event(#"{"hook_event_name":"PreToolUse","tool_name":"Read","tool_input":{"file_path":"/x/b"}}"#))
        #expect(roster["p"]?.turns.first?.toolCount == 2)
    }

    @Test func aClearKeepsTheTurnsAndANewClaudeStartsThemOver() throws {
        var roster = AgentRoster()
        roster.apply(try event(#"{"hook_event_name":"SessionStart","source":"startup","cwd":"/x","session_id":"a"}"#))
        roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","prompt":"one","session_id":"a"}"#))
        roster.apply(try event(#"{"hook_event_name":"SessionStart","source":"clear","cwd":"/x","session_id":"b"}"#))
        #expect(roster["p"]?.turns.first?.end == .interrupted)
        roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","prompt":"two","session_id":"b"}"#))
        #expect(roster["p"]?.turns.map(\.prompt) == ["one", "two"])
        #expect(roster["p"]?.turns.map(\.sessionID) == ["a", "b"])
        roster.apply(try event(#"{"hook_event_name":"SessionStart","source":"startup","cwd":"/x","session_id":"c"}"#))
        #expect(roster["p"]?.turns.isEmpty == true)
    }

    @Test func aCompactionDoesNotEndTheTurnButANewPromptDoes() throws {
        var roster = AgentRoster()
        roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","prompt":"one"}"#))
        roster.apply(try event(#"{"hook_event_name":"SessionStart","source":"compact"}"#))
        #expect(roster["p"]?.turns.first?.isRunning == true)
        roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","prompt":"two"}"#))
        #expect(roster["p"]?.turns.map(\.end) == [.interrupted, nil])
    }

    @Test func anInterruptAndAFailureSaySo() throws {
        var roster = AgentRoster()
        roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","prompt":"one"}"#))
        roster.apply(try event(#"{"hook_event_name":"Interrupt"}"#))
        roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","prompt":"two"}"#))
        roster.apply(try event(#"{"hook_event_name":"StopFailure"}"#))
        #expect(roster["p"]?.turns.map(\.end) == [.interrupted, .failed])
    }

    @Test func gitFactsLandOnTheirTurnByRepository() throws {
        var roster = AgentRoster()
        roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","prompt":"one"}"#))
        let id = try #require(roster["p"]?.turns.first?.id)
        roster.note(root: "/r", before: "t1", turn: id, paneID: "p")
        roster.note(root: "/w", before: "h1", turn: id, paneID: "p")
        roster.note(root: "/other", before: "o1", turn: id, paneID: "p")
        // A repository the turn already has keeps its starting point.
        roster.note(root: "/r", before: "later", turn: id, paneID: "p")
        roster.noteLooked(turn: id, paneID: "p")
        // Snapshotted is not worked in: only what the turn touched counts.
        #expect(roster["p"]?.turns.first?.parts.isEmpty == true)
        roster.touch(root: "/r", turn: id, paneID: "p")
        roster.touch(root: "/w", turn: id, paneID: "p")
        roster.note(after: "t2", files: [GitSnapshot.File(path: "a", added: 1, deleted: 0)], root: "/w", turn: id, paneID: "p")
        let turn = try #require(roster["p"]?.turns.first)
        #expect(turn.looked)
        #expect(turn.parts.map(\.root) == ["/r", "/w"])
        #expect(turn.parts.map(\.before) == ["t1", "h1"])
        #expect(turn.parts.map(\.after) == [nil, "t2"])
        #expect(turn.parts.last?.files?.map(\.path) == ["a"])
        #expect(roster["p"]?.roots == ["/r", "/w"])
    }

    @Test func aFinishedTurnThatChangedFilesWaitsForReview() throws {
        var roster = AgentRoster()
        roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","prompt":"one"}"#))
        let id = try #require(roster["p"]?.turns.first?.id)
        roster.note(root: "/r", before: "t1", turn: id, paneID: "p")
        roster.touch(root: "/r", turn: id, paneID: "p")
        roster.note(after: "t2", files: [GitSnapshot.File(path: "a", added: 3, deleted: 1)], root: "/r", turn: id, paneID: "p")
        // Running: nothing to review yet.
        #expect(roster["p"]?.turns.first?.needsReview == false)
        roster.apply(try event(#"{"hook_event_name":"Stop"}"#))
        #expect(roster["p"]?.turns.first?.needsReview == true)
        let totals = try #require(roster["p"]?.turns.first?.totals)
        #expect(totals.files == 1 && totals.added == 3 && totals.deleted == 1)
        roster.mark(turn: id, reviewed: true, paneID: "p")
        #expect(roster["p"]?.turns.first?.needsReview == false)

        // A turn that changed nothing has nothing to review.
        roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","prompt":"two"}"#))
        let second = try #require(roster["p"]?.turns.last?.id)
        roster.note(root: "/r", before: "t2", turn: second, paneID: "p")
        roster.touch(root: "/r", turn: second, paneID: "p")
        roster.note(after: "t2", files: [], root: "/r", turn: second, paneID: "p")
        roster.apply(try event(#"{"hook_event_name":"Stop"}"#))
        #expect(roster["p"]?.turns.last?.needsReview == false)
    }

    @Test func markAllReviewedMarksOnlyTurnsThatWaitForReview() throws {
        var roster = AgentRoster()
        var ids: [Int] = []
        for (index, files) in [[GitSnapshot.File(path: "a", added: 1, deleted: 0)], [], [GitSnapshot.File(path: "b", added: 2, deleted: 0)]].enumerated() {
            roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","prompt":"p\#(index)"}"#))
            let id = try #require(roster["p"]?.turns.last?.id)
            roster.note(root: "/r", before: "t\(index)", turn: id, paneID: "p")
            roster.touch(root: "/r", turn: id, paneID: "p")
            roster.note(after: "t\(index + 1)", files: files, root: "/r", turn: id, paneID: "p")
            roster.apply(try event(#"{"hook_event_name":"Stop"}"#))
            ids.append(id)
        }
        // One still running is not marked: it has nothing to review yet.
        roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","prompt":"running"}"#))
        #expect(roster["p"]?.toReview == 2)

        roster.markAllReviewed(paneID: "p")
        #expect(roster["p"]?.toReview == 0)
        let reviewed = roster["p"]?.turns.map(\.reviewed)
        // The turn that changed nothing stays unmarked, as does the running one.
        #expect(reviewed == [true, false, true, false])

        // A single turn can be taken back.
        roster.mark(turn: ids[0], reviewed: false, paneID: "p")
        #expect(roster["p"]?.toReview == 1)
    }

    @Test func aFinishedTurnCanBeRemovedButNotARunningOne() throws {
        var roster = AgentRoster()
        roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","prompt":"one"}"#))
        roster.apply(try event(#"{"hook_event_name":"Stop"}"#))
        roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","prompt":"two"}"#))
        let ids = try #require(roster["p"]?.turns.map(\.id))

        #expect(roster.remove(turn: ids[1], paneID: "p") == nil)
        #expect(roster.remove(turn: ids[0], paneID: "p")?.prompt == "one")
        #expect(roster["p"]?.turns.map(\.prompt) == ["two"])
        #expect(roster.remove(turn: ids[0], paneID: "p") == nil)
        #expect(roster.remove(turn: ids[1], paneID: "elsewhere") == nil)
    }

    @Test func clearingFinishedTurnsKeepsRunningOnesAndFollowsTheScope() throws {
        var roster = AgentRoster()
        for pane in ["p", "q"] {
            func event(_ json: String) throws -> AgentEvent { try #require(AgentEvent(paneID: pane, payload: Data(json.utf8))) }
            roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","prompt":"one"}"#))
            roster.apply(try event(#"{"hook_event_name":"Stop"}"#))
            roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","prompt":"two"}"#))
            roster.apply(try event(#"{"hook_event_name":"Stop"}"#))
            roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","prompt":"three"}"#))
        }
        #expect(roster.finishedTurnCount() == 4)
        #expect(roster.finishedTurnCount(paneID: "p") == 2)
        #expect(roster.finishedTurnCount(paneID: "elsewhere") == 0)

        let fromP = roster.removeFinishedTurns(paneID: "p")
        #expect(fromP.map(\.paneID) == ["p", "p"])
        #expect(fromP.map(\.turn.prompt) == ["one", "two"])
        #expect(roster["p"]?.turns.map(\.prompt) == ["three"])
        #expect(roster["q"]?.turns.count == 3)

        let fromAll = roster.removeFinishedTurns()
        #expect(fromAll.map(\.paneID) == ["q", "q"])
        #expect(roster["q"]?.turns.map(\.prompt) == ["three"])
        #expect(roster.finishedTurnCount() == 0)
        #expect(roster.removeFinishedTurns().isEmpty)
    }

    /// What git says of a turn once its agent is gone, for whoever has the session by then: it leaves what the user
    /// did meanwhile, and is there when cleared turns come back.
    @Test func changesFoundLateReachTheTurnWhereverItIs() throws {
        let start = Date(timeIntervalSince1970: 1000)
        var roster = AgentRoster()
        roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","prompt":"one","session_id":"a"}"#), at: start)
        for root in ["/x", "/y"] {
            roster.note(root: root, before: "b", turn: 1, paneID: "p")
            roster.touch(root: root, turn: 1, paneID: "p")
        }
        roster.apply(try event(#"{"hook_event_name":"Stop","session_id":"a"}"#), at: start + 5)
        let last = try #require(roster["p"])
        var late = roster
        for root in ["/x", "/y"] {
            late.note(after: "c", files: [.init(path: "f", added: 1, deleted: 0)], root: root, turn: 1, paneID: "p")
        }
        late.note(worktree: "/y", session: "a", paneID: "p")
        let looked = try #require(late["p"])
        #expect(looked.sessions(changedSince: last) == ["a"] && last.sessions(changedSince: last) == [])

        // The user reverted a file in the meantime, in the agent and in the file.
        roster.set(reverted: ["f"], root: "/x", turn: 1, paneID: "p")
        var saved = TurnArchive(sessionID: "a", transcriptPath: nil, turns: try #require(roster["p"]).turns)
        saved.note(changesOf: looked, since: last)
        #expect(saved.turns[0].snapshots.map(\.reverted) == [["f"], nil] && saved.turns[0].snapshots.map(\.after) == ["c", "c"])
        #expect(saved.worktrees == ["/y"])

        roster.removeFinishedTurns(paneID: "p")
        roster.note(changesOf: looked, since: last, session: "a")
        roster.undoClearingTurns(paneID: "p")
        #expect(roster["p"]?.turns == saved.turns)
        #expect(roster["p"]?.worktrees == ["/y"])
    }

    /// A tree found late does not come after one the session has gone to since.
    @Test func aWorktreeFoundLateIsNotTheLatestOnceTheSessionHasMovedOn() {
        func merged(_ own: [String]) -> [String] { Agent.SessionDetails.worktrees(own, late: ["a", "b"], since: ["a"]) }
        #expect(merged(["a"]) == ["a", "b"])
        #expect(merged(["a", "c"]) == ["b", "a", "c"])
        #expect(merged([]) == ["a", "b"])
    }

    @Test func clearedTurnsComeBackAsTheyWere() throws {
        var roster = AgentRoster()
        for prompt in ["one", "two"] {
            roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","prompt":"\#(prompt)"}"#))
            roster.apply(try event(#"{"hook_event_name":"Stop"}"#))
        }
        let before = try #require(roster["p"]?.turns)
        #expect(roster["p"]?.canUndoClearingTurns == false)
        #expect(roster.undoClearingTurns(paneID: "p").isEmpty)

        roster.removeFinishedTurns(paneID: "p")
        #expect(roster["p"]?.turns.isEmpty == true)
        #expect(roster["p"]?.canUndoClearingTurns == true)
        #expect(roster.undoClearingTurns(paneID: "p") == before)
        #expect(roster["p"]?.turns == before)
        #expect(roster["p"]?.canUndoClearingTurns == false)
    }

    /// A turn that ran through the clearing may finish; one begun after it
    /// is new to clear, and clearing that is what Undo is about then.
    @Test func undoLastsUntilThereIsSomethingNewToClear() throws {
        var roster = AgentRoster()
        func ask(_ prompt: String) throws {
            roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","prompt":"\#(prompt)"}"#))
        }
        let stop = #"{"hook_event_name":"Stop"}"#
        try ask("one")
        roster.apply(try event(stop))
        try ask("two")
        roster.removeFinishedTurns(paneID: "p")
        // Nothing finished to clear: Undo is still about the first.
        roster.removeFinishedTurns(paneID: "p")
        roster.apply(try event(stop))
        #expect(roster["p"]?.canUndoClearingTurns == true)
        try ask("three")
        #expect(roster["p"]?.canUndoClearingTurns == true)
        roster.apply(try event(stop))
        #expect(roster["p"]?.canUndoClearingTurns == false)

        roster.removeFinishedTurns(paneID: "p")
        roster.undoClearingTurns(paneID: "p")
        #expect(roster["p"]?.turns.map(\.prompt) == ["two", "three"])

        // A new Claude in the pane starts over.
        roster.removeFinishedTurns(paneID: "p")
        roster.apply(try event(#"{"hook_event_name":"SessionStart","source":"startup","session_id":"new"}"#))
        #expect(roster["p"]?.canUndoClearingTurns == false)
    }

    /// A turn that ran through the clearing and was ended by a `/clear` can
    /// be cleared at once, also while the new session's first turn runs.
    @Test func aClearEndsUndoForTheTurnsClearedBeforeIt() throws {
        var roster = AgentRoster()
        func ask(_ prompt: String) throws {
            roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","prompt":"\#(prompt)"}"#))
        }
        try ask("one")
        roster.apply(try event(#"{"hook_event_name":"Stop"}"#))
        try ask("two")
        roster.removeFinishedTurns(paneID: "p")
        #expect(roster["p"]?.canUndoClearingTurns == true)

        roster.apply(try event(#"{"hook_event_name":"SessionStart","source":"clear","session_id":"new"}"#))
        #expect(roster["p"]?.canUndoClearingTurns == false)
        try ask("three")
        #expect(roster["p"]?.canUndoClearingTurns == false)

        #expect(roster.removeFinishedTurns(paneID: "p").map(\.turn.prompt) == ["two"])
        #expect(roster["p"]?.turns.map(\.prompt) == ["three"])
        roster.undoClearingTurns(paneID: "p")
        #expect(roster["p"]?.turns.map(\.prompt) == ["two", "three"])
    }

    /// The files a turn changed are looked up after it ends, and its
    /// background subagents may end while it is cleared.
    @Test func whatHappensToAClearedTurnIsThereWhenItComesBack() throws {
        var roster = AgentRoster()
        roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","prompt":"one"}"#))
        for id in ["a", "b"] {
            roster.apply(try event(#"{"hook_event_name":"SubagentStart","agent_id":"\#(id)","agent_type":"Explore"}"#))
        }
        let turn = try #require(roster["p"]?.turns.first?.id)
        roster.note(root: "/r", before: "x", turn: turn, paneID: "p")
        roster.apply(try event(#"{"hook_event_name":"Stop"}"#))
        #expect(roster["p"]?.subagents.map(\.id) == ["a", "b"])

        roster.removeFinishedTurns(paneID: "p")
        roster.touch(root: "/r", turn: turn, paneID: "p")
        roster.note(after: "y", files: [.init(path: "f", added: 1, deleted: 0)], root: "/r", turn: turn, paneID: "p")
        roster.apply(try event(#"{"hook_event_name":"SubagentStop","agent_id":"a"}"#))
        roster.undoClearingTurns(paneID: "p")

        let back = try #require(roster["p"]?.turns.first)
        #expect(back.parts.first?.files?.map(\.path) == ["f"])
        #expect(back.subagents.map(\.isRunning) == [false, true])
    }

    @Test func turnsAreCapped() throws {
        var roster = AgentRoster()
        for index in 0..<(Agent.turnHistory + 5) {
            roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","prompt":"p\#(index)"}"#))
        }
        #expect(roster["p"]?.turns.count == Agent.turnHistory)
        #expect(roster["p"]?.turns.last?.prompt == "p\(Agent.turnHistory + 4)")
    }
}
