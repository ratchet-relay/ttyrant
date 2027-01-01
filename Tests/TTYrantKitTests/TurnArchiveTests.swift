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

    /// Turns in memory, started part way through a second, take every
    /// saved turn of that second with them, and no other.
    @Test func turnsAreRemovedByTheSecondTheyBegan() throws {
        var saved = TurnArchive(
            sessionID: "s1", transcriptPath: nil,
            turns: [turn(1, "one", at: 100), turn(2, "two", at: 100), turn(3, "three", at: 200)])
        #expect(saved.removeTurns(started: [Date(timeIntervalSince1970: 100.6), Date(timeIntervalSince1970: 300)]) == 2)
        #expect(saved.turns.map(\.prompt) == ["three"])
        #expect(saved.removeTurns(started: []) == 0)
    }

    @Test func savesAndLoadsASessionsTurns() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let archive = TurnArchive(sessionID: "s1", transcriptPath: "/t.jsonl", turns: [turn(1, "one", at: 100), turn(2, "two", at: 200)])
        try archive.save(in: dir)
        let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("s1.json"))) as? [String: Any]
        #expect(raw?["version"] as? Int == 12)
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

    /// Version 1, as 0.2.1 wrote it (saved by the release/0.3.0 base, d7013a4):
    /// frozen, never to be edited.
    static let version1 = #"""
        {
          "sessionID" : "s1",
          "transcriptPath" : "/t.jsonl",
          "turns" : [
            {
              "end" : "finished",
              "ended" : "1970-01-01T00:01:50Z",
              "id" : 1,
              "looked" : false,
              "prompt" : "one",
              "reviewed" : true,
              "sessionID" : "s1",
              "snapshots" : [
                {
                  "after" : "t2",
                  "before" : "t1",
                  "files" : [
                    {
                      "added" : 1,
                      "path" : "a"
                    }
                  ],
                  "root" : "/r"
                }
              ],
              "started" : "1970-01-01T00:01:40Z",
              "toolCount" : 0,
              "tools" : [

              ],
              "touched" : [
                "/r"
              ],
              "worktrees" : [

              ]
            }
          ],
          "version" : 1
        }
        """#

    /// A version 1 file loads, is saved at the current version so an older build
    /// leaves the comments and reverted files alone, and its original is kept.
    @Test func aVersion1FileIsUpgraded() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(TurnArchive.format.currentVersion == 12)
        let url = dir.appendingPathComponent("s1.json")
        try Data(Self.version1.utf8).write(to: url)
        let saved = try #require(TurnArchive.load(sessionID: "s1", from: dir))
        #expect(saved.turns.count == 1)
        #expect(saved.turns[0].prompt == "one")
        #expect(saved.turns[0].reviewed)
        #expect(saved.turns[0].comments == nil)
        #expect(saved.turns[0].parts.first?.reverted == nil)
        #expect(saved.turns[0].parts.first?.files?.first?.path == "a")
        let object = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        #expect(object["version"] as? Int == 12)
        #expect(try Data(contentsOf: FileFormat.backupURL(of: url, version: 1)) == Data(Self.version1.utf8))
    }

    /// Version 4, in the shape builds before subagents were kept wrote it:
    /// frozen, never to be edited.
    static let version4 = #"""
        {"name":"Build","sessionID":"s1","transcriptPath":"/t.jsonl","turns":[{"end":"finished",\
        "ended":"1970-01-01T00:01:50Z","id":1,"looked":true,"prompt":"one","reviewed":false,"sessionID":"s1",\
        "snapshots":[],"started":"1970-01-01T00:01:40Z","toolCount":2,"tools":[\
        {"date":"1970-01-01T00:01:41Z","detail":"make","failed":true,"id":1,"isSubagent":false,"name":"Bash"},\
        {"date":"1970-01-01T00:01:42Z","detail":"x","failed":false,"id":2,"isSubagent":true,"name":"Grep"}],\
        "touched":[],"worktrees":[]}],"version":4}
        """#.replacingOccurrences(of: "\\\n", with: "")

    @Test func aVersion4FileIsUpgradedWithNoSubagents() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("s1.json")
        try Data(Self.version4.utf8).write(to: url)
        let saved = try #require(TurnArchive.load(sessionID: "s1", from: dir))
        let turn = try #require(saved.turns.first)
        #expect(turn.subagents.isEmpty)
        #expect(turn.promptID == nil)
        #expect(turn.tools.map(\.isSubagent) == [false, true])
        #expect(turn.tools.map(\.subagentID) == [nil, nil])
        #expect(turn.tools.map(\.failed) == [true, false])
        #expect(saved.name == "Build")
        #expect(try Data(contentsOf: FileFormat.backupURL(of: url, version: 4)) == Data(Self.version4.utf8))
    }

    /// Version 6, in the shape builds before pull requests could be hidden
    /// wrote it: frozen, never to be edited.
    static let version6 = #"""
        {"openedPullRequests":{"https://github.com/o/r/pull/1":true},"pullRequests":["https://github.com/o/r/pull/1"],\
        "sessionID":"s1","turns":[],"version":6}
        """#.replacingOccurrences(of: "\\\n", with: "")

    @Test func aVersion6FileIsUpgraded() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("s1.json")
        try Data(Self.version6.utf8).write(to: url)
        let saved = try #require(TurnArchive.load(sessionID: "s1", from: dir))
        #expect(saved.pullRequests == ["https://github.com/o/r/pull/1"])
        #expect(try Data(contentsOf: FileFormat.backupURL(of: url, version: 6)) == Data(Self.version6.utf8))
    }

    /// Version 7, in the shape builds before pull requests could be removed
    /// wrote it: frozen, never to be edited.
    static let version7 = #"""
        {"hiddenPullRequests":["https://github.com/o/r/pull/1"],"pullRequests":["https://github.com/o/r/pull/1"],\
        "sessionID":"s1","turns":[],"version":7}
        """#.replacingOccurrences(of: "\\\n", with: "")

    @Test func aVersion7FileIsUpgradedWithNothingRemoved() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("s1.json")
        try Data(Self.version7.utf8).write(to: url)
        let saved = try #require(TurnArchive.load(sessionID: "s1", from: dir))
        #expect(saved.pullRequests == ["https://github.com/o/r/pull/1"])
        #expect(saved.removedPullRequests == nil)
        #expect(try Data(contentsOf: FileFormat.backupURL(of: url, version: 7)) == Data(Self.version7.utf8))
    }

    /// Version 8, in the shape builds before tickets were kept wrote it:
    /// frozen, never to be edited.
    static let version8 = #"""
        {"pullRequests":["https://github.com/o/r/pull/1"],"removedPullRequests":["https://github.com/o/r/pull/1"],\
        "sessionID":"s1","turns":[],"version":8}
        """#.replacingOccurrences(of: "\\\n", with: "")

    @Test func aVersion8FileIsUpgradedWithNoTickets() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("s1.json")
        try Data(Self.version8.utf8).write(to: url)
        let saved = try #require(TurnArchive.load(sessionID: "s1", from: dir))
        #expect(saved.removedPullRequests == ["https://github.com/o/r/pull/1"])
        #expect(saved.tickets == nil && saved.ticketQuestions == nil)
        #expect(try Data(contentsOf: FileFormat.backupURL(of: url, version: 8)) == Data(Self.version8.utf8))
    }

    /// Version 9, in the shape builds before worktrees were kept wrote it:
    /// frozen, never to be edited.
    static let version9 = #"{"branches":["b"],"name":"n","sessionID":"s1","turns":[],"version":9}"#

    @Test func aVersion9FileIsUpgradedWithNoWorktrees() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("s1.json")
        try Data(Self.version9.utf8).write(to: url)
        let saved = try #require(TurnArchive.load(sessionID: "s1", from: dir))
        #expect(saved.branches == ["b"])
        #expect(saved.worktrees == nil)
        #expect(try Data(contentsOf: FileFormat.backupURL(of: url, version: 9)) == Data(Self.version9.utf8))
    }

    /// Version 10, as builds wrote it whose GitHub plugin had another id:
    /// frozen, never to be edited.
    static let version10 = #"{"name":"n","sessionID":"s1","ticketQuestions":[{"plugin":"github-issues","reason":"branch","text":"12"},{"plugin":"jira","reason":"branch","text":"A-1"}],"tickets":[{"isRemoved":false,"key":"o/r 12","plugin":"github-issues","progress":"toDo","reason":"branch","status":"Open","ticket":"o/r/12","title":"T","url":"https://github.com/o/r/issues/12"}],"turns":[],"version":10}"#

    @Test func aVersion10FileHasItsTicketsAtTheNewPluginId() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("s1.json")
        try Data(Self.version10.utf8).write(to: url)
        let saved = try #require(TurnArchive.load(sessionID: "s1", from: dir))
        #expect(saved.tickets?.map(\.plugin) == ["github"])
        #expect(saved.tickets?.first?.ticket == "o/r/12")
        #expect(saved.ticketQuestions?.map(\.plugin) == ["github", "jira"])
        #expect(try Data(contentsOf: FileFormat.backupURL(of: url, version: 10)) == Data(Self.version10.utf8))
    }

    /// Version 11, as builds wrote it before a part could hold `unsure`:
    /// frozen, never to be edited.
    static let version11 = #"{"sessionID":"s1","turns":[{"id":1,"prompt":"p","reviewed":false,"snapshots":[{"before":"b1","root":"/r"}],"started":"2026-12-30T10:00:00Z","subagents":[],"toolCount":0,"tools":[],"touched":["/r"],"worktrees":[],"looked":true}],"version":11}"#

    @Test func aVersion11FileIsUpgradedWithNoFileUnsure() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("s1.json")
        try Data(Self.version11.utf8).write(to: url)
        let saved = try #require(TurnArchive.load(sessionID: "s1", from: dir))
        #expect(saved.turns.first?.parts.first?.before == "b1")
        #expect(saved.turns.first?.parts.first?.unsure == nil)
        #expect(try Data(contentsOf: FileFormat.backupURL(of: url, version: 11)) == Data(Self.version11.utf8))
    }

    @Test func theLatestWorktreeStaysLastWhenMerged() {
        var saved = TurnArchive(sessionID: "s1", transcriptPath: nil, turns: [], worktrees: ["/a", "/b"])
        var details = Agent.SessionDetails()
        saved.merge(details: details, pullRequests: [], transcriptPath: nil)
        #expect(saved.worktrees == ["/a", "/b"])
        details.worktrees = ["/c", "/a"]
        saved.merge(details: details, pullRequests: [], transcriptPath: nil)
        #expect(saved.worktrees == ["/b", "/c", "/a"])
    }

    @Test func aRemovedPullRequestStaysRemovedAtItsNewURL() {
        var saved = TurnArchive(
            sessionID: "s1", transcriptPath: nil, turns: [], pullRequests: ["old", "new"], removedPullRequests: ["old"])
        saved.follow(movedPullRequests: ["old": "new"])
        #expect(saved.pullRequests == ["new"])
        #expect(saved.removedPullRequests == ["new"])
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

    /// A resumed session's pull requests come back with its turns, those it
    /// found since after them; another session's stay where they are saved.
    @Test func aSessionsPullRequestsAreSavedAndComeBack() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let pr = "https://github.com/o/r/pull/7"
        try TurnArchive(sessionID: "s1", transcriptPath: nil, turns: [turn(1, "one", at: 100)], pullRequests: [pr]).save(in: dir)
        let saved = try #require(TurnArchive.load(sessionID: "s1", from: dir))
        #expect(saved.pullRequests == [pr])
        // Files saved before pull requests were kept still load.
        try TurnArchive(sessionID: "s2", transcriptPath: nil, turns: [turn(1, "one", session: "s2", at: 100)]).save(in: dir)
        #expect(try #require(TurnArchive.load(sessionID: "s2", from: dir)).pullRequests == nil)

        var roster = AgentRoster()
        func event(_ json: String) throws -> AgentEvent { try #require(AgentEvent(paneID: "p", payload: Data(json.utf8))) }
        roster.apply(try event(#"{"hook_event_name":"SessionStart","source":"resume","session_id":"s1"}"#))
        roster.note(pullRequests: ["https://github.com/o/r/pull/9", pr], paneID: "p")
        roster.restore(saved, paneID: "p")
        #expect(roster["p"]?.pullRequests == [pr, "https://github.com/o/r/pull/9"])
        roster.restore(
            TurnArchive(sessionID: "s0", transcriptPath: nil, turns: [], pullRequests: ["https://github.com/o/r/pull/1"]), paneID: "p")
        #expect(roster["p"]?.pullRequests == [pr, "https://github.com/o/r/pull/9"])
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
