import Foundation
import Testing
@testable import TTYrantKit

/// The pull requests a session has worked on: the ones it opened and the
/// ones of the branches its turns worked in, until `/clear`.
@Suite struct AgentPullRequestsTests {
    private func event(_ json: String, pane: String = "p") throws -> AgentEvent {
        try #require(AgentEvent(message: Data("\(pane)\n\(json)".utf8)))
    }

    private func start(_ reason: String, session: String) throws -> AgentEvent {
        try event(#"{"hook_event_name":"SessionStart","source":"\#(reason)","session_id":"\#(session)"}"#)
    }

    /// A command of the agent's has opened these, as a plugin says.
    private func open(_ urls: [String] = ["https://github.com/o/r/pull/80"], in roster: inout AgentRoster, pane: String = "p") throws {
        let command = try event(#"{"hook_event_name":"PostToolUse","tool_name":"Bash"}"#, pane: pane)
        let session = try #require(roster[pane]?.sessionID)
        roster.note(opened: urls, session: session, turn: roster.turn(of: command), paneID: pane)
    }

    @Test func aLinkFindsThePanesOfASessionAndOfAPullRequestsOpener() throws {
        var roster = AgentRoster()
        func start(_ pane: String, _ session: String, _ reason: String = "startup") throws {
            roster.apply(try event(
                #"{"hook_event_name":"SessionStart","source":"\#(reason)","session_id":"\#(session)"}"#, pane: pane))
            roster.apply(try event(
                #"{"hook_event_name":"UserPromptSubmit","session_id":"\#(session)","prompt":"go"}"#, pane: pane))
        }
        try start("a", "s1")
        try open(["https://github.com/o/r/pull/7"], in: &roster, pane: "a")
        try start("b", "s2")
        #expect(roster.panes(ofSession: "S1") == ["a"])
        #expect(roster.panes(ofSession: "s3").isEmpty)
        #expect(roster.panes(thatOpened: "https://github.com/O/r/pull/7") == ["a"])
        #expect(roster.panes(thatOpened: "https://github.com/o/r/pull/8").isEmpty)
        // After a `/clear` the pane still holds the session, but one that is on it now comes first.
        try start("a", "s4", "clear")
        #expect(roster.panes(ofSession: "s1") == ["a"])
        try start("b", "s1", "resume")
        #expect(roster.panes(ofSession: "s1") == ["b", "a"])
    }

    @Test func theListLastsTheSessionAndAClearStartsItOver() throws {
        var roster = AgentRoster()
        roster.apply(try start("startup", session: "s1"))
        try open(in: &roster)
        roster.note(pullRequests: ["https://github.com/o/r/pull/81", "https://github.com/o/r/pull/80"], paneID: "p")
        #expect(roster["p"]?.pullRequests == ["https://github.com/o/r/pull/80", "https://github.com/o/r/pull/81"])

        roster.apply(try start("compact", session: "s1"))
        #expect(roster["p"]?.pullRequests.count == 2)

        roster.apply(try start("clear", session: "s2"))
        #expect(roster["p"]?.pullRequests == [])
    }

    @Test func theListsBeforeAClearStayUntilClaudeStartsAfresh() throws {
        let url = "https://github.com/o/r/pull/"
        var roster = AgentRoster()
        // Session ids that sort against the order the sessions came in.
        for (reason, session, pulls) in [("startup", "c", ["1", "2"]), ("clear", "b", ["3", "1"]), ("clear", "a", ["2", "4"])] {
            roster.apply(try start(reason, session: session))
            roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","session_id":"\#(session)","prompt":"go"}"#))
            roster.note(pullRequests: pulls.map { url + $0 }, paneID: "p")
        }
        #expect(roster["p"]?.pullRequests == [url + "2", url + "4"])
        // One the current session has too is listed there alone.
        #expect(roster["p"]?.earlierPullRequests == [url + "1", url + "3"])

        roster.apply(try start("clear", session: "d"))
        #expect(roster["p"]?.pullRequests == [])
        #expect(roster["p"]?.earlierPullRequests == [url + "1", url + "2", url + "3", url + "4"])

        roster.apply(try start("startup", session: "e"))
        #expect(roster["p"]?.earlierPullRequests == [])
    }

    /// Hidden ones leave the list and nothing else: the sessions keep them,
    /// search finds them, and a later `/clear` adds only its own session's.
    @Test func thoseBeforeAClearCanBeHidden() throws {
        let url = "https://github.com/o/r/pull/"
        var roster = AgentRoster()
        for (reason, session, pull) in [("startup", "s1", "1"), ("clear", "s2", "2")] {
            roster.apply(try start(reason, session: session))
            roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","session_id":"\#(session)","prompt":"go"}"#))
            roster.note(pullRequests: [url + pull], paneID: "p")
        }
        roster.clearDone(pullRequests: [url + "1"], tickets: [], titles: [url + "1": "First"], paneID: "p")
        var agent = try #require(roster["p"])
        #expect(agent.earlierPullRequests == [])
        #expect(agent.pullRequests == [url + "2"])
        #expect(agent.sessionPullRequests["s1"] == [url + "1"])
        let found = SessionRecord(agent).pulls.first { $0.url == url + "1" }
        #expect(found?.title == "First")

        roster.apply(try start("clear", session: "s3"))
        #expect(roster["p"]?.earlierPullRequests == [url + "2"])

        // Resumed, the session has its own again, and after a `/clear` too.
        roster.apply(try start("resume", session: "s1"))
        agent = try #require(roster["p"])
        #expect(agent.pullRequests == [url + "1"])
        roster.apply(try start("clear", session: "s4"))
        #expect(roster["p"]?.earlierPullRequests == [url + "1", url + "2"])
        roster.clearDone(pullRequests: [url + "1", url + "2"], tickets: [], paneID: "p")
        #expect(roster["p"]?.earlierPullRequests == [])
        // Not the session's own start: the rest stay hidden.
        roster.apply(try start("resume", session: "s2"))
        roster.apply(try start("clear", session: "s5"))
        #expect(roster["p"]?.earlierPullRequests == [url + "2"])
    }

    @Test func thoseClearedLastCanBeBroughtBack() throws {
        let url = "https://github.com/o/r/pull/"
        var roster = AgentRoster()
        for (reason, session, pull) in [("startup", "s1", "1"), ("clear", "s2", "2")] {
            roster.apply(try start(reason, session: session))
            roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","session_id":"\#(session)","prompt":"go"}"#))
            roster.note(pullRequests: [url + pull], paneID: "p")
        }
        #expect(roster["p"]?.clearedDone.pullRequests == [])
        roster.clearDone(pullRequests: [url + "1"], tickets: [], paneID: "p")
        #expect(roster["p"]?.clearedDone.pullRequests == [url + "1"])
        // With nothing to clear there is nothing to forget.
        roster.clearDone(pullRequests: [], tickets: [], paneID: "p")
        // Its repository moves meanwhile.
        roster.follow(movedPullRequests: [url + "1": url + "10"])
        roster.undoClearingDone(paneID: "p")
        #expect(roster["p"]?.earlierPullRequests == [url + "10"])
        #expect(roster["p"]?.clearedDone.pullRequests == [])

        // The current session's own are cleared too, and stay so after a `/clear`.
        roster.clearDone(pullRequests: [url + "2"], tickets: [], paneID: "p")
        var agent = try #require(roster["p"])
        #expect(agent.hides(pullRequest: url + "2") && !agent.hides(pullRequest: url + "10"))
        #expect(agent.listedPullRequests == [url + "2"])
        roster.apply(try start("clear", session: "s3"))
        #expect(roster["p"]?.earlierPullRequests == [url + "10"])
        // The session is resumed and has its own again: none is left to bring back.
        roster.apply(try start("resume", session: "s2"))
        agent = try #require(roster["p"])
        #expect(agent.clearedDone.pullRequests == [] && !agent.hides(pullRequest: url + "2"))
    }

    @Test func theyAreOfferedBackUntilTheNextPrompt() throws {
        let url = "https://github.com/o/r/pull/1"
        var roster = AgentRoster()
        roster.apply(try start("startup", session: "s1"))
        roster.note(pullRequests: [url], paneID: "p")
        roster.clearDone(pullRequests: [url], tickets: [], paneID: "p")
        #expect(roster["p"]?.clearedDone.pullRequests == [url])
        roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","session_id":"s1","prompt":"next"}"#))
        let agent = try #require(roster["p"])
        #expect(agent.clearedDone.pullRequests == [] && agent.hides(pullRequest: url))
    }

    /// A removed one is gone from the list, its turn and search, and stays
    /// gone when found again, after a `/clear` and once resumed.
    @Test func aRemovedOneStaysAway() throws {
        let url = "https://github.com/o/r/pull/80", other = "https://github.com/o/r/pull/81"
        var roster = AgentRoster()
        roster.apply(try start("startup", session: "s1"))
        roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","session_id":"s1","prompt":"go"}"#))
        try open(in: &roster)
        roster.note(pullRequests: [other], paneID: "p")
        #expect(roster["p"]?.turns.first?.openedPullRequests == [url])

        roster.remove(pullRequest: url, earlier: false, paneID: "p")
        func check(_ place: Comment) throws {
            let agent = try #require(roster["p"])
            #expect(agent.listedPullRequests + agent.earlierPullRequests == [other], place)
            #expect(agent.turns.first?.openedPullRequests == nil, place)
            #expect(SessionRecord(agent).pulls.map(\.url) == [other], place)
            #expect(SessionRecord(agent).matchNames(SearchQuery(url, pullURLs: { [$0] })) == nil, place)
        }
        try check("removed")
        roster.note(pullRequests: [url], paneID: "p")
        try check("found by its branch")
        try open(in: &roster)
        try check("opened again")
        roster.apply(try start("clear", session: "s2"))
        try check("after a /clear")
        roster.apply(try start("resume", session: "s1"))
        try check("resumed")
        roster.follow(movedPullRequests: [url: url + "0"])
        try check("moved")
    }

    /// Removing takes it from the sessions behind the row and no other.
    @Test func aRemovedOneStaysWithTheOtherSessionThatHasIt() throws {
        let url = "https://github.com/o/r/pull/80"
        var roster = AgentRoster()
        for (reason, session) in [("startup", "s1"), ("clear", "s2")] {
            roster.apply(try start(reason, session: session))
            roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","session_id":"\#(session)","prompt":"go"}"#))
            roster.note(pullRequests: [url], paneID: "p")
        }
        #expect(roster["p"]?.earlierPullRequests == [])
        roster.remove(pullRequest: url, earlier: false, paneID: "p")
        var agent = try #require(roster["p"])
        #expect(agent.listedPullRequests == [])
        #expect(agent.earlierPullRequests == [url])
        #expect(SessionRecord(agent).pulls.map(\.url) == [url])

        roster.remove(pullRequest: url, earlier: true, paneID: "p")
        agent = try #require(roster["p"])
        #expect(agent.earlierPullRequests == [])
        #expect(SessionRecord(agent).pulls.isEmpty)
    }

    /// Removed while its session's turns were still being read.
    @Test func aRestoredTurnDoesNotBringARemovedOneBack() throws {
        let url = "https://github.com/o/r/pull/80"
        var turn = Agent.Turn(id: 1, prompt: "go", sessionID: "s1", started: Date(timeIntervalSince1970: 1))
        turn.openedPullRequests = [url]
        var roster = AgentRoster()
        roster.apply(try start("resume", session: "s1"))
        roster.note(pullRequests: [url], paneID: "p")
        roster.remove(pullRequest: url, earlier: false, paneID: "p")
        roster.restore(TurnArchive(sessionID: "s1", transcriptPath: nil, turns: [turn], pullRequests: [url]), paneID: "p")
        #expect(roster["p"]?.listedPullRequests == [])
        #expect(roster["p"]?.turns.count == 1)
        #expect(roster["p"]?.turns.first?.openedPullRequests == nil)
    }

    @Test func resumingAClearedSessionShowsItsListAgain() throws {
        var roster = AgentRoster()
        roster.apply(try start("startup", session: "s1"))
        try open(in: &roster)
        roster.apply(try start("clear", session: "s2"))
        roster.note(pullRequests: ["https://github.com/o/r/pull/82"], paneID: "p")

        roster.apply(try start("resume", session: "s1"))
        #expect(roster["p"]?.pullRequests == ["https://github.com/o/r/pull/80"])
        roster.apply(try start("resume", session: "s2"))
        #expect(roster["p"]?.pullRequests == ["https://github.com/o/r/pull/82"])
    }

    /// Issue 212: a moved repository's pull requests keep their place, their
    /// titles and who opened them, under their new URLs.
    @Test func aMovedPullRequestTakesItsOldOnesPlaceInEverySession() throws {
        let old = "https://github.com/o/r/pull/80", new = "https://github.com/n/r/pull/80"
        let other = "https://github.com/o/x/pull/1"
        var roster = AgentRoster()
        roster.apply(try start("startup", session: "s1"))
        try open(in: &roster)
        roster.note(pullRequests: [other], paneID: "p")
        roster.note(branches: [], pullRequestTitles: [old: "T"], paneID: "p")
        roster.apply(try start("clear", session: "s2"))
        // Listed under both URLs, the old one only worked on.
        roster.note(pullRequests: [old, other, new], paneID: "p")

        roster.follow(movedPullRequests: [old: new])
        let agent = try #require(roster["p"])
        #expect(agent.sessionPullRequests == ["s1": [new, other], "s2": [new, other]])
        #expect(agent.sessionDetails["s1"]?.pullRequestTitles == [new: "T"])
        #expect(agent.sessionDetails["s1"]?.openedPullRequests == [new: true, other: false])
        #expect(agent.sessionDetails["s2"]?.openedPullRequests == [new: false, other: false])
    }

    @Test func aSavedSessionsMovedPullRequestIsOpenedIfItWasUnderEitherURL() {
        let old = "https://github.com/o/r/pull/80", new = "https://github.com/n/r/pull/80"
        for (was, now, expected) in [(true, false, true), (nil, false, nil), (false, false, false)] as [(Bool?, Bool?, Bool?)] {
            var opened: [String: Bool] = [:]
            opened[old] = was
            opened[new] = now
            var saved = TurnArchive(
                sessionID: "s", transcriptPath: nil, turns: [], pullRequests: [old, new],
                pullRequestTitles: [old: "Old", new: "New"], openedPullRequests: opened)
            saved.follow(movedPullRequests: [old: new])
            #expect(saved.pullRequests == [new])
            #expect(saved.pullRequestTitles == [new: "New"])
            #expect(saved.openedPullRequests?[new] == expected)
            #expect(saved.openedPullRequests?[old] == nil)
        }
    }

    /// A `/clear` often comes partway through a task. Only the place goes on
    /// to the next session, not the work: a new Claude starts with neither.
    @Test func aClearedAgentIsStillInItsWorktree() throws {
        var roster = AgentRoster()
        roster.apply(try start("startup", session: "s1"))
        for tree in ["/one", "/two"] { roster.note(worktree: tree, session: "s1", paneID: "p") }
        roster.apply(try event(#"{"hook_event_name":"SessionEnd","reason":"clear","session_id":"s1"}"#))
        roster.apply(try start("clear", session: "s2"))
        #expect(roster["p"]?.worktrees == ["/one", "/two"])
        #expect(roster["p"]?.sessionRoots == [])

        roster.note(worktree: "/three", session: "s2", paneID: "p")
        #expect(roster["p"]?.sessionDetails["s1"]?.worktrees == ["/one", "/two"])

        roster.apply(try start("startup", session: "s3"))
        #expect(roster["p"]?.worktrees == [])
    }

    @Test func theSessionsRootsAreThoseItWorkedInItself() throws {
        var roster = AgentRoster()
        roster.apply(try start("startup", session: "s1"))
        roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","session_id":"s1","prompt":"one"}"#))
        let first = try #require(roster["p"]?.turns.last?.id)
        roster.work(in: "/old", turn: first, paneID: "p")

        roster.apply(try start("clear", session: "s2"))
        roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","session_id":"s2","prompt":"two"}"#))
        let second = try #require(roster["p"]?.turns.last?.id)
        for root in ["/repo", "/repo-readme-test", "/repo"] { roster.work(in: root, turn: second, paneID: "p") }
        // Named in a command: its changes are looked at, and no more.
        roster.touch(root: "/repo-theirs", turn: second, paneID: "p")
        // The first session's git was slow, and says so only now.
        roster.work(in: "/old-too", turn: first, paneID: "p")
        #expect(roster["p"]?.sessionRoots == ["/repo", "/repo-readme-test"])

        roster.apply(try start("startup", session: "s2"))
        #expect(roster["p"]?.sessionRoots == [])
    }

    /// A pull request is kept with the turn that opened it, not one found by
    /// its branch, follows it to a new URL and leads a search to the turn.
    @Test func theTurnThatOpenedAPullRequestKeepsIt() throws {
        let url = "https://github.com/o/r/pull/80"
        var roster = AgentRoster()
        roster.apply(try start("startup", session: "s1"))
        for (prompt, opens) in [("one", false), ("open it", true), ("three", false)] {
            roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","session_id":"s1","prompt":"\#(prompt)"}"#))
            if opens {
                try open(in: &roster)
                try open(in: &roster)
            }
            roster.apply(try event(#"{"hook_event_name":"Stop","session_id":"s1"}"#))
        }
        roster.note(pullRequests: ["https://github.com/o/r/pull/81"], paneID: "p")
        let agent = try #require(roster["p"])
        #expect(agent.turns.map(\.openedPullRequests) == [nil, [url], nil])

        let titles = [url: "Search it all"]
        let record = SessionRecord(agent, titles: titles)
        for query in ["80", "pr 80", url, "search it"] {
            #expect(record.matchNames(SearchQuery(query, pullURLs: { $0.hasPrefix("https://github.com") ? [$0] : [] }))?.turn == agent.turns[1].id, "\(query)")
        }
        let other = record.matchNames(SearchQuery("81"))
        #expect(other != nil && other?.turn == nil)

        let moved = "https://github.com/new/r/pull/80"
        roster.follow(movedPullRequests: [url: moved])
        #expect(roster["p"]?.turns[1].openedPullRequests == [moved])
        var archive = TurnArchive(sessionID: "s1", transcriptPath: nil, turns: agent.turns, pullRequests: [url])
        archive.follow(movedPullRequests: [url: moved])
        #expect(archive.turns[1].openedPullRequests == [moved])
        #expect(SessionRecord(archive).matchNames(SearchQuery("80"))?.turn == agent.turns[1].id)
    }

    /// A plugin says so only a moment after the command has ended.
    @Test func whatACommandOpenedIsItsSessionsAndTurnsAlsoAfterAClear() throws {
        let url = "https://github.com/o/r/pull/80"
        var roster = AgentRoster()
        roster.apply(try start("startup", session: "s1"))
        roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","session_id":"s1","prompt":"go"}"#))
        let turn = roster.turn(of: try event(#"{"hook_event_name":"PostToolUse","tool_name":"Bash"}"#))
        roster.apply(try start("clear", session: "s2"))
        roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","session_id":"s2","prompt":"more"}"#))
        roster.note(opened: [url], session: "s1", turn: turn, paneID: "p")
        var agent = try #require(roster["p"])
        #expect(agent.pullRequests.isEmpty)
        #expect(agent.earlierPullRequests == [url])
        #expect((agent.turns + agent.clearedTurns).first { $0.id == turn }?.openedPullRequests == [url])

        // Another Claude in the same pane has nothing to do with it.
        roster.apply(try start("startup", session: "s3"))
        roster.note(opened: [url], session: "gone", turn: turn, paneID: "p")
        agent = try #require(roster["p"])
        #expect(agent.sessionPullRequests["gone"] == nil && agent.pullRequests.isEmpty)
    }

    /// Also when the user cleared the session's turns before the `/clear`,
    /// so that nothing else in the pane tells of the session.
    @Test func whatACommandOpenedIsItsSessionsWhenItsTurnsWereClearedBeforeAClear() throws {
        let url = "https://github.com/o/r/pull/80"
        var roster = AgentRoster()
        roster.apply(try start("startup", session: "s1"))
        roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","session_id":"s1","prompt":"go"}"#))
        let turn = roster.turn(of: try event(#"{"hook_event_name":"PostToolUse","tool_name":"Bash"}"#))
        roster.apply(try event(#"{"hook_event_name":"Stop","session_id":"s1"}"#))
        roster.removeFinishedTurns(paneID: "p")
        roster.apply(try start("clear", session: "s2"))
        roster.note(opened: [url], session: "s1", turn: turn, paneID: "p")
        #expect(roster["p"]?.pullRequests == [])
        #expect(roster["p"]?.earlierPullRequests == [url])

        // Another Claude in the same pane has nothing to do with it.
        roster.apply(try start("startup", session: "s3"))
        roster.note(opened: [url], session: "s1", turn: turn, paneID: "p")
        #expect(roster["p"]?.sessionPullRequests["s1"] == nil)
    }
}
