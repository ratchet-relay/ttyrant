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
        #expect(ModelName.display("claude-opus-4-6[1m]") == "Opus 4.6")
    }

    private func roster(_ payloads: String...) throws -> AgentRoster {
        var roster = AgentRoster()
        for json in payloads { roster.apply(try event(json)) }
        return roster
    }

    private func event(_ json: String) throws -> AgentEvent {
        try #require(AgentEvent(paneID: "p", payload: Data(json.utf8)))
    }

    private func switched(to model: String, session: String = "s", tokens: Int? = 100_000) -> String {
        let context = tokens.map { #","context_tokens":\#($0)"# } ?? ""
        return #"{"hook_event_name":"PostModelSwitch","session_id":"\#(session)","from_model":"claude-x","to_model":"\#(model)","source":"picker"\#(context)}"#
    }

    @Test func aSwitchedModelShowsAtOnceAndHoldsUntilItReplies() throws {
        var roster = try roster(#"{"hook_event_name":"SessionStart","source":"startup","session_id":"s"}"#)
        let old = TranscriptUsage(model: "claude-opus-5-5", tokens: 100_000)
        roster.note(old, paneID: "p")
        roster.apply(try event(switched(to: "claude-haiku-5-5")))
        #expect(roster["p"]?.model == "Haiku 5.5")
        #expect(roster["p"]?.state == .idle)
        // Switched again before any reply, the transcript is two models behind.
        roster.apply(try event(switched(to: "claude-fable-5-2")))
        roster.note(old, paneID: "p")
        #expect(roster["p"]?.model == "Fable 5.2")
        #expect(roster["p"]?.contextTokens == 100_000)
        // Once it has replied, the transcript is believed again.
        roster.note(TranscriptUsage(model: "claude-fable-5-2", tokens: 110_000), paneID: "p")
        roster.note(old, paneID: "p")
        #expect(roster["p"]?.model == "Opus 5.5")
    }

    @Test func aSwitchDoesNotHoldForAnotherSession() throws {
        var roster = try roster(
            switched(to: "claude-fable-5-2"),
            #"{"hook_event_name":"SessionStart","source":"resume","session_id":"t"}"#)
        roster.note(TranscriptUsage(model: "claude-opus-5-5", tokens: 10), paneID: "p")
        #expect(roster["p"]?.model == "Opus 5.5")
    }

    @Test func aSubagentsModelAndWindowAreNotTheSessions() throws {
        var roster = try roster(
            #"{"hook_event_name":"PreToolUse","tool_name":"Agent","session_id":"s","model":"claude-opus-5-5","context_window":{"used_percentage":20,"context_window_size":1000000}}"#)
        let before = roster["p"]
        for name in ["PreToolUse", "PostToolUse", "PermissionRequest", "SubagentStop"] {
            roster.apply(try event(
                #"{"hook_event_name":"\#(name)","tool_name":"Bash","session_id":"s","agent_id":"a1","agent_type":"Explore","model":"claude-haiku-5-5","context_window":{"used_percentage":90,"context_window_size":200000}}"#))
            #expect(roster["p"]?.model == "Opus 5.5")
            #expect(roster["p"]?.contextWindow == 1_000_000)
            #expect(roster["p"]?.contextPercent == before?.contextPercent)
            #expect(roster["p"]?.contextTokens == before?.contextTokens)
        }
        // What it tells of its model's window is still worth knowing.
        #expect(roster.knownWindows == ["Opus 5.5": 1_000_000, "Haiku 5.5": 200_000])
    }

    @Test func aSwitchedModelBringsItsOwnWindow() throws {
        var roster = try roster(
            #"{"hook_event_name":"PreToolUse","tool_name":"Bash","session_id":"s","model":"claude-opus-5-5","context_window":{"context_window_size":1000000}}"#,
            switched(to: "claude-haiku-5-5"))
        #expect(roster["p"]?.contextPercent == 50)
        roster.apply(try event(switched(to: "claude-opus-5-5")))
        #expect(roster["p"]?.contextPercent == 10)
        roster.apply(try event(switched(to: "claude-opus-4-6[1m]")))
        #expect(roster["p"]?.model == "Opus 4.6")
        #expect(roster["p"]?.contextPercent == 10)
        // The plain model of that name has the usual window.
        #expect(roster.knownWindows == ["Opus 5.5": 1_000_000])
        roster.apply(try event(switched(to: "claude-opus-4-6")))
        #expect(roster["p"]?.contextPercent == 50)
    }

    /// Claude counts 0 tokens until the process has had a reply.
    @Test(arguments: [nil, 0]) func aSwitchKeepsTheContextItDoesNotTell(tokens: Int?) throws {
        var roster = try roster(
            #"{"hook_event_name":"SessionStart","source":"resume","session_id":"s","model":"claude-opus-5-5","context_tokens":100000,"context_window":{"context_window_size":1000000}}"#)
        #expect(roster["p"]?.contextPercent == 10)
        roster.apply(try event(switched(to: "claude-haiku-5-5", tokens: tokens)))
        #expect(roster["p"]?.contextTokens == 100_000)
        #expect(roster["p"]?.contextPercent == 50)
    }

    @Test func aReplyOfTheNextTurnEndsTheHoldWhateverItsModelIsCalled() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        func reply(_ model: String, at seconds: Double) throws -> TranscriptUsage {
            let time = start.addingTimeInterval(seconds).formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
            return try #require(TranscriptUsage(tail: Data(
                #"{"type":"assistant","timestamp":"\#(time)","message":{"model":"\#(model)","usage":{"input_tokens":10}}}"#.utf8)))
        }
        var roster = AgentRoster()
        roster.apply(try event(switched(to: "eu.anthropic.claude-fable-5-2")), at: start)
        // Asked for before the switch, written after it.
        roster.note(try reply("claude-opus-5-5", at: 1), paneID: "p")
        #expect(roster["p"]?.model == "eu.anthropic.claude-fable-5-2")
        roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","session_id":"s","prompt":"go"}"#), at: start.addingTimeInterval(5))
        roster.note(try reply("claude-opus-5-5", at: 1), paneID: "p")
        #expect(roster["p"]?.model == "eu.anthropic.claude-fable-5-2")
        roster.note(try reply("claude-fable-5-2", at: 8), paneID: "p")
        #expect(roster["p"]?.model == "Fable 5.2")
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
        #expect(roster["p"]?.contextTokens == 150_000)
        // A share from the status line becomes a count through the window.
        let status = #"{"hook_event_name":"PreToolUse","tool_name":"Bash","context_window":{"used_percentage":20,"context_window_size":1000000}}"#
        roster.apply(try #require(AgentEvent(paneID: "p", payload: Data(status.utf8))))
        #expect(roster["p"]?.contextTokens == 200_000)
        // A `/clear` empties the context, and the old transcript no longer counts.
        let clear = #"{"hook_event_name":"SessionEnd","reason":"clear"}"#
        roster.apply(try #require(AgentEvent(paneID: "p", payload: Data(clear.utf8))))
        #expect(roster["p"]?.contextTokens == 0)
        #expect(roster["p"]?.contextPercent == 0)
        #expect(roster["p"]?.transcriptPath == nil)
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
        #expect(roster["b"]?.contextTokens == 100_000)
        roster.note(TranscriptUsage(model: "claude-opus-5-5", tokens: 100_000), paneID: "b")
        #expect(roster["b"]?.model == "Opus 5.5")
        #expect(roster["b"]?.contextPercent == 10)
    }
}

@Suite struct TranscriptSessionNameTests {
    private func tail(_ lines: [String]) -> Data { Data(lines.joined(separator: "\n").utf8) }
    private let reply = #"{"type":"assistant","message":{"model":"claude-opus-5-5","usage":{"input_tokens":10}}}"#

    @Test func theUsersNameWinsOverClaudes() throws {
        let usage = try #require(TranscriptUsage(tail: tail([
            #"{"type":"custom-title","customTitle":"Old name","sessionId":"s"}"#,
            reply,
            #"{"type":"custom-title","customTitle":" Bar colors ","sessionId":"s"}"#,
            #"{"type":"ai-title","aiTitle":"Make the bars follow the theme","sessionId":"s"}"#,
        ])))
        #expect(usage.sessionName == "Bar colors")
        #expect(usage.tokens == 10)
    }

    @Test func claudesNameStandsInAndANameNeedsNoReply() throws {
        let named = try #require(TranscriptUsage(tail: tail([reply, #"{"type":"ai-title","aiTitle":"Fix the rows"}"#])))
        #expect(named.sessionName == "Fix the rows")
        let only = try #require(TranscriptUsage(tail: tail([#"{"type":"ai-title","aiTitle":"Fix the rows"}"#])))
        #expect(only.tokens == 0)
        #expect(TranscriptUsage(tail: tail([reply]))?.sessionName == nil)
    }

    @Test func theAgentIsTitledByItsSessionUntilItStartsOver() throws {
        var roster = AgentRoster()
        let start = try #require(AgentEvent(paneID: "p", payload: Data(
            #"{"hook_event_name":"SessionStart","source":"startup","cwd":"/x/ttyrant","session_id":"s"}"#.utf8)))
        roster.apply(start, at: Date())
        #expect(roster["p"]?.title == "ttyrant")
        roster.note(TranscriptUsage(model: nil, tokens: 0, sessionName: "Fix the rows"), paneID: "p")
        #expect(roster["p"]?.title == "Fix the rows")
        #expect(roster["p"]?.contextPercent == nil)
        let clear = try #require(AgentEvent(paneID: "p", payload: Data(
            #"{"hook_event_name":"SessionStart","source":"clear","cwd":"/x/ttyrant","session_id":"t"}"#.utf8)))
        roster.apply(clear, at: Date())
        #expect(roster["p"]?.title == "ttyrant")
    }
}
