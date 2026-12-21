import Foundation
import Testing
@testable import TTYrantKit

@Suite struct TurnArchiveTests {
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ttyrant-turns-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func turn(_ id: Int, _ prompt: String, session: String = "s1", at seconds: TimeInterval) -> Agent.Turn {
        var turn = Agent.Turn(id: id, prompt: prompt, sessionID: session, started: Date(timeIntervalSince1970: seconds))
        turn.ended = turn.started.addingTimeInterval(10)
        turn.end = .finished
        var part = Agent.Turn.Part(root: "/r", before: "t1")
        part.after = "t2"
        part.files = [GitSnapshot.File(path: "a", added: 1, deleted: nil)]
        turn.snapshots = [part]
        turn.touched = ["/r"]
        turn.reviewed = id == 1
        return turn
    }

    /// The file keeps whole seconds: a turn in memory, started part way
    /// through one, is found in it all the same.
    @Test func aTurnInMemoryIsFoundAmongTheSavedOnes() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        try TurnArchive(sessionID: "s1", transcriptPath: nil, turns: [turn(1, "one", at: 100.75), turn(2, "two", at: 200.25)])
            .save(in: dir)
        let saved = try #require(TurnArchive.load(sessionID: "s1", from: dir))
        #expect(saved.turns.first?.started != Date(timeIntervalSince1970: 100.75))
        #expect(saved.index(ofTurnStarted: Date(timeIntervalSince1970: 100.75)) == 0)
        #expect(saved.index(ofTurnStarted: Date(timeIntervalSince1970: 200.25)) == 1)
        #expect(saved.index(ofTurnStarted: Date(timeIntervalSince1970: 300)) == nil)
    }

    @Test func savesAndLoadsASessionsTurns() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let archive = TurnArchive(sessionID: "s1", transcriptPath: "/t.jsonl", turns: [turn(1, "one", at: 100), turn(2, "two", at: 200)])
        try archive.save(in: dir)
        let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("s1.json"))) as? [String: Any]
        #expect(raw?["version"] as? Int == 1)
        #expect(TurnArchive.load(sessionID: "s1", from: dir) == archive)
        #expect(TurnArchive.load(sessionID: "s2", from: dir) == nil)
        // No turns left: no file.
        try TurnArchive(sessionID: "s1", transcriptPath: nil, turns: []).save(in: dir)
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("s1.json").path))
    }

    @Test func onlyASafeSessionIdNamesAFile() {
        #expect(TurnArchive.url(for: "0b1c-AF_9") != nil)
        #expect(TurnArchive.url(for: "../escape") == nil)
        #expect(TurnArchive.url(for: "") == nil)
    }

    @Test func aFileANewerBuildWroteIsLeftAlone() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("s1.json")
        let newer = Data(#"{"version":99,"sessionID":"s1","turns":[]}"#.utf8)
        try newer.write(to: url)
        try TurnArchive(sessionID: "s1", transcriptPath: nil, turns: [turn(1, "one", at: 1)]).save(in: dir)
        #expect(try Data(contentsOf: url) == newer)
        #expect(TurnArchive.load(sessionID: "s1", from: dir) == nil)
    }

    @Test func theSweepFollowsClaudesTranscriptsAndAnAgeLimit() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let transcript = dir.appendingPathComponent("kept.jsonl")
        try Data().write(to: transcript)
        try TurnArchive(sessionID: "kept", transcriptPath: transcript.path, turns: [turn(1, "a", at: 1)]).save(in: dir)
        try TurnArchive(sessionID: "gone", transcriptPath: dir.appendingPathComponent("gone.jsonl").path, turns: [turn(1, "a", at: 1)])
            .save(in: dir)
        try TurnArchive(sessionID: "unknown", transcriptPath: nil, turns: [turn(1, "a", at: 1)]).save(in: dir)
        try TurnArchive(sessionID: "old", transcriptPath: transcript.path, turns: [turn(1, "a", at: 1)]).save(in: dir)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-TurnArchive.maxAge - 60)],
            ofItemAtPath: dir.appendingPathComponent("old.json").path)

        #expect(Set(TurnArchive.sweep(in: dir)) == ["gone.json", "old.json"])
        let left = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".json") }
        #expect(Set(left) == ["kept.json", "unknown.json"])
    }

    @Test func restoredTurnsGoFirstKeepTheirNumbersAndEndIfTheyRan() throws {
        var roster = AgentRoster()
        func event(_ json: String) throws -> AgentEvent { try #require(AgentEvent(paneID: "p", payload: Data(json.utf8))) }
        roster.apply(try event(#"{"hook_event_name":"SessionStart","source":"resume","session_id":"s1","transcript_path":"/t"}"#))
        var running = turn(3, "three", at: 300)
        running.ended = nil
        running.end = nil
        let saved = TurnArchive(sessionID: "s1", transcriptPath: "/t", turns: [turn(1, "one", at: 100), turn(2, "two", at: 200), running])
        roster.restore(saved, paneID: "p")
        // Restoring twice adds nothing.
        roster.restore(saved, paneID: "p")
        var agent = try #require(roster["p"])
        #expect(agent.turns.map(\.prompt) == ["one", "two", "three"])
        #expect(agent.turns.map(\.id) == [1, 2, 3])
        #expect(agent.turns.map(\.reviewed) == [true, false, false])
        #expect(agent.turns.last?.end == .interrupted)
        #expect(agent.roots == ["/r"])

        // The next prompt takes the next number.
        roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","prompt":"four","session_id":"s1"}"#))
        agent = try #require(roster["p"])
        #expect(agent.turns.last?.id == 4)

        // Another session's turn numbered like one of these gets a new number.
        roster.restore(TurnArchive(sessionID: "s0", transcriptPath: nil, turns: [turn(2, "zero", session: "s0", at: 50)]), paneID: "p")
        agent = try #require(roster["p"])
        #expect(agent.turns.first?.prompt == "zero")
        #expect(agent.turns.first?.id == 5)
        #expect(Set(agent.turns.map(\.id)).count == agent.turns.count)
    }
}
