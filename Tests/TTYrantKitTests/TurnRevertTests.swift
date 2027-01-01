import Foundation
import Testing
@testable import TTYrantKit

@Suite struct TurnRevertTests {
    private func repository() throws -> String {
        let repo = FileManager.default.temporaryDirectory
            .appendingPathComponent("ttyrant-revert-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try #require(Git.run(["init", "--quiet"], in: repo.path) != nil)
        for setting in [["user.name", "T"], ["user.email", "t@example.com"], ["commit.gpgsign", "false"]] {
            try #require(Git.run(["config"] + setting, in: repo.path) != nil)
        }
        return repo.path
    }

    private func write(_ text: String, _ name: String, in root: String) throws {
        let url = URL(fileURLWithPath: root).appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func read(_ name: String, in root: String) -> String? {
        (try? Data(contentsOf: URL(fileURLWithPath: root).appendingPathComponent(name))).map { String(decoding: $0, as: UTF8.self) }
    }

    private func exists(_ name: String, in root: String) -> Bool {
        FileManager.default.fileExists(atPath: (root as NSString).appendingPathComponent(name))
    }

    /// A turn's part: the tree before, what `work` does, the tree after.
    private func turn(in root: String, _ work: () throws -> Void) throws -> Agent.Turn.Part {
        var part = Agent.Turn.Part(root: root, before: try #require(GitSnapshot.take(in: root)))
        try work()
        let after = try #require(GitSnapshot.take(in: root))
        part.after = after
        let files = try #require(GitSnapshot.changes(from: part.before, to: after, in: root))
        part.files = files
        return part
    }

    private func later(_ name: String, _ part: Agent.Turn.Part, started: Date) -> TurnRevert.Later {
        var turn = Agent.Turn(id: 2, prompt: "", started: started)
        turn.ended = started
        turn.snapshots = [part]
        turn.touched = [part.root]
        return TurnRevert.Later(name: name, turn: turn)
    }

    @Test func revertingPutsEditsCreationsAndDeletionsBackAndPuttingBackUndoesItWithoutTouchingTheIndex() throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try write("one\n", "edited.txt", in: root)
        try write("gone\n", "deleted.txt", in: root)
        try #require(Git.run(["add", "."], in: root) != nil)
        try #require(Git.run(["commit", "--quiet", "-m", "start"], in: root) != nil)
        try #require(Git.run(["add", "edited.txt"], in: root) != nil)
        let index = Git.run(["ls-files", "--stage"], in: root)

        let part = try turn(in: root) {
            try write("one\ntwo\n", "edited.txt", in: root)
            try write("new\n", "new/deep/made.txt", in: root)
            try FileManager.default.removeItem(atPath: (root as NSString).appendingPathComponent("deleted.txt"))
        }
        let paths = part.files?.map(\.path).sorted()
        #expect(paths == ["deleted.txt", "edited.txt", "new/deep/made.txt"])
        #expect(TurnRevert.states(of: part, running: false, later: []).values.allSatisfy { $0 == .ready })
        #expect(TurnRevert.states(of: part, running: true, later: []).values.allSatisfy { $0 == .locked(.running) })

        var reverted = part
        let undone = try #require(TurnRevert.revert(paths ?? [], in: part, later: []))
        reverted.reverted = undone
        #expect(reverted.reverted?.sorted() == paths)
        #expect(read("edited.txt", in: root) == "one\n")
        #expect(read("deleted.txt", in: root) == "gone\n")
        #expect(!exists("new/deep/made.txt", in: root))
        // The folders the turn made went with the file.
        #expect(!exists("new", in: root))
        #expect(Git.run(["ls-files", "--stage"], in: root) == index)
        #expect(TurnRevert.states(of: reverted, running: false, later: []).values.allSatisfy { $0 == .reverted(nil) })

        let back = try #require(TurnRevert.putBack(["edited.txt", "new/deep/made.txt"], in: reverted, later: []))
        #expect(back == ["deleted.txt"])
        #expect(read("edited.txt", in: root) == "one\ntwo\n")
        #expect(read("new/deep/made.txt", in: root) == "new\n")
        #expect(read("deleted.txt", in: root) == "gone\n")
        #expect(Git.run(["ls-files", "--stage"], in: root) == index)
    }

    /// A turn that comes to a repository partway through, with work in it
    /// that is not committed, some of it changed again since the turn began.
    @Test func workFromBeforeTheTurnIsInTheSnapshotOfARepositoryItComesToLater() throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(atPath: root) }
        for name in ["notes.md", "gone/old.txt", "both.txt", "removed.txt", "clean.txt"] { try write("start\n", name, in: root) }
        try #require(Git.run(["add", "."], in: root) != nil)
        try #require(Git.run(["commit", "--quiet", "-m", "start"], in: root) != nil)
        try write("mine\n", "notes.md", in: root)
        try write("mine\n", "todo.txt", in: root)
        try write("mine\n", "both.txt", in: root)
        try FileManager.default.removeItem(atPath: (root as NSString).appendingPathComponent("gone/old.txt"))
        let index = Git.run(["ls-files", "--stage"], in: root)

        Thread.sleep(forTimeInterval: 0.02)
        let started = Date()
        Thread.sleep(forTimeInterval: 0.02)
        try write("turn\n", "both.txt", in: root)
        try write("turn\n", "[new] file.txt", in: root)
        try FileManager.default.removeItem(atPath: (root as NSString).appendingPathComponent("removed.txt"))

        let arrival = try #require(GitSnapshot.arrival(in: root, since: started))
        #expect(arrival.unsure.sorted() == ["[new] file.txt", "both.txt", "removed.txt"])
        #expect(Git.run(["ls-files", "--stage"], in: root) == index)
        var part = Agent.Turn.Part(root: root, before: arrival.before, unsure: arrival.unsure)
        try write("turn\n", "clean.txt", in: root)
        let after = try #require(GitSnapshot.take(in: root))
        part.after = after
        part.files = GitSnapshot.changes(from: part.before, to: after, in: root)
        #expect(TurnRevert.states(of: part, running: false, later: []) == [
            "[new] file.txt": .locked(.unsure), "both.txt": .locked(.unsure), "removed.txt": .locked(.unsure), "clean.txt": .ready,
        ])

        let all = part.files?.map(\.path) ?? []
        #expect(TurnRevert.revert(all, in: part, later: []) == ["clean.txt"])
        #expect(read("notes.md", in: root) == "mine\n")
        #expect(read("todo.txt", in: root) == "mine\n")
        #expect(read("both.txt", in: root) == "turn\n")
        #expect(read("clean.txt", in: root) == "start\n")
    }

    /// Commits all there is, and gives a moment after it for a turn to begin.
    private func commitAndBegin(in root: String, then mine: () throws -> Void = {}) throws -> Date {
        try #require(Git.run(["add", "."], in: root) != nil)
        try #require(Git.run(["commit", "--quiet", "-m", "start"], in: root) != nil)
        try mine()
        Thread.sleep(forTimeInterval: 0.02)
        defer { Thread.sleep(forTimeInterval: 0.02) }
        return Date()
    }

    /// Renaming a folder leaves the files in it as old as they were.
    @Test func aFolderTheTurnRenamedIsListedOnBothSides() throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try write("one\ntwo\nthree\n", "old/a.txt", in: root)
        let started = try commitAndBegin(in: root) { try write("mine\n", "notes.txt", in: root) }
        try #require(Git.run(["mv", "old", "new"], in: root) != nil)
        let arrival = try #require(GitSnapshot.arrival(in: root, since: started))
        #expect(arrival.unsure.sorted() == ["new/a.txt", "old/a.txt"])
        let now = try #require(GitSnapshot.take(in: root))
        #expect(GitSnapshot.changes(from: arrival.before, to: now, in: root)?.map(\.path) == ["new/a.txt", "old/a.txt"])
    }

    /// The files of a folder the turn moved in are as old as they were, and
    /// git pairs them with none that is gone.
    @Test func filesMovedInWithTheirFolderAreListed() throws {
        let root = try repository()
        let other = try repository()
        defer {
            try? FileManager.default.removeItem(atPath: root)
            try? FileManager.default.removeItem(atPath: other)
        }
        try write("theirs\n", "shared/deep/s.txt", in: other)
        try write("one\n", "lib/x.txt", in: root)
        try write("something else altogether\n", "lib2/x.txt", in: root)
        try write("start\n", "src/a.txt", in: root)
        let started = try commitAndBegin(in: root) { try write("mine\n", "src/mine.txt", in: root) }
        func move(_ from: String, _ to: String) throws { try FileManager.default.moveItem(atPath: from, toPath: to) }
        try move(other + "/shared", root + "/shared")
        try FileManager.default.removeItem(atPath: root + "/lib")
        try move(root + "/lib2", root + "/lib")
        // Saved as editors do, which changes the folder too: the user's file beside it stays theirs.
        try Data("turn\n".utf8).write(to: URL(fileURLWithPath: root + "/src/a.txt"), options: .atomic)
        let arrival = try #require(GitSnapshot.arrival(in: root, since: started))
        #expect(arrival.unsure.sorted() == ["lib/x.txt", "lib2/x.txt", "shared/deep/s.txt", "src/a.txt"])
    }

    /// A tree cannot hold a file and a folder of one name, so with the
    /// committed file back in it the user's files in the folder are not.
    @Test func filesInAFolderThatReplacedACommittedFileAreNotRevertable() throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try write("start\n", "lib", in: root)
        let started = try commitAndBegin(in: root) {
            try FileManager.default.removeItem(atPath: (root as NSString).appendingPathComponent("lib"))
            try write("mine\n", "lib/mine.txt", in: root)
        }
        try write("turn\n", "lib/turn.txt", in: root)
        let arrival = try #require(GitSnapshot.arrival(in: root, since: started))
        #expect(arrival.unsure.sorted() == ["lib", "lib/mine.txt", "lib/turn.txt"])
        var part = Agent.Turn.Part(root: root, before: arrival.before, unsure: arrival.unsure)
        let after = try #require(GitSnapshot.take(in: root))
        part.after = after
        part.files = GitSnapshot.changes(from: part.before, to: after, in: root)
        #expect(TurnRevert.revert(part.files?.map(\.path) ?? [], in: part, later: []) == [])
        #expect(read("lib/mine.txt", in: root) == "mine\n")
    }

    /// Filters such as Git LFS are slow: only changed files go through them.
    @Test func comingToARepositoryDoesNotFilterItsUnchangedFiles() throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let log = root + "/.git/filtered"
        try #require(Git.run(["config", "filter.log.clean", "echo %f >> '\(log)'; cat"], in: root) != nil)
        try write("*.big filter=log\n", ".gitattributes", in: root)
        try write("start\n", "same.big", in: root)
        // Older than the index, or git reads it again to be sure.
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -60)], ofItemAtPath: root + "/same.big")
        let started = try commitAndBegin(in: root)
        try #require(FileManager.default.fileExists(atPath: log))
        try FileManager.default.removeItem(atPath: log)
        try write("turn\n", "a.txt", in: root)
        #expect(GitSnapshot.arrival(in: root, since: started)?.unsure == ["a.txt"])
        #expect(!FileManager.default.fileExists(atPath: log))
    }

    /// Another agent's turn lists a file as changed that it may never have
    /// touched, and cannot revert it: this turn is not to wait for that.
    @Test func aFileALaterTurnIsUnsureOfRevertsInThisOne() throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let started = Date()
        let part = try turn(in: root) { try write("turn\n", "f.txt", in: root) }
        var theirs = Agent.Turn.Part(root: root, before: part.before, unsure: ["f.txt"])
        theirs.after = part.after
        theirs.files = part.files
        let others = [later("turn 1 of B", theirs, started: started)]
        #expect(TurnRevert.states(of: part, running: false, later: others) == ["f.txt": .ready])
        // What that turn did change since is still not lost.
        try write("theirs\n", "f.txt", in: root)
        #expect(TurnRevert.states(of: part, running: false, later: others) == ["f.txt": .locked(.changedSince)])
    }

    /// Two turns at once: this one's end already has what the other wrote.
    @Test(arguments: ["f.txt", String(repeating: "long/", count: 50) + "f.txt"])
    func aFileALaterTurnWroteIsLockedThoughThatTurnCannotRevertIt(name: String) throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let started = Date()
        let part = try turn(in: root) { try write("turn\ntheirs\n", name, in: root) }
        var theirs = Agent.Turn.Part(root: root, before: part.before, unsure: [name])
        theirs.after = part.after
        theirs.files = part.files
        var other = later("turn 1 of B", theirs, started: started)
        let input = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": "PreToolUse", "tool_name": "NotebookEdit", "tool_input": ["notebook_path": "\(root)/\(name)"],
        ])
        let event = try #require(AgentEvent(paneID: "p", payload: input))
        func states() -> [String: TurnRevert.State] { TurnRevert.states(of: part, running: false, later: [other]) }

        other.turn.toolCount = 1
        other.turn.tools = [.init(id: 1, name: "NotebookEdit", detail: event.toolDetail, date: started, isSubagent: false)]
        #expect(states() == [name: .locked(.laterTurnUnsure("turn 1 of B"))])
        other.turn.tools[0].failed = true
        #expect(states() == [name: .ready])
        other.turn.tools[0] = .init(id: 1, name: "Read", detail: event.toolDetail, date: started, isSubagent: false)
        #expect(states() == [name: .ready])
        // More calls than are kept: one of those may have.
        other.turn.toolCount = 2
        #expect(states() == [name: .locked(.laterTurnUnsure("turn 1 of B"))])
    }

    /// Nothing in a folder made during the turn is older than the turn.
    @Test func aRepositoryMadeDuringTheTurnIsMeasuredFromItsCommit() throws {
        let started = Date()
        let root = try repository()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try write("turn\n", "a.txt", in: root)
        let arrival = try #require(GitSnapshot.arrival(in: root, since: started))
        #expect(arrival == GitSnapshot.Arrival(before: try #require(GitSnapshot.head(in: root)), unsure: []))
    }

    /// No commit yet: everything there is not committed.
    @Test func aRepositoryWithNoCommitKeepsItsFilesToo() throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try write("mine\n", "a.txt", in: root)
        Thread.sleep(forTimeInterval: 0.02)
        let started = Date()
        Thread.sleep(forTimeInterval: 0.02)
        try write("turn\n", "b.txt", in: root)
        let arrival = try #require(GitSnapshot.arrival(in: root, since: started))
        #expect(arrival.unsure == ["b.txt"])
        #expect(GitSnapshot.changes(from: try #require(GitSnapshot.head(in: root)), to: arrival.before, in: root)?.map(\.path) == ["a.txt"])
    }

    @Test func aFileChangedSinceTheTurnIsLockedAndLeftAlone() throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let part = try turn(in: root) {
            try write("turn\n", "a.txt", in: root)
            try write("turn\n", "b.txt", in: root)
        }
        try write("turn\nthen mine\n", "a.txt", in: root)

        let states = TurnRevert.states(of: part, running: false, later: [])
        #expect(states["a.txt"] == .locked(.changedSince))
        #expect(states["b.txt"] == .ready)
        let reverted = try #require(TurnRevert.revert(["a.txt", "b.txt"], in: part, later: []))
        #expect(reverted == ["b.txt"])
        #expect(read("a.txt", in: root) == "turn\nthen mine\n")
        #expect(!exists("b.txt", in: root))
    }

    @Test func aFileALaterTurnChangedRevertsOnlyOnceThatTurnHasRevertedIt() throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try write("base\n", "f.txt", in: root)
        let first = try turn(in: root) { try write("base\nfirst\n", "f.txt", in: root) }
        var second = try turn(in: root) { try write("base\nfirst\nsecond\n", "f.txt", in: root) }
        let start = Date()

        let held = [later("turn 2", second, started: start)]
        #expect(TurnRevert.states(of: first, running: false, later: held)["f.txt"] == .locked(.laterTurn("turn 2")))
        #expect(TurnRevert.revert(["f.txt"], in: first, later: held) == [])
        #expect(read("f.txt", in: root) == "base\nfirst\nsecond\n")

        // Unwinding the stack: the later turn first, then the earlier one.
        let unwound = try #require(TurnRevert.revert(["f.txt"], in: second, later: []))
        second.reverted = unwound
        #expect(read("f.txt", in: root) == "base\nfirst\n")
        let released = [later("turn 2", second, started: start)]
        #expect(TurnRevert.states(of: first, running: false, later: released)["f.txt"] == .ready)
        #expect(TurnRevert.revert(["f.txt"], in: first, later: released) == ["f.txt"])
        #expect(read("f.txt", in: root) == "base\n")
    }

    @Test func aRevertedFileChangedSinceCannotBePutBack() throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(atPath: root) }
        var part = try turn(in: root) { try write("turn\n", "a.txt", in: root) }
        let undone = try #require(TurnRevert.revert(["a.txt"], in: part, later: []))
        part.reverted = undone
        try write("mine\n", "a.txt", in: root)

        #expect(TurnRevert.states(of: part, running: false, later: [])["a.txt"] == .reverted(.changedSince))
        #expect(TurnRevert.putBack(["a.txt"], in: part, later: []) == ["a.txt"])
        #expect(read("a.txt", in: root) == "mine\n")
    }

    @Test func aTooLargeFileOrAPrunedSnapshotCannotBeReverted() throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(atPath: root) }
        var part = try turn(in: root) { try write("turn\n", "a.txt", in: root) }
        part.files?.append(GitSnapshot.File(path: "huge.bin", added: nil, deleted: nil, isTooLarge: true))
        #expect(TurnRevert.states(of: part, running: false, later: [])["huge.bin"] == .locked(.tooLarge))

        part.before = String(repeating: "0", count: 40)
        #expect(TurnRevert.states(of: part, running: false, later: [])["a.txt"] == .locked(.snapshotGone))
    }

    @Test func revertNotesComeBeforeLineComments() {
        let comment = ReviewComment(root: "/r", path: "c.txt", line: 3, oldLine: nil, code: "x", sign: "+", text: "why?")
        let prompt = ReviewComment.prompt([
            comment, .note(.reverted, root: "/r", path: "a.txt"), .note(.putBack, root: "/r", path: "b.txt"),
        ])
        #expect(prompt.hasPrefix("I reverted your changes to these files"))
        #expect(prompt.contains(":\n- a.txt\n\nI put back your changes to these files, which I had reverted:\n- b.txt\n\n"))
        #expect(prompt.hasSuffix("I reviewed your changes and left a comment on a line:\n\nc.txt:3\n> +x\nwhy?"))
        #expect(ReviewComment.note(.reverted, root: "/r", path: "a.txt").isOn(line: nil, old: 1) == false)
    }
}
