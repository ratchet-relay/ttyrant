import Foundation
import Testing
@testable import TTYrantKit

@Suite struct AgentPromptsTests {
    @Test func theAgentKeepsWhatTheUserAskedUntilItStartsOver() throws {
        var roster = AgentRoster()
        func event(_ json: String) throws -> AgentEvent {
            try #require(AgentEvent(paneID: "p", payload: Data(json.utf8)))
        }
        roster.apply(try event(#"{"hook_event_name":"SessionStart","source":"startup","cwd":"/x"}"#))
        roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","prompt":"first"}"#))
        roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","prompt":"  second \n"}"#))
        roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","prompt":"   "}"#))
        #expect(roster["p"]?.prompts.map(\.text) == ["first", "second"])
        roster.apply(try event(#"{"hook_event_name":"SessionStart","source":"clear","cwd":"/x"}"#))
        #expect(roster["p"]?.prompts.isEmpty == true)
    }
}
