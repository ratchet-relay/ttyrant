import Foundation
import Testing
@testable import TTYrantKit

@Suite struct AgentOrderTests {
    private func start(_ pane: String, in roster: inout AgentRoster) throws {
        let event = try #require(AgentEvent(paneID: pane, payload: Data(
            #"{"hook_event_name":"SessionStart","source":"startup","cwd":"/x"}"#.utf8)))
        roster.apply(event)
    }

    @Test func agentsFollowThePanesOrder() throws {
        var roster = AgentRoster()
        roster.paneOrder = ["a", "b", "c", "d"]
        for pane in ["c", "a", "d"] { try start(pane, in: &roster) }
        #expect(roster.agents.map(\.paneID) == ["a", "c", "d"])
        // A new agent goes where its pane is, not at the end.
        try start("b", in: &roster)
        #expect(roster.agents.map(\.paneID) == ["a", "b", "c", "d"])
        // A tab moved: the agents move with it.
        roster.paneOrder = ["d", "a", "b", "c"]
        #expect(roster.agents.map(\.paneID) == ["d", "a", "b", "c"])
        #expect(roster.neighbor(of: "d", offset: 1)?.paneID == "a")
    }

    @Test func anAgentWithNoKnownPaneGoesLastInArrivalOrder() throws {
        var roster = AgentRoster()
        for pane in ["x", "b", "y", "a"] { try start(pane, in: &roster) }
        roster.paneOrder = ["a", "b"]
        #expect(roster.agents.map(\.paneID) == ["a", "b", "x", "y"])
    }
}
