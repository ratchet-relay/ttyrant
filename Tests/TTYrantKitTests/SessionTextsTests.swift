import Foundation
import Testing
@testable import TTYrantKit

@Suite struct SessionTextsTests {
    /// A word of the agent's title is found in the turn that has it, and the
    /// turns from before a `/clear` are another session's.
    @Test func onlyTheTurnsOfTheSessionAreSearched() throws {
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
        let texts = agent.sessionTexts
        #expect(texts.matchTexts(SearchQuery("popover"))?.turn == agent.turns[1].id)
        #expect(texts.matchTexts(SearchQuery("done"))?.turn == agent.turns[2].id)
        #expect(texts.matchTexts(SearchQuery("old")) == nil)
        #expect(texts.matchTexts(SearchQuery("")) == nil)
    }
}
