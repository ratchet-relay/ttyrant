import Foundation
import Testing
@testable import TTYrantKit

@Suite struct TranscriptUsageTests {
    private func reply(_ model: String, read: Int, sidechain: Bool = false) -> String {
        #"{"type":"assistant","isSidechain":\#(sidechain),"message":{"model":"\#(model)","usage":{"input_tokens":4,"cache_creation_input_tokens":6,"cache_read_input_tokens":\#(read),"output_tokens":900}}}"#
    }

    @Test func readsTheSessionsLatestReply() throws {
        let lines = [
            "cut off at the start of the tail\"}",
            reply("claude-opus-5-5", read: 1000),
            #"{"type":"user","message":{"content":"go"}}"#,
            reply("claude-fable-5-2", read: 49990),
            // A subagent's context is its own.
            reply("claude-haiku-5-5", read: 7, sidechain: true),
            #"{"type":"system"}"#,
        ]
        let usage = try #require(TranscriptUsage(tail: Data(lines.joined(separator: "\n").utf8)))
        #expect(usage == TranscriptUsage(model: "claude-fable-5-2", tokens: 50000))
        #expect(usage.percent(ofWindow: 1_000_000) == 5)
        #expect(usage.percent(ofWindow: nil) == 25)
        #expect(TranscriptUsage(model: nil, tokens: 300_000).percent(ofWindow: 200_000) == 100)
        // With no window given, more than the usual one holds means the large one.
        #expect(TranscriptUsage(model: nil, tokens: 300_000).percent(ofWindow: nil) == 30)
        #expect(TranscriptUsage(tail: Data(#"{"type":"user"}"#.utf8)) == nil)
        #expect(TranscriptUsage(path: "/nonexistent/transcript.jsonl") == nil)
    }

    @Test func namesAModelFromItsID() {
        #expect(ModelName.display("claude-opus-5-5") == "Opus 5.5")
        #expect(ModelName.display("claude-fable-5-2") == "Fable 5.2")
        #expect(ModelName.display("claude-sonnet-4-5-20250929") == "Sonnet 4.5")
        #expect(ModelName.display("Opus 5.5") == "Opus 5.5")
        #expect(ModelName.display("claude-") == "claude-")
    }

    @Test func aTranscriptFillsInAnAgentsModelAndContext() throws {
        var roster = AgentRoster()
        let start = #"{"hook_event_name":"SessionStart","model":"claude-opus-5-5","transcript_path":"/t.jsonl","context_window":{"context_window_size":1000000}}"#
        roster.apply(try #require(AgentEvent(paneID: "p", payload: Data(start.utf8))))
        #expect(roster["p"]?.model == "Opus 5.5")
        #expect(roster["p"]?.transcriptPath == "/t.jsonl")
        #expect(roster["p"]?.contextPercent == nil)
        roster.note(TranscriptUsage(model: "claude-fable-5-2", tokens: 150_000), paneID: "p")
        #expect(roster["p"]?.model == "Fable 5.2")
        #expect(roster["p"]?.contextPercent == 15)
    }

    @Test func aResumedSessionUsesTheWindowItsModelWasLastSeenWith() throws {
        var roster = AgentRoster()
        func apply(_ json: String, pane: String) throws {
            roster.apply(try #require(AgentEvent(paneID: pane, payload: Data(json.utf8))))
        }
        try apply(
            #"{"hook_event_name":"PreToolUse","tool_name":"Bash","model":"claude-opus-5-5","context_window":{"context_window_size":1000000}}"#,
            pane: "a")
        #expect(roster.knownWindows == ["Opus 5.5": 1_000_000])
        // The start of a resumed session names no model and no window.
        try apply(#"{"hook_event_name":"SessionStart","source":"resume","context_tokens":100000}"#, pane: "b")
        #expect(roster["b"]?.contextPercent == 50)
        roster.note(TranscriptUsage(model: "claude-opus-5-5", tokens: 100_000), paneID: "b")
        #expect(roster["b"]?.model == "Opus 5.5")
        #expect(roster["b"]?.contextPercent == 10)
    }
}
