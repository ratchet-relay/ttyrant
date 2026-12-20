import Foundation
import Testing
@testable import TTYrantKit

@Suite struct PromptSearchTests {
    private func prompts(_ texts: String...) -> [Agent.Prompt] {
        texts.enumerated().map { Agent.Prompt(id: $0.offset, text: $0.element, date: Date()) }
    }

    @Test func looksForTheFirstWordsAfterClaudesMark() throws {
        let search = try #require(PromptSearch(
            prompts: prompts("the agent rows look empty at the bottom when idle\nsecond line"), index: 0))
        #expect(search.patterns == [#"^\s*[>❯›]\s+the\s+agent\s+rows\s+look\s+empty\s+at\s+the"#, #"the\s+agent\s+rows\s+look\s+empty\s+at\s+the"#])
        #expect(search.skipping == 0)
        let regex = try NSRegularExpression(pattern: search.patterns[0])
        let line = "> the agent rows look empty at the bottom"
        #expect(regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil)
    }

    @Test func escapesWhatARegexWouldRead() throws {
        let search = try #require(PromptSearch(prompts: prompts("fix (a+b)*c? now"), index: 0))
        #expect(search.patterns[1] == #"fix\s+\(a\+b\)\*c\?\s+now"#)
    }

    @Test func passesOverLaterPromptsThatStartTheSameWay() throws {
        let list = prompts("yes", "no", "yes", "yes please do it")
        #expect(PromptSearch(prompts: list, index: 0)?.skipping == 2)
        #expect(PromptSearch(prompts: list, index: 2)?.skipping == 1)
        #expect(PromptSearch(prompts: list, index: 3)?.skipping == 0)
        #expect(PromptSearch(prompts: list, index: 9) == nil)
        #expect(PromptSearch(prompts: prompts("   "), index: 0) == nil)
    }

    @Test func theAgentKeepsWhatTheUserAsked() throws {
        var roster = AgentRoster()
        func event(_ json: String) throws -> AgentEvent {
            try #require(AgentEvent(paneID: "p", payload: Data(json.utf8)))
        }
        roster.apply(try event(#"{"hook_event_name":"SessionStart","source":"startup","cwd":"/x"}"#))
        roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","prompt":"first"}"#))
        roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","prompt":"  second \n"}"#))
        #expect(roster["p"]?.prompts.map(\.text) == ["first", "second"])
        roster.apply(try event(#"{"hook_event_name":"SessionStart","source":"clear","cwd":"/x"}"#))
        #expect(roster["p"]?.prompts.isEmpty == true)
    }
}
