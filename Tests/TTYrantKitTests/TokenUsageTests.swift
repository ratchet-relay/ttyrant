import Foundation
import Testing

@testable import TTYrantKit

@Suite struct TokenUsageTests {
    private func reply(
        _ id: String, _ model: String = "claude-opus-5-5", input: Int = 1, output: Int = 10,
        cacheRead: Int = 100, cacheWrite: Int = 1000, sidechain: Bool = false
    ) -> String {
        #"{"type":"assistant","isSidechain":\#(sidechain),"message":{"id":"\#(id)","model":"\#(model)","usage":{"input_tokens":\#(input),"output_tokens":\#(output),"cache_read_input_tokens":\#(cacheRead),"cache_creation_input_tokens":\#(cacheWrite)}}}"#
    }

    private func read(_ lines: [String]) -> TranscriptTokens? {
        var reader = TokenReader(path: "/nonexistent")
        reader.read(Data((lines.joined(separator: "\n") + "\n").utf8))
        return reader.tokens
    }

    @Test func aMessageIsCountedOnceHoweverManyRecordsItHas() throws {
        let tokens = try #require(read([
            reply("m1"),
            reply("m1"),
            #"{"type":"user","message":{"content":"go"}}"#,
            reply("m2", input: 2, output: 20, cacheRead: 5000, cacheWrite: 0),
            reply("m1"),
        ]))
        #expect(tokens.replies.map(\.id) == ["m1", "m2"])
        #expect(tokens.total == TokenUsage(input: 3, output: 30, cacheRead: 5100, cacheWrite: 1000))
        #expect(tokens.largestContext == 5002)
    }

    @Test func recordsOfAMessageThatDifferGiveItsLargestCounts() throws {
        let tokens = try #require(read([
            reply("m1", output: 3),
            reply("m1", output: 40),
            reply("m1", input: 0, output: 0, cacheRead: 0, cacheWrite: 0),
        ]))
        #expect(tokens.total == TokenUsage(input: 1, output: 40, cacheRead: 100, cacheWrite: 1000))
    }

    @Test func totalsAreSplitByModel() throws {
        let tokens = try #require(read([
            reply("m1"), reply("m2", "claude-haiku-5-5", output: 7), reply("m3"),
        ]))
        #expect(tokens.byModel == [
            "claude-opus-5-5": TokenUsage(input: 2, output: 20, cacheRead: 200, cacheWrite: 2000),
            "claude-haiku-5-5": TokenUsage(input: 1, output: 7, cacheRead: 100, cacheWrite: 1000),
        ])
    }

    @Test func aSubagentsTranscriptIsReadAndItsRepliesInASessionsAreNot() {
        #expect(read([reply("m1", sidechain: true), reply("m2", sidechain: true)])?.replies.count == 2)
        #expect(read([reply("m1"), reply("m2", sidechain: true)])?.replies.map(\.id) == ["m1"])
    }

    @Test func whatCannotBeReadIsSkipped() {
        let bad = [
            #"{"type":"assistant","message":{"id":"cut o"#,
            #"{"type":"assistant","message":{"id":"a"}}"#,
            #"{"type":"assistant","message":{"id":"b","usage":{"input_tokens":5}}}"#,
            reply("c", output: -1),
            reply("d").replacingOccurrences(of: #""output_tokens":10"#, with: #""output_tokens":"10""#),
            reply("e").replacingOccurrences(of: #""id":"e","#, with: ""),
            reply("f", "<synthetic>", input: 0, output: 0, cacheRead: 0, cacheWrite: 0),
        ]
        #expect(read(bad) == nil)
        #expect(read(bad + [reply("m1")])?.replies.map(\.id) == ["m1"])
        var missing = TokenReader(path: "/nonexistent/transcript.jsonl")
        missing.read()
        #expect(missing.tokens == nil)
    }

    @Test func aTranscriptIsReadAsItGrowsAndAgainWhenWrittenOver() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        let second = reply("m2") + "\n"
        try Data((reply("m1") + "\n" + second.prefix(50)).utf8).write(to: url)
        var reader = TokenReader(path: url.path)
        reader.read()
        #expect(reader.tokens?.replies.map(\.id) == ["m1"])

        let file = try FileHandle(forWritingTo: url)
        try file.seekToEnd()
        try file.write(contentsOf: Data((second.dropFirst(50) + reply("m1") + "\n").utf8))
        try file.close()
        reader.read()
        reader.read()
        #expect(reader.tokens?.replies.map(\.id) == ["m1", "m2"])
        #expect(reader.tokens?.total.output == 20)

        try Data((reply("m3") + "\n").utf8).write(to: url)
        reader.read()
        #expect(reader.tokens?.replies.map(\.id) == ["m3"])
    }
}
