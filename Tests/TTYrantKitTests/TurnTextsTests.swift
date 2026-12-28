import Foundation
import Testing
@testable import TTYrantKit

@Suite struct TurnTextsTests {
    /// A word of the agent's title is found in the turn that has it, and so
    /// is one from before a `/clear`: Agent Detail lists those turns too.
    @Test func everyTurnInTheDetailIsSearched() throws {
        var roster = AgentRoster()
        func apply(_ fields: [String: Any]) throws {
            let payload = try JSONSerialization.data(withJSONObject: fields)
            roster.apply(try #require(AgentEvent(paneID: "p", payload: payload)))
        }
        for (session, prompt) in [("a", "old words"), ("b", "fix the popover"), ("b", "go on")] {
            try apply(["hook_event_name": "UserPromptSubmit", "prompt": prompt, "session_id": session])
            try apply(["hook_event_name": "Stop", "session_id": session, "last_assistant_message": "Done."])
        }
        let agent = try #require(roster["p"])
        #expect(agent.turns.count == 3)
        let texts = agent.turnTexts
        #expect(texts.matchTexts(SearchQuery("popover"))?.turn == agent.turns[1].id)
        #expect(texts.matchTexts(SearchQuery("done"))?.turn == agent.turns[2].id)
        #expect(texts.matchTexts(SearchQuery("old"))?.turn == agent.turns[0].id)
        #expect(texts.matchTexts(SearchQuery("")) == nil)
    }
}
