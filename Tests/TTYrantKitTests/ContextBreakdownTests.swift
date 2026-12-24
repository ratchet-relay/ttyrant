import Foundation
import Testing

@testable import TTYrantKit

@Suite struct ContextBreakdownTests {
    private func attachment(_ type: String, _ size: Int) -> String {
        #"{"type":"attachment","attachment":{"type":"\#(type)"},"rendered":[{"content":"\#(String(repeating: "a", count: size))"}]}"#
    }

    private func reply(_ id: String, read: Int, text: String = "", tool: (id: String, name: String)? = nil) -> String {
        let content = tool.map { #"{"type":"tool_use","id":"\#($0.id)","name":"\#($0.name)","input":{"command":"\#(text)"}}"# }
            ?? #"{"type":"text","text":"\#(text)"}"#
        return #"{"type":"assistant","message":{"id":"\#(id)","usage":{"input_tokens":\#(read),"cache_creation_input_tokens":0,"cache_read_input_tokens":0},"content":[\#(content)]}}"#
    }

    private func prompt(_ text: String) -> String {
        #"{"type":"user","message":{"content":"\#(text)"}}"#
    }

    private func result(_ id: String, _ size: Int) -> String {
        #"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"\#(id)","content":"\#(String(repeating: "r", count: size))"}]}}"#
    }

    private func read(_ lines: [String]) -> ContextBreakdown? {
        var reader = ContextReader(path: "/nonexistent")
        reader.read(Data((lines.joined(separator: "\n") + "\n").utf8))
        return reader.breakdown
    }

    private func tokens(_ breakdown: ContextBreakdown?, _ kind: String) -> Int? {
        breakdown?.parts.first { $0.kind == kind }?.tokens
    }

    @Test func theFirstReplySharesItsTokensAndLeavesTheRestToTheSystemPrompt() throws {
        let breakdown = try #require(read([
            attachment("skill_listing", 40_000),
            attachment("instructions", 20_000),
            attachment("prompt_snapshot", 0).replacingOccurrences(of: #","rendered":[{"content":""}]"#, with: ""),
            prompt(String(repeating: "p", count: 400)),
            reply("m1", read: 40_000),
        ]))
        #expect(breakdown.start == 40_000)
        #expect(breakdown.total == 40_000)
        #expect(breakdown.added == 0)
        #expect(tokens(breakdown, "Skills") == 10_000)
        #expect(tokens(breakdown, "CLAUDE.md files") == 5_000)
        #expect(tokens(breakdown, ContextReader.prompts) == 100)
        #expect(tokens(breakdown, ContextReader.base) == 24_900)
        #expect(breakdown.parts.first?.kind == ContextReader.base)
        #expect(breakdown.parts.reduce(0) { $0 + $1.tokens } == 40_000)
    }

    @Test func laterTokensAreSharedAmongWhatCameBetweenReplies() throws {
        let breakdown = try #require(read([
            prompt("go"),
            reply("m1", read: 10_000, text: String(repeating: "x", count: 100), tool: ("t1", "Bash")),
            // A second block of the same reply does not count its usage again.
            reply("m1", read: 10_000, text: String(repeating: "x", count: 100)),
            result("t1", 600),
            reply("m2", read: 11_000),
        ]))
        #expect(breakdown.start == 10_000)
        #expect(breakdown.total == 11_000)
        #expect(breakdown.added == 1_000)
        #expect(tokens(breakdown, "Bash results") == 750)
        #expect(tokens(breakdown, ContextReader.replies) == 250)
    }

    @Test func aCompactionStartsTheBreakdownOver() throws {
        let breakdown = try #require(read([
            attachment("skill_listing", 4_000),
            reply("m1", read: 50_000),
            prompt(String(repeating: "p", count: 4_000)),
            reply("m2", read: 150_000),
            #"{"type":"system","subtype":"compact_boundary"}"#,
            #"{"type":"user","isCompactSummary":true,"message":{"content":"\#(String(repeating: "s", count: 8_000))"}}"#,
            reply("m3", read: 60_000),
        ]))
        #expect(breakdown.start == 60_000)
        #expect(breakdown.compacted)
        #expect(tokens(breakdown, ContextReader.summary) == 2_000)
        // The system prompt is what it was; the rest was kept from before.
        #expect(tokens(breakdown, ContextReader.base) == 49_000)
        #expect(tokens(breakdown, ContextReader.kept) == 9_000)
        #expect(tokens(breakdown, "Skills") == nil)
        #expect(tokens(breakdown, ContextReader.prompts) == nil)
    }

    @Test func compactionsAreCountedBeforeTheNextReply() {
        let boundary = #"{"type":"system","subtype":"compact_boundary"}"#
        var reader = ContextReader(path: "/nonexistent")
        func add(_ lines: String...) { reader.read(Data((lines.joined(separator: "\n") + "\n").utf8)) }
        add(reply("m1", read: 50_000))
        #expect(reader.compactions == 0)
        add(boundary)
        #expect(reader.compactions == 1)
        #expect(reader.breakdown == nil)
        add(reply("m2", read: 20_000), boundary)
        #expect(reader.compactions == 2)
    }

    @Test(arguments: ["startup", "clear", "resume", "compact"])
    func onlyAnotherSessionStartsTheCompactionsOver(source: String) throws {
        var roster = AgentRoster()
        func start(_ source: String) throws {
            let payload = Data(#"{"hook_event_name":"SessionStart","source":"\#(source)"}"#.utf8)
            roster.apply(try #require(AgentEvent(paneID: "p", payload: payload)))
        }
        try start("startup")
        roster.note(compactions: 2, paneID: "p")
        try start(source)
        #expect(roster["p"]?.compactions == (source == "compact" ? 2 : 0))
    }

    @Test func aLineSplitBetweenReadsIsReadWhole() throws {
        var reader = ContextReader(path: "/nonexistent")
        let lines = Data((prompt("go") + "\n" + reply("m1", read: 5_000) + "\n").utf8)
        reader.read(lines.prefix(30))
        #expect(reader.breakdown == nil)
        reader.read(lines.dropFirst(30))
        #expect(reader.breakdown?.start == 5_000)
    }

    @Test func subagentsAndUnrenderedAttachmentsAreLeftOut() {
        let sidechain = #"{"type":"assistant","isSidechain":true,"message":{"id":"s","usage":{"input_tokens":9000},"content":[]}}"#
        #expect(read([sidechain]) == nil)
    }

    @Test func aTranscriptIsReadAsItGrows() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("context-\(UUID()).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data((reply("m1", read: 5_000) + "\n").utf8).write(to: url)
        var reader = ContextReader(path: url.path)
        reader.read()
        #expect(reader.breakdown?.total == 5_000)
        let file = try FileHandle(forWritingTo: url)
        try file.seekToEnd()
        try file.write(contentsOf: Data((result("x", 400) + "\n" + reply("m2", read: 5_100) + "\n").utf8))
        try file.close()
        reader.read()
        #expect(reader.breakdown?.total == 5_100)
        #expect(reader.breakdown?.start == 5_000)
        #expect(tokens(reader.breakdown, "Tool results") == 100)
    }

    @Test func aClearDropsTheBreakdown() throws {
        var roster = AgentRoster()
        roster.apply(try #require(AgentEvent(paneID: "p", payload: Data(#"{"hook_event_name":"SessionStart"}"#.utf8))))
        roster.note(context: ContextBreakdown(parts: [], start: 1, total: 1), paneID: "p")
        roster.note(compactions: 1, paneID: "p")
        #expect(roster["p"]?.context != nil)
        roster.apply(try #require(AgentEvent(paneID: "p", payload: Data(#"{"hook_event_name":"SessionEnd","reason":"clear"}"#.utf8))))
        #expect(roster["p"]?.context == nil)
        #expect(roster["p"]?.compactions == 0)
    }
}
