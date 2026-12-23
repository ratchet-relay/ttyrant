import Foundation
import Testing

@testable import TTYrantKit

@Suite struct UsageIndexTests {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("usage-\(UUID().uuidString)")
    private var file: URL { folder.appendingPathComponent("usage.json") }
    private var projects: URL { folder.appendingPathComponent("projects") }
    private let model = "claude-opus-5-5"

    private func recorder() -> UsageRecorder { UsageRecorder(file: file, transcripts: projects) }

    private func reply(
        _ id: String, at time: String = "2026-12-10T12:00:00.000Z", output: Int = 10, model: String = "claude-opus-5-5",
        sidechain: Bool = false
    ) -> String {
        #"{"type":"assistant","cwd":"/work/app","isSidechain":\#(sidechain),"timestamp":"\#(time)","message":{"id":"\#(id)","model":"\#(model)","usage":{"input_tokens":1,"output_tokens":\#(output),"cache_read_input_tokens":100,"cache_creation_input_tokens":1000}}}"# + "\n"
    }

    @discardableResult
    private func write(_ text: String, to name: String, adding: Bool = false) throws -> URL {
        let url = projects.appendingPathComponent("-work-app/\(name)")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if adding, let handle = try? FileHandle(forWritingTo: url) {
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(text.utf8))
            try handle.close()
        } else {
            try Data(text.utf8).write(to: url)
        }
        return url
    }

    private func output(_ index: UsageIndex, _ session: String) -> Int {
        index.days.values.compactMap { $0[session] }.flatMap(\.tokens.values).reduce(0) { $0 + $1.total.output }
    }

    @Test func tokensAreKeptByDaySessionAndModelWithTheSubagentsShare() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try write(
            reply("m1") + reply("m1") + reply("m2", at: "2026-12-12T12:00:00.000Z", model: "claude-haiku-5-5"), to: "s.jsonl")
        try write(reply("a1", output: 7, sidechain: true), to: "s/subagents/agent-a.jsonl")
        try write(reply("b1", output: 5, sidechain: true), to: "s/subagents/workflows/wf_1/agent-b.jsonl")
        try write(reply("x"), to: "s/subagents/workflows/wf_1/journal.jsonl")
        let recorder = recorder()
        recorder.refresh()
        let index = recorder.current()
        #expect(index.projects == ["s": "/work/app"])
        #expect(index.days.count == 2)
        let tokens = try #require(index.days["2026-12-10"]?["s"]?.tokens[model])
        #expect(tokens.total == TokenUsage(input: 3, output: 22, cacheRead: 300, cacheWrite: 3000))
        #expect(tokens.subagents == TokenUsage(input: 2, output: 12, cacheRead: 200, cacheWrite: 2000))
        #expect(index.days["2026-12-12"]?["s"]?.tokens.keys.sorted() == ["claude-haiku-5-5"])
    }

    @Test func readingGoesOnFromWhereItStoppedAcrossRuns() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let second = reply("m2", output: 20)
        try write(reply("m1") + second.prefix(40), to: "s.jsonl")
        recorder().refresh()
        #expect(output(recorder().current(), "s") == 10)
        // The rest of a line, and more of a reply already counted.
        try write(String(second.dropFirst(40)) + reply("m2", output: 25), to: "s.jsonl", adding: true)
        recorder().refresh()
        recorder().refresh()
        #expect(output(recorder().current(), "s") == 35)
        try write(reply("m2", output: 30), to: "s.jsonl", adding: true)
        recorder().refresh()
        #expect(output(recorder().current(), "s") == 40)
    }

    @Test func theNumbersOutlastTheTranscript() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = try write(reply("m1"), to: "s.jsonl")
        recorder().refresh()
        try FileManager.default.removeItem(at: url)
        recorder().refresh()
        #expect(output(recorder().current(), "s") == 10)
    }

    @Test func aTranscriptWrittenOverIsNotCountedAgain() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try write(reply("m1") + reply("m2", at: "2026-12-10T12:01:00.000Z"), to: "s.jsonl")
        recorder().refresh()
        try write(reply("m1"), to: "s.jsonl")
        recorder().refresh()
        #expect(output(recorder().current(), "s") == 20)
        try write(reply("m3", at: "2026-12-10T12:02:00.000Z", output: 3), to: "s.jsonl", adding: true)
        recorder().refresh()
        #expect(output(recorder().current(), "s") == 23)
    }

    @Test func whatAForkCopiedIsCountedOnce() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try write(reply("m1") + reply("m2"), to: "a.jsonl")
        recorder().refresh()
        try write(reply("m1") + reply("m2") + reply("f1", output: 4), to: "b.jsonl")
        // A subagent forked from the session starts with the reply that started it.
        try write(reply("m2", sidechain: true) + reply("g1", output: 6, sidechain: true), to: "a/subagents/agent-g.jsonl")
        recorder().refresh()
        try write(reply("m3", output: 5), to: "a.jsonl", adding: true)
        try write(reply("f2", output: 2), to: "b.jsonl", adding: true)
        recorder().refresh()
        let index = recorder().current()
        #expect(output(index, "a") == 31)
        #expect(output(index, "b") == 6)
    }

    @Test func aNewerFileIsLeftAloneAndADamagedOneIsKept() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try write(reply("m1"), to: "s.jsonl")
        let newer = Data(#"{"version": 99, "days": {}}"#.utf8)
        try newer.write(to: file)
        let first = recorder()
        first.add(SessionTime(), session: "s", directory: nil, at: Date())
        first.refresh()
        first.save()
        #expect(try Data(contentsOf: file) == newer)

        try Data("{oops".utf8).write(to: file)
        recorder().refresh()
        #expect(output(recorder().current(), "s") == 10)
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        #expect(names.contains { $0.hasPrefix("usage.json.damaged-") })
    }

    /// The file as version 1 has it. Frozen: a later version must still read it.
    @Test func versionOneReads() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let usage = #"{"input":1,"output":2,"cacheRead":3,"cacheWrite":4}"#
        try Data(
            #"""
            {"version":1,"projects":{"s":"/work/app"},
             "days":{"2026-12-10":{"s":{
               "tokens":{"claude-opus-5-5":{"total":\#(usage),"subagents":\#(usage)}},
               "time":{"working":60,"blocked":5,"done":7.5,"turns":2,"approvals":1,"compactions":1}}}},
             "files":{"/t/s.jsonl":{"offset":9,"first":"m1","last":"2026-12-10T12:00:00.000Z","recent":[
               {"id":"m1","day":"2026-12-10","model":"claude-opus-5-5","usage":\#(usage)}]}}}
            """#.utf8
        ).write(to: file)
        let index = recorder().current()
        let entry = try #require(index.days["2026-12-10"]?["s"])
        #expect(entry.tokens["claude-opus-5-5"]?.total == TokenUsage(input: 1, output: 2, cacheRead: 3, cacheWrite: 4))
        #expect(entry.time?.done == 7.5)
        #expect(entry.time?.turns == 2)
        #expect(index.files["/t/s.jsonl"]?.offset == 9)
    }

    @Test func timesNotedBeforeTheFileIsReadAreAddedToIt() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        var time = SessionTime()
        time.turns = 1
        let now = Date()
        for _ in 0..<2 {
            let recorder = recorder()
            recorder.add(time, session: "s", directory: "/work", at: now)
            recorder.save()
        }
        let index = recorder().current()
        #expect(index.days[UsageIndex.day(now)]?["s"]?.time?.turns == 2)
        #expect(index.projects["s"] == "/work")
    }

    @Test func aSpanIsSplitAtMidnight() throws {
        let zone = try #require(TimeZone(identifier: "UTC"))
        var index = UsageIndex()
        let ended = try Date("2026-12-11T00:10:00Z", strategy: .iso8601)
        index.add(.init(session: "s", directory: nil, kind: .working, ended: ended, seconds: 1800), in: zone)
        #expect(abs((index.days["2026-12-10"]?["s"]?.time?.working ?? 0) - 1200) < 0.01)
        #expect(abs((index.days["2026-12-11"]?["s"]?.time?.working ?? 0) - 600) < 0.01)
        #expect(index.days.count == 2)
    }
}

@Suite struct SessionClockTests {
    private func event(_ name: String, _ body: (inout AgentEvent) -> Void = { _ in }) -> AgentEvent {
        var event = AgentEvent(paneID: "p", name: name)
        event.sessionID = "s"
        body(&event)
        return event
    }

    @Test func timeGoesToWhatTheSessionWasDoing() {
        var roster = AgentRoster()
        var clock = SessionClock()
        func step(_ event: AgentEvent, _ uptime: TimeInterval) -> [SessionClock.Span] {
            roster.apply(event)
            return clock.read(roster.agents, uptime: uptime)
        }
        #expect(step(event("SessionStart") { $0.reason = "startup" }, 0).isEmpty)
        #expect(step(event("UserPromptSubmit") { $0.prompt = "go" }, 10).isEmpty)
        // A compaction in the middle of a turn is still work.
        #expect(step(event("SessionStart") { $0.reason = "compact" }, 15).isEmpty)
        let worked = step(event("PermissionRequest") { $0.toolName = "Bash"; $0.requestID = "r" }, 30)
        #expect(worked.map(\.kind) == [.working])
        #expect(worked.map(\.seconds) == [20])
        #expect(step(event("PostToolUse") { $0.toolName = "Bash" }, 35).map(\.kind) == [.blocked])
        #expect(step(event("Stop"), 40).map(\.seconds) == [5])
        let settled = clock.read(roster.agents, settling: true, uptime: 50)
        #expect(settled.map(\.kind) == [.done])
        #expect(settled.map(\.seconds) == [10])
        roster.remove(paneID: "p")
        #expect(clock.read(roster.agents, uptime: 53).map(\.seconds) == [3])
        #expect(clock.read(roster.agents, settling: true, uptime: 60).isEmpty)
    }

    @Test func turnsApprovalsAndCompactionsAreCounted() {
        #expect(SessionTime(counting: event("UserPromptSubmit"))?.turns == 1)
        #expect(SessionTime(counting: event("PermissionRequest") { $0.toolName = "Bash" })?.approvals == 1)
        #expect(SessionTime(counting: event("PermissionRequest") { $0.toolName = Agent.questionTool }) == nil)
        #expect(SessionTime(counting: event("SessionStart") { $0.reason = "compact" })?.compactions == 1)
        #expect(SessionTime(counting: event("SessionStart") { $0.reason = "startup" }) == nil)
    }
}
