import Foundation
import Testing

@testable import TTYrantKit

@Suite struct SubagentActivityTests {
    private func asked(_ text: String, meta: Bool = false) -> String {
        #"{"type":"user","isSidechain":true,"isMeta":\#(meta),"message":{"role":"user","content":"\#(text)"}}"#
    }

    private func said(_ id: String, _ block: String, at time: String = "2026-12-22T23:09:57.701Z") -> String {
        #"{"type":"assistant","isSidechain":true,"timestamp":"\#(time)","message":{"id":"\#(id)","model":"claude-haiku-5-5","content":[\#(block)],"usage":{"input_tokens":2,"output_tokens":10,"cache_read_input_tokens":100,"cache_creation_input_tokens":1000}}}"#
    }

    private func text(_ text: String) -> String { #"{"type":"text","text":"\#(text)"}"# }

    private func call(_ id: String, _ name: String, _ input: String) -> String {
        #"{"type":"tool_use","id":"\#(id)","name":"\#(name)","input":\#(input)}"#
    }

    private func result(_ id: String, failed: Bool = false) -> String {
        #"{"type":"user","isSidechain":true,"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"\#(id)","is_error":\#(failed),"content":"out"}]}}"#
    }

    private func read(_ lines: [String]) -> SubagentActivity? {
        var reader = SubagentReader(path: "/nonexistent")
        reader.read(Data((lines.joined(separator: "\n") + "\n").utf8))
        return reader.activity
    }

    @Test func thePromptTheCallsInOrderAndTheReportAreRead() throws {
        let activity = try #require(read([
            asked("Find the parser"),
            asked("You are in a worktree", meta: true),
            said("m1", text("Looking.")),
            said("m1", call("t1", "Grep", #"{"pattern":"parse"}"#)),
            said("m1", call("t2", "Read", #"{"file_path":"/a.swift"}"#), at: "2026-12-22T23:10:01.000Z"),
            result("t1"),
            result("t2", failed: true),
            said("m2", text("It is in a.swift.")),
        ]))
        #expect(activity.prompt == "Find the parser")
        #expect(activity.calls.map(\.line) == ["Grep: parse", "Read: /a.swift"])
        #expect(activity.calls.map(\.failed) == [false, true])
        #expect(activity.calls[1].date == Date(timeIntervalSince1970: 1_797_981_001))
        #expect(activity.report == "It is in a.swift.")
        // Two messages, however many records they came in.
        #expect(activity.tokens?.replies.count == 2)
        #expect(activity.tokens?.total.output == 20)
        #expect(activity.tokens?.largestContext == 1102)
    }

    @Test func whatItSaysBeforeACallIsNotItsReport() throws {
        let activity = try #require(read([
            asked("Go"),
            said("m1", text("Let me look.")),
            said("m1", call("t1", "Bash", #"{"command":"ls"}"#)),
        ]))
        #expect(activity.report == nil)
        #expect(activity.calls.count == 1)
    }

    @Test func aReportHandedBackThroughAToolIsTheReportAndNotACall() throws {
        let handed = try #require(read([
            asked("Go"),
            said("m1", call("t1", "WebFetch", #"{"url":"https://example.com"}"#)),
            result("t1"),
            said("m2", call("t2", "SubagentHandback", #"{"message":"The page says hello."}"#)),
            result("t2"),
        ]))
        #expect(handed.report == "The page says hello.")
        #expect(handed.calls.map(\.name) == ["WebFetch"])

        let structured = try #require(read([
            asked("Go"),
            said("m1", call("t1", "StructuredOutput", #"{"verdict":"ok"}"#)),
        ]))
        #expect(structured.report == "```json\n{\n  \"verdict\" : \"ok\"\n}\n```")
        #expect(structured.calls.isEmpty)
    }

    @Test func whatClaudeCodeToldItIsThePromptOnlyWhenNothingElseIs() throws {
        #expect(read([asked("The skill's text", meta: true), asked("Go")])?.prompt == "Go")
        #expect(read([asked("The skill's text", meta: true)])?.prompt == "The skill's text")
        // A fork's prompt comes with the result of the call that started it.
        let fork = #"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t0","content":"ok"},{"type":"text","text":"Annotate it"}]}}"#
        #expect(read([fork])?.prompt == "Annotate it")
    }

    @Test func aCallKeepsTheWholeOfWhatItWasCalledWithToCopy() throws {
        let activity = try #require(read([
            said("m1", call("t1", "Bash", #"{"command":"cd /tmp\nls -la","description":"List"}"#)),
            said("m1", call("t2", "TaskList", "{}")),
            said("m1", call("t3", "Odd", #"{"limit":3}"#)),
        ]))
        #expect(activity.calls[0].detail == "cd /tmp")
        #expect(activity.calls[0].input == "cd /tmp\nls -la")
        #expect(activity.calls[1].input == nil)
        #expect(activity.calls[2].detail == nil)
        #expect(activity.calls[2].input == "{\n  \"limit\" : 3\n}")
    }

    @Test func findLooksForThePhraseAsTypedWhateverTheCase() {
        let query = SearchQuery(phrase: "Tool call")
        #expect(query.ranges(in: "3 tool calls, one tool, one call").count == 1)
        #expect(query.ranges(in: "tool, call").isEmpty)
        #expect(SearchQuery(phrase: "").isEmpty)
    }

    @Test func aCallRepeatedInTheTranscriptIsListedOnce() throws {
        let activity = try #require(read([
            said("m1", call("t1", "Bash", #"{"command":"ls"}"#)),
            said("m1", call("t1", "Bash", #"{"command":"ls"}"#)),
        ]))
        #expect(activity.calls.count == 1)
        #expect(activity.prompt == nil)
    }

    @Test func recordsThatCannotBeReadAreSkippedAndNothingGivesNothing() throws {
        #expect(read(["not json", #"{"type":"user"}"#, #"{"type":"assistant","message":{"content":"text"}}"#]) == nil)
        let activity = try #require(read(["{\"type\":\"user\",", asked("Go"), #"{"type":"api-request-blob","message":{"role":"user","content":"Not it"}}"#]))
        #expect(activity == SubagentActivity(prompt: "Go"))
    }

    @Test func aTranscriptIsReadAsItGrowsAndAgainWhenWrittenOver() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("agent-a.jsonl")
        func write(_ lines: [String]) throws {
            try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: file)
        }

        var reader = SubagentReader(path: file.path)
        reader.read()
        #expect(reader.activity == nil)

        let first = [asked("Go"), said("m1", call("t1", "Bash", #"{"command":"ls"}"#))]
        try write(first)
        reader.read()
        #expect(reader.activity?.calls.count == 1)

        try write(first + [result("t1"), said("m2", text("Done."))])
        reader.read()
        #expect(reader.activity?.calls.count == 1)
        #expect(reader.activity?.report == "Done.")
        #expect(reader.activity?.tokens?.replies.count == 2)

        try write([asked("Other")])
        reader.read()
        #expect(reader.activity == SubagentActivity(prompt: "Other"))
    }

    @Test func aSubagentsTranscriptIsFoundBesideItsFile() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let subagents = folder.appendingPathComponent("session/subagents")
        let run = subagents.appendingPathComponent("workflows/run1")
        try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data().write(to: subagents.appendingPathComponent("agent-a.jsonl"))
        try Data().write(to: run.appendingPathComponent("agent-b.jsonl"))
        let transcript = folder.appendingPathComponent("session.jsonl").path

        #expect(SubagentFile.transcript(subagent: "a", transcript: transcript) == subagents.appendingPathComponent("agent-a.jsonl").path)
        // Listing a folder names it by its real path, which need not be the one asked with.
        #expect(SubagentFile.transcript(subagent: "b", transcript: transcript)?.hasSuffix("/session/subagents/workflows/run1/agent-b.jsonl") == true)
        #expect(SubagentFile.transcript(subagent: "c", transcript: transcript) == nil)
        #expect(SubagentFile.transcript(subagent: "../agent-a", transcript: transcript) == nil)
    }
}
