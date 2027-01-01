import FakeGitHubAPI
import Foundation
import os
import PluginKit
import Testing
import TTYrantKit
@testable import github
@testable import TTYrantUI

@MainActor
@Suite struct AgentStoreTests {
    private func event(_ name: String, pane: String) -> AgentEvent {
        AgentEvent(paneID: pane, name: name)
    }

    /// The event, as that of a command that opened a pull request.
    private func opening(_ url: String, _ event: AgentEvent) -> AgentEvent {
        var event = event
        event.sessionID = event.sessionID ?? "s1"
        (event.command, event.output) = ("gh pr create", url)
        return event
    }

    /// The pull requests are saved with the session they belong to, not
    /// with the turns of a session before a `/clear`.
    @Test func theSessionsPullRequestsAreSavedWithItsTurns() throws {
        var roster = AgentRoster()
        func event(_ json: String) throws -> AgentEvent { try #require(AgentEvent(paneID: "p", payload: Data(json.utf8))) }
        roster.apply(try event(#"{"hook_event_name":"SessionStart","source":"startup","session_id":"s0"}"#))
        roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","prompt":"zero","session_id":"s0"}"#))
        roster.apply(try event(#"{"hook_event_name":"SessionStart","source":"clear","session_id":"s1"}"#))
        roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","prompt":"one","session_id":"s1"}"#))
        roster.note(pullRequests: ["https://github.com/o/r/pull/7"], paneID: "p")
        let archives = AgentStore.archives(of: try #require(roster["p"]))
        #expect(archives.first { $0.sessionID == "s1" }?.pullRequests == ["https://github.com/o/r/pull/7"])
        #expect(archives.first { $0.sessionID == "s0" }?.pullRequests == nil)
    }

    /// A `/clear` keeps the earlier session's turns, and each save writes
    /// its file again: with its own pull requests, not without them.
    @Test func aClearedSessionKeepsItsPullRequestsInItsSavedTurns() throws {
        var roster = AgentRoster()
        func event(_ json: String) throws -> AgentEvent { try #require(AgentEvent(paneID: "p", payload: Data(json.utf8))) }
        roster.apply(try event(#"{"hook_event_name":"SessionStart","source":"startup","session_id":"s0"}"#))
        roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","prompt":"zero","session_id":"s0"}"#))
        roster.note(pullRequests: ["https://github.com/o/r/pull/7"], paneID: "p")
        roster.apply(try event(#"{"hook_event_name":"SessionEnd","reason":"clear","session_id":"s0"}"#))
        roster.apply(try event(#"{"hook_event_name":"SessionStart","source":"clear","session_id":"s1"}"#))
        roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","prompt":"one","session_id":"s1"}"#))
        let archives = AgentStore.archives(of: try #require(roster["p"]))
        #expect(archives.first { $0.sessionID == "s0" }?.pullRequests == ["https://github.com/o/r/pull/7"])
        #expect(archives.first { $0.sessionID == "s1" }?.pullRequests == nil)
    }

    /// Saved turns that load only after a `/clear` bring their session's
    /// pull requests with them, for the next save to keep.
    @Test func turnsRestoredAfterAClearKeepTheirPullRequests() throws {
        var roster = AgentRoster()
        func event(_ json: String) throws -> AgentEvent { try #require(AgentEvent(paneID: "p", payload: Data(json.utf8))) }
        roster.apply(try event(#"{"hook_event_name":"SessionStart","source":"startup","session_id":"s0"}"#))
        roster.apply(try event(#"{"hook_event_name":"UserPromptSubmit","prompt":"zero","session_id":"s0"}"#))
        let turns = try #require(roster["p"]).turns
        roster.apply(try event(#"{"hook_event_name":"SessionStart","source":"startup","session_id":"s1"}"#))
        roster.restore(
            TurnArchive(sessionID: "s0", transcriptPath: nil, turns: turns, pullRequests: ["https://github.com/o/r/pull/7"]),
            paneID: "p")
        let agent = try #require(roster["p"])
        #expect(agent.pullRequests == [])
        #expect(AgentStore.archives(of: agent).first { $0.sessionID == "s0" }?.pullRequests == ["https://github.com/o/r/pull/7"])
    }

    /// The file is not there when the subagent starts, only once it works.
    @Test func aSubagentsFileIsReadOnceItIsThere() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ttyrant-store-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let folder = dir.appendingPathComponent("s/subagents")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let store = AgentStore()
        func apply(_ name: String) {
            var event = event(name, pane: "p")
            event.subagentID = name == "UserPromptSubmit" ? nil : "a"
            event.subagentType = "Plan"
            event.transcriptPath = dir.appendingPathComponent("s.jsonl").path
            store.apply(event)
        }
        apply("UserPromptSubmit")
        apply("SubagentStart")
        try Data(#"{"description":"Plan it","model":"claude-haiku-5-5"}"#.utf8)
            .write(to: folder.appendingPathComponent("agent-a.meta.json"))
        apply("SubagentStop")
        await waitUntil { store.roster["p"]?.turns.first?.subagents.first?.model != nil }
        let subagent = try #require(store.roster["p"]?.turns.first?.subagents.first)
        #expect(subagent.description == "Plan it")
        #expect(subagent.model == "Haiku 5.5")
        #expect(!subagent.isRunning)
    }

    @Test func anAgentCallsForTheUserUnlessTheyAreLooking() {
        let store = AgentStore()
        var called: [String] = []
        var changes = 0
        store.isWatched = { $0 == "watched" }
        store.onNeedsUser = { called.append($0.paneID) }
        store.onAttentionChange = { changes += 1 }

        store.apply(event("UserPromptSubmit", pane: "watched"))
        store.apply(event("UserPromptSubmit", pane: "elsewhere"))
        store.apply(event("Stop", pane: "watched"))
        #expect(called.isEmpty)
        #expect(store.roster.needingAttention.isEmpty)
        #expect(changes == 0)

        store.apply(event("Stop", pane: "elsewhere"))
        #expect(called == ["elsewhere"])
        #expect(store.roster.needingAttention == ["elsewhere"])
        #expect(changes == 1)

        // Looked at: quiet again, and still done.
        store.seen(pane: "elsewhere")
        #expect(store.roster.needingAttention.isEmpty)
        #expect(store.roster["elsewhere"]?.state == .done)
        #expect(changes == 2)

        // Working again takes the call back too.
        store.apply(event("UserPromptSubmit", pane: "elsewhere"))
        store.apply(event("PermissionRequest", pane: "elsewhere"))
        #expect(called == ["elsewhere", "elsewhere"])
        store.apply(event("PostToolUse", pane: "elsewhere"))
        #expect(store.roster.needingAttention.isEmpty)
    }

    @Test func asksGitAboutAnAgentsDirectory() async throws {
        let repo = FileManager.default.temporaryDirectory
            .appendingPathComponent("ttyrant-agent-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: repo) }
        try #require(await git(["init", "--quiet", "--initial-branch=trunk"], in: repo.path) != nil)
        try "one\ntwo\n".write(to: repo.appendingPathComponent("new.txt"), atomically: true, encoding: .utf8)
        try #require(await git(["add", "new.txt"], in: repo.path) != nil)

        let store = AgentStore()
        var start = AgentEvent(paneID: "pane-1", name: "SessionStart")
        start.directory = repo.path
        store.apply(start)
        let deadline = Date().addingTimeInterval(60)
        while store.git["pane-1"] == nil, Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        let git = try #require(store.git["pane-1"])
        #expect(git.branch == "trunk")
        #expect(git.worktree == nil)
        #expect(git.files == 1)
        #expect(git.added == 2)

        // The agent gone, so is what git said of it.
        var end = AgentEvent(paneID: "pane-1", name: "SessionEnd")
        end.reason = "prompt_input_exit"
        store.apply(end)
        #expect(store.git["pane-1"] == nil)
    }

    private func repository(_ name: String) async throws -> URL {
        let repo = FileManager.default.temporaryDirectory
            .appendingPathComponent("ttyrant-\(name)-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try #require(await git(["init", "--quiet"], in: repo.path) != nil)
        for setting in [["user.name", "T"], ["user.email", "t@example.com"], ["commit.gpgsign", "false"]] {
            try #require(await git(["config"] + setting, in: repo.path) != nil)
        }
        return repo
    }

    /// Long enough for git on a busy CI runner; a passing test never waits it out.
    private func wait(until done: () throws -> Bool) async throws {
        try await waitUntil(done)
    }

    private func event(_ name: String, cwd: String? = nil, tool: String? = nil, detail: String? = nil) -> AgentEvent {
        var event = AgentEvent(paneID: "pane-1", name: name)
        event.directory = cwd
        event.toolName = tool
        event.toolDetail = detail
        if name == "UserPromptSubmit" { event.prompt = "go" }
        return event
    }

    @Test func aTurnListsTheFilesItChanged() async throws {
        let repo = try await repository("turn")
        defer { try? FileManager.default.removeItem(at: repo) }
        // Untracked before the turn: not the turn's change.
        try "old\n".write(to: repo.appendingPathComponent("old.txt"), atomically: true, encoding: .utf8)

        let store = AgentStore()
        store.apply(event("UserPromptSubmit", cwd: repo.path))
        try await wait { store.roster["pane-1"]?.turns.last?.looked == true }
        try "new\n".write(to: repo.appendingPathComponent("made.txt"), atomically: true, encoding: .utf8)
        store.apply(event("Stop", cwd: repo.path))
        try await wait { store.roster["pane-1"]?.turns.last?.parts.first?.files != nil }

        let turn = try #require(store.roster["pane-1"]?.turns.last)
        #expect(turn.end == .finished)
        #expect(turn.parts.count == 1)
        #expect(turn.parts.first?.files == [GitSnapshot.File(path: "made.txt", added: 1, deleted: 0)])
    }

    @Test func aLargeUntrackedFileTheTurnChangedIsListedWithoutADiff() async throws {
        let repo = try await repository("large")
        defer { try? FileManager.default.removeItem(at: repo) }
        let large = Data(count: GitSnapshot.largestUntracked + 1)
        // Large and untouched since before the turn: not the turn's.
        let old = repo.appendingPathComponent("old.bin")
        try large.write(to: old)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-3600)], ofItemAtPath: old.path)

        let store = AgentStore()
        store.apply(event("UserPromptSubmit", cwd: repo.path))
        try await wait { store.roster["pane-1"]?.turns.last?.looked == true }
        try large.write(to: repo.appendingPathComponent("dump.log"))
        try "new\n".write(to: repo.appendingPathComponent("made.txt"), atomically: true, encoding: .utf8)
        store.apply(event("Stop", cwd: repo.path))
        try await wait { store.roster["pane-1"]?.turns.last?.parts.first?.files != nil }

        let turn = try #require(store.roster["pane-1"]?.turns.last)
        #expect(turn.parts.first?.files == [
            GitSnapshot.File(path: "dump.log", added: nil, deleted: nil, isTooLarge: true),
            GitSnapshot.File(path: "made.txt", added: 1, deleted: 0),
        ])
        // Neither large file went into the repository.
        let objects = try #require(await git(["count-objects", "-v"], in: repo.path))
        let size = String(decoding: objects, as: UTF8.self).split(separator: "\n")
            .first { $0.hasPrefix("size: ") }.flatMap { Int($0.dropFirst(6)) }
        #expect((size ?? .max) < 1024)
    }

    @Test func aTurnThatMovesIntoAWorktreeListsWhatItChangedThere() async throws {
        let repo = try await repository("main")
        defer { try? FileManager.default.removeItem(at: repo) }
        try "one\n".write(to: repo.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try #require(await git(["add", "a.txt"], in: repo.path) != nil)
        try #require(await git(["commit", "--quiet", "-m", "start"], in: repo.path) != nil)
        let worktree = repo.deletingLastPathComponent().appendingPathComponent(repo.lastPathComponent + "-b1")
        defer { try? FileManager.default.removeItem(at: worktree) }

        let store = AgentStore()
        store.apply(event("UserPromptSubmit", cwd: repo.path))
        try await wait { store.roster["pane-1"]?.turns.last?.looked == true }
        // Claude makes the worktree and edits in it before the app hears of it.
        try #require(await git(["worktree", "add", "--quiet", "-b", "b1", worktree.path], in: repo.path) != nil)
        let file = worktree.appendingPathComponent("a.txt")
        try "one\ntwo\n".write(to: file, atomically: true, encoding: .utf8)
        store.apply(event("PreToolUse", cwd: repo.path, tool: "Edit", detail: file.path))
        store.apply(event("Stop", cwd: repo.path))
        try await wait { store.roster["pane-1"]?.turns.last?.parts.allSatisfy { $0.files != nil } == true
            && store.roster["pane-1"]?.turns.last?.parts.count == 2 }

        var turn = try #require(store.roster["pane-1"]?.turns.last)
        #expect(turn.parts.map { URL(fileURLWithPath: $0.root).lastPathComponent } == [repo.lastPathComponent, worktree.lastPathComponent])
        #expect(turn.parts.first?.files == [])
        #expect(turn.parts.last?.files == [GitSnapshot.File(path: "a.txt", added: 1, deleted: 0)])

        // The next turn, its session still in the main checkout, carries on
        // in the worktree: measured from where the last turn left it, not
        // from its commit, though the edit lands before the app hears of it.
        store.apply(event("UserPromptSubmit", cwd: repo.path))
        try await wait { store.roster["pane-1"]?.turns.last?.looked == true }
        turn = try #require(store.roster["pane-1"]?.turns.last)
        #expect(turn.snapshots.count == 2)
        #expect(turn.parts.count == 1)
        try "one\ntwo\nthree\n".write(to: file, atomically: true, encoding: .utf8)
        store.apply(event("PreToolUse", cwd: repo.path, tool: "Edit", detail: file.path))
        store.apply(event("Stop", cwd: repo.path))
        try await wait { store.roster["pane-1"]?.turns.last?.parts.count == 2 }
        try await wait { store.roster["pane-1"]?.turns.last?.parts.allSatisfy { $0.files != nil } == true }
        turn = try #require(store.roster["pane-1"]?.turns.last)
        #expect(turn.parts.last?.files == [GitSnapshot.File(path: "a.txt", added: 1, deleted: 0)])
    }

    /// The turn comes to a repository that was there before it, with work of
    /// the user's that is not committed.
    @Test func aTurnThatWritesInAnotherRepositoryLeavesTheUsersWorkThereAlone() async throws {
        let repo = try await repository("a")
        let other = try await repository("b")
        defer {
            try? FileManager.default.removeItem(at: repo)
            try? FileManager.default.removeItem(at: other)
        }
        func write(_ text: String, _ name: String) throws {
            try text.write(to: other.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        for name in ["notes.md", "config.json", "later.json"] { try write("start\n", name) }
        try #require(await git(["add", "."], in: other.path) != nil)
        try #require(await git(["commit", "--quiet", "-m", "start"], in: other.path) != nil)
        try write("start\nmine\n", "notes.md")
        try write("mine\n", "todo.txt")

        let store = AgentStore()
        store.apply(event("UserPromptSubmit", cwd: repo.path))
        try await wait { store.roster["pane-1"]?.turns.last?.looked == true }
        // The first write lands before the app hears of it, the second after.
        try write("start\nturn\n", "config.json")
        store.apply(event("PreToolUse", cwd: repo.path, tool: "Edit", detail: other.appendingPathComponent("config.json").path))
        try await wait { store.roster["pane-1"]?.turns.last?.parts.count == 2 }
        try write("start\nturn\n", "later.json")
        store.apply(event("Stop", cwd: repo.path))
        try await wait { store.roster["pane-1"]?.turns.last?.parts.allSatisfy { $0.files != nil } == true }

        let part = try #require(store.roster["pane-1"]?.turns.last?.parts.last)
        #expect(part.files?.map(\.path) == ["config.json", "later.json"])
        #expect(TurnRevert.states(of: part, running: false, later: []) == ["config.json": .locked(.unsure), "later.json": .ready])
    }

    /// Git cannot snapshot a repository while a file there cannot be read or
    /// goes away: the turn's later looks try again, with no event from there.
    @Test func aRepositoryThatCouldNotBeSnapshottedIsLookedAtAgain() async throws {
        let repo = try await repository("a")
        let other = try await repository("b")
        defer {
            try? FileManager.default.removeItem(at: repo)
            try? FileManager.default.removeItem(at: other)
        }
        let locked = other.appendingPathComponent("locked.txt")
        try "mine\n".write(to: locked, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)

        let store = AgentStore()
        store.apply(event("UserPromptSubmit", cwd: repo.path))
        try await wait { store.roster["pane-1"]?.turns.last?.looked == true }
        let file = other.appendingPathComponent("made.txt")
        try "turn\n".write(to: file, atomically: true, encoding: .utf8)
        store.apply(event("PreToolUse", cwd: repo.path, tool: "Write", detail: file.path))
        try await wait { store.roster["pane-1"]?.turns.last?.touched.count == 2 }
        #expect(store.roster["pane-1"]?.turns.last?.parts.count == 1)

        try FileManager.default.removeItem(at: locked)
        store.apply(event("Stop", cwd: repo.path))
        try await wait { store.roster["pane-1"]?.turns.last?.parts.first?.files != nil }
        let parts = try #require(store.roster["pane-1"]?.turns.last?.parts)
        #expect(parts.count == 2)
        #expect(parts.last?.files?.map(\.path) == ["made.txt"])
        #expect(parts.last?.unsure == ["made.txt"])
    }

    /// What Claude did in the user's session: never leaving the main
    /// checkout, it made a worktree and changed it through shell commands.
    @Test func aWorktreeMadeAndChangedByShellCommandsIsFound() async throws {
        let repo = try await repository("main")
        defer { try? FileManager.default.removeItem(at: repo) }
        for name in ["a.txt", "NOTICE", "CONTRIBUTING.md", "gen.sh"] {
            try "\(name)\n".write(to: repo.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        try #require(await git(["add", "."], in: repo.path) != nil)
        try #require(await git(["commit", "--quiet", "-m", "start"], in: repo.path) != nil)
        let scratch = repo.deletingLastPathComponent().appendingPathComponent(repo.lastPathComponent + "-scratch")
        defer { try? FileManager.default.removeItem(at: scratch) }

        let store = AgentStore()
        store.apply(event("UserPromptSubmit", cwd: repo.path))
        try await wait { store.roster["pane-1"]?.turns.last?.looked == true }
        // The hook hands over the command, which names the new tree.
        var add = event("PreToolUse", cwd: repo.path, tool: "Bash", detail: "git worktree add ...")
        add.toolInput = "git worktree add -b scratch ../\(scratch.lastPathComponent)"
        store.apply(add)
        try #require(await git(["worktree", "add", "--quiet", "-b", "scratch", scratch.path], in: repo.path) != nil)
        try "a.txt\nmore\n".write(to: scratch.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try "new\n".write(to: scratch.appendingPathComponent("SCRATCH.md"), atomically: true, encoding: .utf8)
        try #require(await git(["add", "SCRATCH.md"], in: scratch.path) != nil)
        try #require(await git(["rm", "--quiet", "NOTICE"], in: scratch.path) != nil)
        try FileManager.default.removeItem(at: scratch.appendingPathComponent("CONTRIBUTING.md"))
        try #require(await git(["mv", "gen.sh", "generate.sh"], in: scratch.path) != nil)
        store.apply(event("PostToolUse", cwd: repo.path, tool: "Bash", detail: "git worktree add ..."))
        store.apply(event("Stop", cwd: repo.path))
        try await wait {
            store.roster["pane-1"]?.turns.last.map { $0.parts.count == 2 && $0.parts.allSatisfy { $0.files != nil } } == true
        }

        let turn = try #require(store.roster["pane-1"]?.turns.last)
        let made = try #require(turn.parts.first { $0.root.hasSuffix("-scratch") })
        #expect(made.files?.map(\.path) == ["CONTRIBUTING.md", "NOTICE", "SCRATCH.md", "a.txt", "gen.sh", "generate.sh"])
        #expect(turn.parts.first { !$0.root.hasSuffix("-scratch") }?.files == [])
        #expect(turn.needsReview == true)
    }

    @Test func anotherAgentsWorkInAnotherWorktreeIsNotThisTurns() async throws {
        let repo = try await repository("main")
        defer { try? FileManager.default.removeItem(at: repo) }
        try "a\n".write(to: repo.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try #require(await git(["add", "."], in: repo.path) != nil)
        try #require(await git(["commit", "--quiet", "-m", "start"], in: repo.path) != nil)
        let mine = repo.deletingLastPathComponent().appendingPathComponent(repo.lastPathComponent + "-mine")
        let theirs = repo.deletingLastPathComponent().appendingPathComponent(repo.lastPathComponent + "-theirs")
        defer {
            try? FileManager.default.removeItem(at: mine)
            try? FileManager.default.removeItem(at: theirs)
        }
        try #require(await git(["worktree", "add", "--quiet", "-b", "mine", mine.path], in: repo.path) != nil)
        try #require(await git(["worktree", "add", "--quiet", "-b", "theirs", theirs.path], in: repo.path) != nil)

        let store = AgentStore()
        store.apply(event("UserPromptSubmit", cwd: mine.path))
        try await wait { store.roster["pane-1"]?.turns.last?.looked == true }
        // This agent edits its own tree; another agent edits theirs meanwhile.
        try "a\nmine\n".write(to: mine.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try "a\ntheirs\n".write(to: theirs.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        store.apply(event("Stop", cwd: mine.path))
        try await wait { store.roster["pane-1"]?.turns.last?.parts.allSatisfy { $0.files != nil } == true }

        let turn = try #require(store.roster["pane-1"]?.turns.last)
        #expect(turn.parts.map { URL(fileURLWithPath: $0.root).lastPathComponent } == [mine.lastPathComponent])
        #expect(turn.totals.files == 1)
    }

    /// Two sessions in one repository: the other adds a worktree, and
    /// works in it, while this turn runs. Neither the tree nor its branch's
    /// pull request is this session's.
    @Test func aWorktreeAnotherSessionAddsDuringTheTurnIsNotThisTurns() async throws {
        let repo = try await repository("main")
        defer { try? FileManager.default.removeItem(at: repo) }
        try "a\n".write(to: repo.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try #require(await git(["add", "."], in: repo.path) != nil)
        try #require(await git(["commit", "--quiet", "-m", "start"], in: repo.path) != nil)
        let theirs = repo.deletingLastPathComponent().appendingPathComponent(repo.lastPathComponent + "-theirs")
        defer { try? FileManager.default.removeItem(at: theirs) }

        let store = AgentStore()
        store.apply(event("UserPromptSubmit", cwd: repo.path))
        try await wait { store.roster["pane-1"]?.turns.last?.looked == true }
        // This turn runs commands that name no other tree.
        var test = event("PreToolUse", cwd: repo.path, tool: "Bash", detail: "swift test")
        test.toolInput = "swift test"
        store.apply(test)
        try #require(await git(["worktree", "add", "--quiet", "-b", "theirs", theirs.path], in: repo.path) != nil)
        try "a\ntheirs\n".write(to: theirs.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try "a\nmine\n".write(to: repo.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        test.name = "PostToolUse"
        store.apply(test)
        store.apply(event("Stop", cwd: repo.path))
        try await wait { store.roster["pane-1"]?.turns.last?.parts.allSatisfy { $0.files != nil } == true }

        let agent = try #require(store.roster["pane-1"])
        let turn = try #require(agent.turns.last)
        #expect(turn.parts.map { URL(fileURLWithPath: $0.root).lastPathComponent } == [repo.lastPathComponent])
        #expect(turn.totals.files == 1)
        #expect(!agent.sessionRoots.contains { $0.hasSuffix("-theirs") })
    }

    /// A GitHub that has a pull request for each of `branches`, in a
    /// repository named after it.
    private func gitHub(_ branches: OSAllocatedUnfairLock<Set<String>>) -> FakeGitHub {
        FakeGitHub(pulls: { request in
            let branch = request["branch"] ?? request["name"] ?? ""
            return branches.withLock { $0.contains(branch) } ? [FakeGitHub.pull(7, in: "o/\(branch)")] : []
        })
    }

    /// Issue 188: looking into other sessions' worktrees does not list their
    /// pull requests, be they open by then or opened later. Its own, from a
    /// worktree it edits or pushes from, are listed.
    @Test func onlyWorktreesTheSessionWorkedInBringTheirPullRequests() async throws {
        let repo = try await repository("main")
        let open = OSAllocatedUnfairLock(initialState: Set<String>())
        try #require(await git(["remote", "add", "origin", "https://github.com/o/r.git"], in: repo.path) != nil)
        func tree(_ name: String) -> URL { URL(fileURLWithPath: repo.path + "-" + name) }
        let trees = ["open", "later", "edited", "pushed"]
        defer { for folder in [repo] + trees.map(tree) { try? FileManager.default.removeItem(at: folder) } }
        try "a\n".write(to: repo.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try #require(await git(["add", "."], in: repo.path) != nil)
        try #require(await git(["commit", "--quiet", "-m", "start"], in: repo.path) != nil)
        for name in trees {
            try #require(await git(["worktree", "add", "--quiet", "-b", name, tree(name).path], in: repo.path) != nil)
        }
        let store = AgentStore()
        store.connect(gitHub(open).client())
        func run(_ command: String) {
            for name in ["PreToolUse", "PostToolUse"] {
                var bash = event(name, cwd: repo.path, tool: "Bash", detail: command)
                bash.toolInput = command
                store.apply(bash)
            }
        }
        func listed() -> [String] {
            (store.roster["pane-1"]?.pullRequests ?? []).map { $0.split(separator: "/")[3] }.map(String.init).sorted()
        }
        func path(_ name: String) -> String { "../" + tree(name).lastPathComponent }

        open.withLock { $0 = ["open", "edited", "pushed"] }
        store.apply(event("UserPromptSubmit", cwd: repo.path))
        try await wait { store.roster["pane-1"]?.turns.last?.looked == true }
        run("cd \(path("open")) && git status --short && git diff")
        run("git -C \(path("later")) log --oneline")
        run("git -C \(path("pushed")) push -u origin HEAD")
        store.apply(event("PreToolUse", cwd: repo.path, tool: "Edit", detail: tree("edited").appendingPathComponent("a.txt").path))
        // The trees it read are still looked at for changes, as before.
        try await wait {
            let turn = store.roster["pane-1"]?.turns.last
            return turn?.touched.count == 5 && store.roster["pane-1"]?.sessionRoots.count == 3
        }
        store.apply(event("Stop", cwd: repo.path))
        try await wait { listed().count >= 2 }

        // Another session opens one from a worktree this one looked into.
        open.withLock { _ = $0.insert("later") }
        store.apply(event("UserPromptSubmit", cwd: repo.path))
        try await wait { store.roster["pane-1"]?.turns.last?.looked == true }
        store.apply(event("Stop", cwd: repo.path))
        store.loadPulls(pane: "pane-1", now: true)
        try await Task.sleep(for: .seconds(1.5))
        #expect(listed() == ["edited", "pushed"])
    }

    /// Issue 339: a new session on a branch with a pull request does not have
    /// it as its own until it works on the branch.
    @Test func aBranchsPullRequestIsTheSessionsOnceItWorksThere() async throws {
        let repo = try await repository("branch")
        let open = OSAllocatedUnfairLock(initialState: Set<String>())
        try #require(await git(["remote", "add", "origin", "https://github.com/o/r.git"], in: repo.path) != nil)
        defer { try? FileManager.default.removeItem(at: repo) }
        try #require(await git(["checkout", "--quiet", "-b", "feature"], in: repo.path) != nil)
        try "a\n".write(to: repo.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try #require(await git(["add", "."], in: repo.path) != nil)
        try #require(await git(["commit", "--quiet", "-m", "start"], in: repo.path) != nil)
        let store = AgentStore()
        store.connect(gitHub(open).client())
        open.withLock { $0 = ["feature"] }
        func pulls() throws -> AgentPulls {
            let agent = try #require(store.roster["pane-1"])
            return AgentPulls(
                session: agent.listedPullRequests, earlier: agent.earlierPullRequests,
                branch: store.git["pane-1"]?.pull, known: store.pulls)
        }

        store.apply(event("SessionStart", cwd: repo.path))
        try await wait { store.git["pane-1"]?.pull != nil }
        #expect(try pulls().branch?.number == 7)
        #expect(try pulls().session.isEmpty)

        store.apply(event("UserPromptSubmit", cwd: repo.path))
        try await wait { store.roster["pane-1"]?.turns.last?.looked == true }
        store.apply(event("PreToolUse", cwd: repo.path, tool: "Edit", detail: repo.appendingPathComponent("a.txt").path))
        store.apply(event("Stop", cwd: repo.path))
        try await wait { store.roster["pane-1"]?.pullRequests.isEmpty == false }
        #expect(try pulls().session.map(\.number) == [7])
        #expect(try pulls().branch == nil)

        // Removed from the session, it is still the branch's.
        store.remove(pullRequest: try #require(pulls().session.first).url, earlier: false, paneID: "pane-1")
        #expect(try pulls().session.isEmpty)
        #expect(try pulls().branch?.number == 7)
    }

    /// A branch is seldom asked about again: when GitHub no longer shows its
    /// pull request, it does not go on giving it.
    @Test func aPullRequestThatIsGoneIsGoneFromItsBranchToo() async throws {
        let repo = try await repository("gone")
        defer { try? FileManager.default.removeItem(at: repo) }
        try #require(await git(["remote", "add", "origin", "https://github.com/o/r.git"], in: repo.path) != nil)
        try #require(await git(["commit", "--quiet", "--allow-empty", "-m", "start"], in: repo.path) != nil)
        try #require(await git(["checkout", "--quiet", "-b", "feature"], in: repo.path) != nil)
        let open = OSAllocatedUnfairLock(initialState: Set(["feature"]))
        let store = AgentStore()
        store.connect(gitHub(open).client()) {
            $0.settled = 0.05
            $0.rare = 3600
        }
        let url = "https://github.com/o/feature/pull/7"
        store.apply(opening(url, event("PostToolUse", cwd: repo.path)))
        try await wait { store.git["pane-1"]?.pull?.url == url && store.pulls[url] != nil }

        open.withLock { $0 = [] }
        try await wait { store.git["pane-1"].map { $0.pull == nil } == true && store.pulls[url] == nil }
        #expect(store.roster["pane-1"]?.pullRequests == [url])
    }

    /// Such as when its remote was removed: the plugin knows the branch, and no
    /// place on its platform to look for a pull request.
    @Test func aBranchThatCanNoLongerBePlacedHasNoPullRequest() async throws {
        let repo = try await repository("unplaced")
        defer { try? FileManager.default.removeItem(at: repo) }
        try #require(await git(["commit", "--quiet", "--allow-empty", "-m", "start"], in: repo.path) != nil)
        try #require(await git(["checkout", "--quiet", "-b", "feature"], in: repo.path) != nil)
        let store = AgentStore()
        store.apply(event("SessionStart", cwd: repo.path))
        try await wait { store.git["pane-1"]?.branchName == "feature" }
        let folder = try #require(store.git["pane-1"]?.root)
        func tell(_ branches: [PullRequestReport.Branch]) throws {
            let content = try PullRequestUpdate(report: .init(branches: branches)).content()
            try store.take(PluginUpdate(role: "pulls", content: content), from: "github", name: "GitHub")
        }
        let pull = PullRequest(number: 7, title: "T", url: "https://github.com/o/r/pull/7", state: .open)
        try tell([.init(folder: folder, name: "feature", isPushed: true, answer: .init(pull: pull, asked: Date()))])
        #expect(store.git["pane-1"]?.pull == pull)
        // Not asked about yet, which says nothing.
        try tell([])
        #expect(store.git["pane-1"]?.pull == pull)
        try tell([.init(folder: folder, name: "feature", isPushed: false)])
        #expect(store.git["pane-1"]?.pull == nil)
    }

    /// Trouble on the way to GitHub says nothing of the pull request. A note
    /// says what the user can do something about.
    @Test func aBranchKeepsItsPullRequestThroughTrouble() async throws {
        let repo = try await repository("kept")
        defer { try? FileManager.default.removeItem(at: repo) }
        try #require(await git(["remote", "add", "origin", "https://github.com/o/r.git"], in: repo.path) != nil)
        try #require(await git(["commit", "--quiet", "--allow-empty", "-m", "start"], in: repo.path) != nil)
        try #require(await git(["checkout", "--quiet", "-b", "feature"], in: repo.path) != nil)
        let trouble = OSAllocatedUnfairLock<FakeGitHub.Reply?>(initialState: nil)
        let gitHub = FakeGitHub { request in
            trouble.withLock { $0 } ?? FakeGitHub.batch(request) { _ in
                "{\"pullRequest\":\(FakeGitHub.pull(7)),\"pullRequests\":{\"nodes\":[\(FakeGitHub.pull(7))]}}"
            }
        }
        let store = AgentStore()
        store.connect(gitHub.client())
        store.apply(event("SessionStart", cwd: repo.path))
        try await wait { store.git["pane-1"]?.pull != nil }

        // Each look finds one more file, which says that git has answered; GitHub is asked after that.
        func look(_ files: Int, with reply: FakeGitHub.Reply, until done: () throws -> Bool = { true }) async throws -> Int? {
            trouble.withLock { $0 = reply }
            try Data().write(to: repo.appendingPathComponent("\(files).txt"))
            store.apply(event("Stop", cwd: repo.path))
            try await wait { store.git["pane-1"]?.files == files }
            try #require(store.git["pane-1"]?.files == files)
            let asked = gitHub.requests.count
            store.wokeUp()
            try await wait { gitHub.requests.count > asked }
            try await Task.sleep(for: .milliseconds(300))
            try await wait(until: done)
            return store.git["pane-1"]?.pull?.number
        }
        #expect(try await look(1, with: .init(isOffline: true)) == 7)
        #expect(try await look(2, with: .init(status: 429)) == 7)
        func agent() throws -> Agent { try #require(store.roster["pane-1"]) }
        #expect(try store.pullRefusals(for: agent()).isEmpty)
        let refused = "{\"message\":\"Resource protected by organization SAML enforcement.\"}"
        #expect(try await look(3, with: .init(status: 403, body: refused)) { try !store.pullRefusals(for: agent()).isEmpty } == 7)
        let refusal = try #require(store.pullRefusals(for: agent()).first)
        #expect(refusal.trouble.owner == "o")
        #expect(refusal.missed == [.init(url: "https://github.com/o/r/pull/7", owner: "o", repository: "o/r")])
        #expect(try store.signInNote(for: agent()) == nil)
        #expect(try await look(4, with: .init(status: 401)) {
            try store.signInNote(for: agent()) != nil && store.pullRefusals(for: agent()).isEmpty
        } == 7)
        #expect(try store.pullRefusals(for: agent()).isEmpty)
        #expect(try store.signInNote(for: agent()) != nil)
    }

    /// Issue 212: GitHub answers a moved repository's old URL with the new
    /// one. The sessions come from disk, one of them from before a `/clear`,
    /// with turns and without, and their files are corrected too.
    @Test(arguments: [true, false])
    func aMovedPullRequestIsListedOnceAsItStandsNow(hasTurns: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ttyrant-moved-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let gitHub = FakeGitHub(pulls: { request in
            [FakeGitHub.pull(Int(request["number"] ?? "") ?? 0, "MERGED", in: "new/r", title: "Now")]
        })
        func old(_ number: Int) -> String { "https://github.com/old/r/pull/\(number)" }
        func new(_ number: Int) -> String { "https://github.com/new/r/pull/\(number)" }

        let archive = folder.appendingPathComponent("turns")
        // Turns to save with the sessions, made by a roster as Claude's would be.
        func turns(_ session: String) -> [Agent.Turn] {
            guard hasTurns else { return [] }
            var roster = AgentRoster()
            for name in ["UserPromptSubmit", "Stop"] {
                var event = event(name, pane: "x")
                event.sessionID = session
                event.prompt = "go"
                roster.apply(event)
            }
            return roster["x"]?.turns ?? []
        }
        try TurnArchive(
            sessionID: "s1", transcriptPath: nil, turns: turns("s1"), pullRequests: [old(1), old(2), new(1)],
            pullRequestTitles: [old(1): "Then"], openedPullRequests: [old(1): true, old(2): false, new(1): false]
        ).save(in: archive)
        try TurnArchive(
            sessionID: "s2", transcriptPath: nil, turns: turns("s2"), pullRequests: [old(3)], openedPullRequests: [old(3): true]
        ).save(in: archive)

        let store = AgentStore(archive: archive)
        store.connect(gitHub.client())
        func start(_ session: String, _ reason: String) {
            var event = event("SessionStart", pane: "p")
            event.sessionID = session
            event.reason = reason
            store.apply(event)
        }
        start("s1", "resume")
        try await wait { store.roster["p"]?.pullRequests.isEmpty == false }
        // GitHub's answer about the first may come before the `/clear` or after it.
        start("s2", "clear")
        try await wait { store.pulls[new(1)] != nil && store.pulls[new(2)] != nil && store.pulls[new(3)] != nil }

        let agent = try #require(store.roster["p"])
        #expect(agent.pullRequests == [new(3)])
        #expect(agent.earlierPullRequests == [new(1), new(2)])
        #expect(Set(store.pulls.keys) == [new(1), new(2), new(3)])
        #expect(store.pulls.values.allSatisfy { $0.state == .merged })

        store.saveNow(synchronously: true)
        let first = try #require(TurnArchive.load(sessionID: "s1", from: archive))
        #expect(first.turns.isEmpty == !hasTurns)
        #expect(first.pullRequests == [new(1), new(2)])
        #expect(first.openedPullRequests == [new(1): true, new(2): false])
        let second = try #require(TurnArchive.load(sessionID: "s2", from: archive))
        #expect(second.pullRequests == [new(3)])
        #expect(second.openedPullRequests == [new(3): true])
    }

    /// What the user cleared from before a `/clear` is listed again once its
    /// session was resumed and another `/clear` came, with turns or without.
    @Test(arguments: [true, false])
    func hiddenPullRequestsAreBackOnceTheirSessionWasResumed(hasTurns: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ttyrant-hidden-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = "https://github.com/o/r/pull/7"
        // Not signed in: nothing is asked of GitHub.
        func open() -> AgentStore { AgentStore(archive: folder) }
        func start(_ session: String, _ reason: String, in store: AgentStore) {
            var event = event("SessionStart", pane: "p")
            event.sessionID = session
            event.reason = reason
            store.apply(event)
        }
        try TurnArchive(sessionID: "s1", transcriptPath: nil, turns: [], pullRequests: [url]).save(in: folder)

        let first = open()
        start("s1", "resume", in: first)
        try await wait { first.roster["p"]?.pullRequests == [url] }
        if hasTurns {
            for name in ["UserPromptSubmit", "Stop"] {
                var event = event(name, pane: "p")
                event.sessionID = "s1"
                event.prompt = "go"
                first.apply(event)
            }
        }
        start("s2", "clear", in: first)
        #expect(first.roster["p"]?.earlierPullRequests == [url])
        var done = AgentPulls()
        done.earlier = [PullRequest(number: 1, title: "", url: url, state: .merged)]
        first.clearDone(SessionWork(agent: try #require(first.roster["p"]), pulls: done), paneID: "p")
        #expect(first.roster["p"]?.earlierPullRequests == [])
        first.saveNow(synchronously: true)
        let saved = try #require(TurnArchive.load(sessionID: "s1", from: folder))
        #expect(saved.turns.isEmpty == !hasTurns)
        #expect(saved.pullRequests == [url])
        // As 0.4.2 saved it.
        let file = folder.appendingPathComponent("s1.json")
        var object = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        object["hiddenPullRequests"] = [url]
        try JSONSerialization.data(withJSONObject: object).write(to: file)

        let second = open()
        start("s1", "resume", in: second)
        try await wait { second.roster["p"]?.pullRequests == [url] }
        start("s3", "clear", in: second)
        #expect(second.roster["p"]?.earlierPullRequests == [url])
    }

    /// What the user removed is saved with its session, with turns or
    /// without, and is still gone once the session is resumed.
    @Test(arguments: [true, false])
    func removedPullRequestsStayRemovedAcrossARelaunch(hasTurns: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ttyrant-removed-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = "https://github.com/o/r/pull/7", other = "https://github.com/o/r/pull/8"
        // Not signed in: nothing is asked of GitHub.
        func open() -> AgentStore { AgentStore(archive: folder) }
        func apply(_ name: String, _ reason: String? = nil, in store: AgentStore) {
            var event = event(name, pane: "p")
            event.sessionID = "s1"
            event.reason = reason
            event.prompt = "go"
            store.apply(event)
        }
        try TurnArchive(sessionID: "s1", transcriptPath: nil, turns: [], pullRequests: [url, other]).save(in: folder)

        let first = open()
        apply("SessionStart", "resume", in: first)
        try await wait { first.roster["p"]?.listedPullRequests == [url, other] }
        if hasTurns { for name in ["UserPromptSubmit", "Stop"] { apply(name, in: first) } }
        first.remove(pullRequest: url, earlier: false, paneID: "p")
        #expect(first.roster["p"]?.listedPullRequests == [other])
        first.saveNow(synchronously: true)
        let saved = try #require(TurnArchive.load(sessionID: "s1", from: folder))
        #expect(saved.turns.isEmpty == !hasTurns)
        #expect(saved.removedPullRequests == [url])

        let second = open()
        apply("SessionStart", "resume", in: second)
        try await wait { second.roster["p"]?.pullRequests == [url, other] }
        #expect(second.roster["p"]?.listedPullRequests == [other])
    }

    /// One that merges stays with its session, and is folded and can be cleared after a `/clear`.
    @Test func aPullRequestThatMergesIsFoldedAfterAClear() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ttyrant-fold-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let state = OSAllocatedUnfairLock(initialState: "OPEN")
        let gitHub = FakeGitHub(pulls: { _ in [FakeGitHub.pull(7, state.withLock { $0 })] })
        let url = "https://github.com/o/r/pull/7"
        let archive = folder.appendingPathComponent("turns")
        try TurnArchive(sessionID: "s1", transcriptPath: nil, turns: [], pullRequests: [url]).save(in: archive)
        let store = AgentStore(archive: archive)
        store.connect(gitHub.client())
        var start = event("SessionStart", pane: "p")
        start.sessionID = "s1"
        start.reason = "resume"
        store.apply(start)
        func work() throws -> SessionWork {
            let agent = try #require(store.roster["p"])
            return SessionWork(
                agent: agent,
                pulls: AgentPulls(
                    session: agent.listedPullRequests, earlier: agent.earlierPullRequests, branch: nil, known: store.pulls))
        }
        try await wait { (try? work().pulls.count) == 1 }
        #expect(try work().donePulls.isEmpty)
        state.withLock { $0 = "MERGED" }
        store.checkPulls(pane: "p")
        try await wait { (try? work().donePulls.count) == 1 }
        #expect(try work().pulls.isEmpty && !work().hasEarlier)
        store.clearDone(try work(), paneID: "p")
        #expect(try work().donePulls.count == 1)
        start.sessionID = "s2"
        start.reason = "clear"
        store.apply(start)
        #expect(try work().donePulls.isEmpty && work().earlierPulls.count == 1)
        store.clearDone(try work(), paneID: "p")
        #expect(try !work().hasEarlier)
        store.undoClearingDone(paneID: "p")
        #expect(try work().earlierPulls.count == 1)
        store.remove(pullRequest: url, earlier: true, paneID: "p")
        #expect(try !work().hasEarlier)
    }

    /// What was opened in one agent's detail is still open after a look at another's, until a `/clear`.
    @Test func openedRowsStayOpenUntilAClear() throws {
        let store = AgentStore()
        func start(_ session: String, _ pane: String, _ reason: String) {
            var event = event("SessionStart", pane: pane)
            event.sessionID = session
            event.reason = reason
            store.apply(event)
        }
        func isOpen(_ pane: String, _ rows: DetailFold.Rows = .earlier) throws -> Bool {
            store.isOpen(rows, of: try #require(store.roster[pane])).wrappedValue
        }
        start("s1", "p", "startup")
        start("s2", "q", "startup")
        store.isOpen(.earlier, of: try #require(store.roster["p"])).wrappedValue = true
        store.isOpen(.mentioned, of: try #require(store.roster["q"])).wrappedValue = true
        #expect(try isOpen("p") && isOpen("q", .mentioned))
        #expect(try !isOpen("p", .mentioned) && !isOpen("q"))
        store.isOpen(.mentioned, of: try #require(store.roster["q"])).wrappedValue = false
        #expect(try isOpen("p") && !isOpen("q", .mentioned))
        start("s3", "p", "clear")
        #expect(try !isOpen("p"))
    }

    /// With no event of its agent, and nothing of it on screen.
    @Test func anIdleAgentsPullRequestIsKeptCurrent() async throws {
        let state = OSAllocatedUnfairLock(initialState: "OPEN")
        let gitHub = FakeGitHub(pulls: { _ in [FakeGitHub.pull(7, state.withLock { $0 })] })
        let store = AgentStore()
        store.connect(gitHub.client()) { $0.settled = 0.05 }
        let url = "https://github.com/o/r/pull/7"
        store.apply(opening(url, event("PostToolUse", pane: "p")))
        store.apply(event("Stop", pane: "p"))
        try await wait { store.pulls[url]?.state == .open }
        state.withLock { $0 = "MERGED" }
        try await wait { store.pulls[url]?.state == .merged }
    }

    @Test func anExistingWorktreeChangedFromTheMainCheckoutIsFound() async throws {
        let repo = try await repository("main")
        defer { try? FileManager.default.removeItem(at: repo) }
        try "a\n".write(to: repo.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try #require(await git(["add", "."], in: repo.path) != nil)
        try #require(await git(["commit", "--quiet", "-m", "start"], in: repo.path) != nil)
        let other = repo.deletingLastPathComponent().appendingPathComponent(repo.lastPathComponent + "-other")
        defer { try? FileManager.default.removeItem(at: other) }
        try #require(await git(["worktree", "add", "--quiet", "-b", "other", other.path], in: repo.path) != nil)
        // Work in it from before the turn: not the turn's.
        try "a\nold\n".write(to: other.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)

        let store = AgentStore()
        store.apply(event("UserPromptSubmit", cwd: repo.path))
        try await wait { store.roster["pane-1"]?.turns.last?.looked == true }
        // Named in a command, from the main checkout.
        var command = event("PreToolUse", cwd: repo.path, tool: "Bash", detail: "echo new >> ...")
        command.toolInput = "echo new >> ../\(other.lastPathComponent)/a.txt"
        store.apply(command)
        try "a\nold\nnew\n".write(to: other.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        store.apply(event("Stop", cwd: repo.path))
        try await wait { store.roster["pane-1"]?.turns.last?.parts.allSatisfy { $0.files != nil } == true }

        let turn = try #require(store.roster["pane-1"]?.turns.last)
        let changed = try #require(turn.parts.first { $0.root.hasSuffix("-other") })
        #expect(changed.files == [GitSnapshot.File(path: "a.txt", added: 1, deleted: 0)])
    }

    /// A repository on `trunk` with a worktree beside it for each of `names`,
    /// on a branch of that name.
    private func repository(withWorktrees names: [String]) async throws -> (repo: URL, tree: (String) -> URL) {
        let repo = try await repository("main")
        try #require(await git(["checkout", "--quiet", "-b", "trunk"], in: repo.path) != nil)
        try "a\n".write(to: repo.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try #require(await git(["add", "."], in: repo.path) != nil)
        try #require(await git(["commit", "--quiet", "-m", "start"], in: repo.path) != nil)
        let tree = { (name: String) in URL(fileURLWithPath: repo.path + "-" + name) }
        for name in names {
            try #require(await git(["worktree", "add", "--quiet", "-b", name, tree(name).path], in: repo.path) != nil)
        }
        return (repo, tree)
    }

    private func bash(_ command: String, cwd: String) -> AgentEvent {
        var event = event("PreToolUse", cwd: cwd, tool: "Bash", detail: command)
        event.toolInput = command
        return event
    }

    /// One session did the work in a worktree and was quit. A new one, which was never in that tree,
    /// only opens the pull request from it. What opens one is listed by a plugin that has pull requests:
    /// with none that is on, the app knows of no such command.
    @Test(arguments: [true, false]) func aSessionThatOnlyOpensAPullRequestFromATreeHasItNoted(pluginIsOn: Bool) async throws {
        let names = ["done", "mentioned", "first", "second"]
        let (repo, tree) = try await repository(withWorktrees: names)
        defer { for url in [repo] + names.map(tree) { try? FileManager.default.removeItem(at: url) } }
        let store = AgentStore()
        store.set(pullPlugins: pluginIsOn ? ["host"] : [], commands: pluginIsOn ? [["gh", "pr", "create"]] : [])
        func name(_ of: String) -> String { tree(of).lastPathComponent }
        func worked() -> [String] {
            (store.roster["pane-1"]?.worktrees ?? []).map { ($0 as NSString).lastPathComponent }
        }
        /// A commit there, which is the app's own to know: all that came before it has been looked at by then.
        func commit(in tree: String) async throws {
            store.apply(bash("git -C ../\(name(tree)) commit -am x", cwd: repo.path))
            try await wait { worked().last == name(tree) }
        }
        store.apply(event("UserPromptSubmit", cwd: repo.path))
        try await wait { store.roster["pane-1"]?.turns.last?.looked == true }

        // Only named in a text.
        store.apply(bash("echo 'cd ../\(name("mentioned")) && gh pr create' > notes.txt", cwd: repo.path))
        try await commit(in: "first")
        #expect(worked() == [name("first")])

        store.apply(bash("cd ../\(name("done")) && gh pr create --fill", cwd: repo.path))
        try await commit(in: "second")
        #expect(worked() == (pluginIsOn ? [name("first"), name("done"), name("second")] : [name("first"), name("second")]))
    }

    /// Issue 468: the session never leaves the main checkout, and works in
    /// worktrees by their paths.
    @Test func gitIsAskedAboutTheWorktreeAnAgentWorksInLast() async throws {
        let (repo, tree) = try await repository(withWorktrees: ["one", "two", "read"])
        defer { for url in [repo] + ["one", "two", "read"].map(tree) { try? FileManager.default.removeItem(at: url) } }
        let store = AgentStore()
        func branch() -> String? { store.git["pane-1"]?.branch }
        func name(_ of: String) -> String { tree(of).lastPathComponent }
        // By name: git spells the temporary folder's path its own way.
        func worked() -> [String] {
            (store.roster["pane-1"]?.worktrees ?? []).map { ($0 as NSString).lastPathComponent }
        }
        func edit(_ name: String) {
            store.apply(event("PreToolUse", cwd: repo.path, tool: "Edit", detail: tree(name).path + "/a.txt"))
        }
        store.apply(event("UserPromptSubmit", cwd: repo.path))
        try await wait { store.roster["pane-1"]?.turns.last?.looked == true && branch() != nil }
        #expect(branch() == "trunk")

        edit("one")
        try await wait { branch() == "one" }
        #expect(branch() == "one")
        #expect(store.git["pane-1"]?.worktree == tree("one").lastPathComponent)
        store.apply(bash("git -C ../\(tree("two").lastPathComponent) commit -am x", cwd: repo.path))
        try await wait { branch() == "two" }
        #expect(branch() == "two")
        // Back to a folder it has written in this turn.
        edit("two")
        edit("one")
        try await wait { worked().last == name("one") && branch() == "one" }
        #expect(branch() == "one")

        // Reading another, writing in the main checkout and a new turn there change nothing.
        store.apply(bash("git -C ../\(tree("read").lastPathComponent) log", cwd: repo.path))
        store.apply(event("PreToolUse", cwd: repo.path, tool: "Edit", detail: repo.path + "/a.txt"))
        store.apply(event("Stop", cwd: repo.path))
        store.apply(event("UserPromptSubmit", cwd: repo.path))
        try await wait { store.roster["pane-1"]?.turns.last?.looked == true }
        #expect(worked() == [name("two"), name("one")])

        // Gone once merged: the one before it, then the directory.
        for (gone, left) in [("one", "two"), ("two", "trunk")] {
            try #require(await git(["worktree", "remove", "--force", tree(gone).path], in: repo.path) != nil)
            store.apply(event("Stop", cwd: repo.path))
            try await wait { branch() == left }
            #expect(branch() == left)
            store.apply(event("UserPromptSubmit", cwd: repo.path))
        }
    }

    /// A worktree is where an agent works until its own directory moves to
    /// another repository, and again once it is back.
    @Test func anAgentThatMovesToAnotherRepositoryLeavesItsWorktree() async throws {
        let (repo, tree) = try await repository(withWorktrees: ["one"])
        let other = try await repository("other")
        defer { for url in [repo, tree("one"), other] { try? FileManager.default.removeItem(at: url) } }
        let store = AgentStore()
        func current() -> String? { store.roster["pane-1"]?.currentWorktree.map { ($0 as NSString).lastPathComponent } }
        let one = tree("one").lastPathComponent
        func edit(from cwd: URL) {
            store.apply(event("PreToolUse", cwd: cwd.path, tool: "Edit", detail: tree("one").path + "/a.txt"))
        }
        store.apply(event("UserPromptSubmit", cwd: repo.path))
        edit(from: repo)
        try await wait { current() == one }
        #expect(current() == one)

        store.apply(event("PostToolUse", cwd: other.path))
        try await wait { current() == nil }
        #expect(current() == nil)
        // A `cd` that is reset after the command was no move.
        store.apply(event("PostToolUse", cwd: repo.path))
        try await wait { current() == one }
        #expect(current() == one)

        // Writing in the worktree from the other repository is work there.
        store.apply(event("PostToolUse", cwd: other.path))
        try await wait { current() == nil }
        edit(from: other)
        try await wait { current() == one }
        #expect(current() == one)
    }

    /// The worktree a session is resumed in comes before those it worked in
    /// before, and a repository without one before those of another.
    @Test func aResumedSessionIsWhereItIsResumed() async throws {
        let (repo, tree) = try await repository(withWorktrees: ["one", "two"])
        let other = try await repository("other")
        defer { for url in [repo, tree("one"), tree("two"), other] { try? FileManager.default.removeItem(at: url) } }
        let store = AgentStore()
        func current() -> String? { store.roster["pane-1"]?.currentWorktree.map { ($0 as NSString).lastPathComponent } }
        func resume(in directory: URL) {
            var start = event("SessionStart", cwd: directory.path)
            start.reason = "resume"
            store.apply(start)
        }
        store.apply(event("UserPromptSubmit", cwd: repo.path))
        store.apply(event("PreToolUse", cwd: repo.path, tool: "Edit", detail: tree("one").path + "/a.txt"))
        try await wait { current() == tree("one").lastPathComponent }
        #expect(current() == tree("one").lastPathComponent)

        resume(in: tree("two"))
        try await wait { current() == tree("two").lastPathComponent }
        #expect(current() == tree("two").lastPathComponent)
        resume(in: other)
        try await wait { current() == nil }
        #expect(current() == nil)
        // From the main checkout, it goes on in its worktree.
        resume(in: repo)
        try await wait { current() == tree("two").lastPathComponent }
        #expect(current() == tree("two").lastPathComponent)
    }

    /// A submodule is a repository of its own, also inside a linked worktree.
    @Test func aRepositoryIsToldFromItsFolders() throws {
        let base = try realTemporaryDirectory().appendingPathComponent("ttyrant-repository-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        func folder(_ path: String, link: String? = nil) throws -> String {
            let folder = base.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            if let link {
                try "gitdir: \(link)\n".write(to: folder.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
            }
            return folder.path
        }
        _ = try folder("app/.git/worktrees/b7/modules/lib")
        let main = GitSnapshot.repository(of: try folder("app/Sources"))
        #expect(main?.hasSuffix("/app/.git") == true)
        let linked = try folder("app-b7", link: base.path + "/app/.git/worktrees/b7")
        #expect(GitSnapshot.repository(of: linked) == main)
        #expect(GitSnapshot.repository(of: try folder("app-b8", link: "../app/.git/worktrees/b8")) == main)
        let module = try folder("app-b7/lib", link: "../../app/.git/worktrees/b7/modules/lib")
        #expect(GitSnapshot.repository(of: module)?.hasSuffix("/modules/lib") == true)
        #expect(GitSnapshot.repository(of: try folder("plain")) == nil)
    }

    /// Changed by shell commands alone, with nothing committed yet.
    @Test func gitIsAskedAboutAWorktreeTheAgentMakes() async throws {
        let (repo, tree) = try await repository(withWorktrees: [])
        defer { for url in [repo, tree("made")] { try? FileManager.default.removeItem(at: url) } }
        let store = AgentStore()
        store.apply(event("UserPromptSubmit", cwd: repo.path))
        try await wait { store.roster["pane-1"]?.turns.last?.looked == true }
        store.apply(bash("git worktree add -b made ../\(tree("made").lastPathComponent)", cwd: repo.path))
        try #require(await git(["worktree", "add", "--quiet", "-b", "made", tree("made").path], in: repo.path) != nil)
        store.apply(event("Stop", cwd: repo.path))
        try await wait { store.git["pane-1"]?.branch == "made" }
        #expect(store.git["pane-1"]?.branch == "made")
    }

    /// A subagent in a worktree of its own does not take the session there;
    /// one that writes in the session's does.
    @Test func aSubagentsOwnWorktreeIsNotWhereTheSessionWorks() async throws {
        let (repo, tree) = try await repository(withWorktrees: ["own", "shared"])
        defer { for url in [repo, tree("own"), tree("shared")] { try? FileManager.default.removeItem(at: url) } }
        let store = AgentStore()
        store.apply(event("UserPromptSubmit", cwd: repo.path))
        for (cwd, name) in [(tree("own").path, "own"), (repo.path, "shared")] {
            var edit = event("PreToolUse", cwd: cwd, tool: "Edit", detail: tree(name).path + "/a.txt")
            edit.subagentID = "sub"
            store.apply(edit)
        }
        try await wait { store.roster["pane-1"]?.worktrees.isEmpty == false }
        #expect(store.roster["pane-1"]?.worktrees.map { ($0 as NSString).lastPathComponent } == [tree("shared").lastPathComponent])
    }

    @Test func theWorktreeAnAgentWorksInComesBackWhenItsSessionResumes() async throws {
        let (repo, tree) = try await repository(withWorktrees: ["one"])
        let archive = URL(fileURLWithPath: repo.path + "-turns")
        defer { for url in [repo, tree("one"), archive] { try? FileManager.default.removeItem(at: url) } }
        func apply(_ name: String, _ reason: String? = nil, edits path: String? = nil, to store: AgentStore) {
            var event = event(name, cwd: repo.path, tool: path.map { _ in "Edit" }, detail: path)
            event.sessionID = "s1"
            event.reason = reason
            store.apply(event)
        }
        let first = AgentStore(archive: archive)
        apply("SessionStart", "startup", to: first)
        apply("UserPromptSubmit", to: first)
        apply("PreToolUse", edits: tree("one").path + "/a.txt", to: first)
        try await wait { first.git["pane-1"]?.branch == "one" }
        first.saveNow(synchronously: true)

        let second = AgentStore(archive: archive)
        apply("SessionStart", "resume", to: second)
        try await wait { second.git["pane-1"]?.branch == "one" }
        #expect(second.git["pane-1"]?.branch == "one")
    }

    @Test func turnsAreSavedBySessionAndComeBackWhenItResumes() async throws {
        let repo = try await repository("saved")
        let archive = repo.deletingLastPathComponent().appendingPathComponent(repo.lastPathComponent + "-turns")
        defer {
            try? FileManager.default.removeItem(at: repo)
            try? FileManager.default.removeItem(at: archive)
        }

        var start = event("SessionStart", cwd: repo.path)
        start.sessionID = "s1"
        start.reason = "startup"
        var prompt = event("UserPromptSubmit", cwd: repo.path)
        prompt.sessionID = "s1"
        var stop = event("Stop", cwd: repo.path)
        stop.sessionID = "s1"

        let first = AgentStore(archive: archive)
        first.apply(start)
        first.apply(prompt)
        try await wait { first.roster["pane-1"]?.turns.last?.looked == true }
        try "made\n".write(to: repo.appendingPathComponent("made.txt"), atomically: true, encoding: .utf8)
        first.apply(stop)
        try await wait { first.roster["pane-1"]?.turns.last?.parts.first?.files != nil }
        let id = try #require(first.roster["pane-1"]?.turns.last?.id)
        first.mark(turn: id, reviewed: true, paneID: "pane-1")
        first.saveNow(synchronously: true)

        // The app again, the session resumed in the same pane.
        let second = AgentStore(archive: archive)
        var resume = event("SessionStart", cwd: repo.path)
        resume.sessionID = "s1"
        resume.reason = "resume"
        second.apply(resume)
        try await wait { second.roster["pane-1"]?.turns.isEmpty == false }
        let turn = try #require(second.roster["pane-1"]?.turns.last)
        #expect(turn.prompt == "go")
        #expect(turn.reviewed)
        #expect(turn.parts.first?.files?.map(\.path) == ["made.txt"])
    }

    /// As with every `claude -p`, and when Claude is quit or its pane closed while it works.
    @Test(arguments: ["Stop", "SessionEnd", "forget"])
    func theLastTurnIsSavedWhenClaudeIsGoneAtOnce(after end: String) async throws {
        let repo = try await repository("gone")
        let archive = repo.deletingLastPathComponent().appendingPathComponent(repo.lastPathComponent + "-turns")
        defer {
            try? FileManager.default.removeItem(at: repo)
            try? FileManager.default.removeItem(at: archive)
        }
        let pane = PaneID()
        func send(_ name: String, _ reason: String? = nil, message: String? = nil, at date: Date = Date(), to store: AgentStore) {
            var event = AgentEvent(paneID: pane.rawValue.uuidString, name: name)
            (event.directory, event.sessionID, event.reason, event.lastMessage) = (repo.path, "s1", reason, message)
            if name == "UserPromptSubmit" { event.prompt = "go" }
            store.apply(event, at: date)
        }
        func saved() -> Agent.Turn? { TurnArchive.load(sessionID: "s1", from: archive)?.turns.first }

        let store = AgentStore(archive: archive)
        // Saved turns are told apart by the second they began in.
        let began = Date(timeIntervalSinceNow: -60)
        send("SessionStart", "startup", at: began, to: store)
        send("UserPromptSubmit", at: began, to: store)
        try await wait { store.roster[pane.rawValue.uuidString]?.turns.last?.looked == true }
        store.saveNow(synchronously: true)
        #expect(saved()?.isRunning == true)
        try "made\n".write(to: repo.appendingPathComponent("made.txt"), atomically: true, encoding: .utf8)
        if end == "Stop" { send("Stop", message: "Done.", to: store) }
        if end == "forget" { store.forget(pane: pane) } else { send("SessionEnd", "other", to: store) }
        #expect(store.roster.agents.isEmpty)
        // Resumed at once, before git has looked.
        send("SessionStart", "resume", to: store)
        send("UserPromptSubmit", to: store)

        try await wait { saved()?.parts.first?.files?.map(\.path) == ["made.txt"] }
        let turn = try #require(saved())
        #expect(turn.end == (end == "Stop" ? .finished : .interrupted) && turn.message == (end == "Stop" ? "Done." : nil))
        #expect(turn.ended != nil)
        // The agent there now has them too, and its next save keeps them.
        try await wait {
            store.roster[pane.rawValue.uuidString]?.turns.first { $0.ended != nil }?.parts.first?.files?.map(\.path) == ["made.txt"]
        }
        store.saveNow(synchronously: true)
        let turns = try #require(TurnArchive.load(sessionID: "s1", from: archive)).turns
        #expect(turns.count == 2 && turns.first?.parts.first?.files?.map(\.path) == ["made.txt"])
    }

    /// Claude goes before the session's saved turns are back: they stay in the file.
    @Test func aSessionResumedForAMomentKeepsItsSavedTurns() async throws {
        let archive = FileManager.default.temporaryDirectory.appendingPathComponent("ttyrant-moment-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: archive) }
        var old = Agent.Turn(id: 1, prompt: "old", sessionID: "s1", started: Date(timeIntervalSinceNow: -600))
        (old.ended, old.end) = (old.started, .finished)
        try TurnArchive(sessionID: "s1", transcriptPath: nil, turns: [old], name: "Named", branches: ["b"]).save(in: archive)
        let store = AgentStore(archive: archive)
        for (name, reason) in [("SessionStart", "resume"), ("UserPromptSubmit", nil), ("Stop", nil), ("SessionEnd", "other")] {
            var event = event(name)
            (event.sessionID, event.reason) = ("s1", reason)
            store.apply(event)
        }
        func saved() -> TurnArchive? { TurnArchive.load(sessionID: "s1", from: archive) }
        try await wait { saved()?.turns.last?.prompt == "go" }
        #expect(saved()?.turns.map(\.prompt) == ["old", "go"])
        #expect(saved()?.name == "Named" && saved()?.branches == ["b"])
    }

    /// A last command that only pushes from a tree changes no file there.
    @Test(arguments: [true, false])
    func aWorktreeFoundOnceClaudeIsGoneIsTheSessions(resumes: Bool) async throws {
        let (repo, tree) = try await repository(withWorktrees: ["one"])
        let archive = URL(fileURLWithPath: repo.path + "-turns")
        defer { for url in [repo, tree("one"), archive] { try? FileManager.default.removeItem(at: url) } }
        let name = tree("one").lastPathComponent
        let store = AgentStore(archive: archive)
        func send(_ sent: AgentEvent, _ reason: String? = nil, at date: Date = Date()) {
            var sent = sent
            (sent.sessionID, sent.reason) = ("s1", reason)
            store.apply(sent, at: date)
        }
        func names(_ trees: [String]?) -> [String] { (trees ?? []).map { ($0 as NSString).lastPathComponent } }
        func turn() -> Agent.Turn? { store.roster["pane-1"]?.turns.first }
        send(event("SessionStart", cwd: repo.path), "startup")
        send(event("UserPromptSubmit", cwd: repo.path))
        try await wait { turn()?.looked == true }
        // Naming the tree touches it. Once git has looked, the turn's end finds nothing new.
        send(bash("ls ../\(name)", cwd: repo.path))
        try await wait { names(turn()?.parts.map(\.root)).contains(name) }
        send(event("PostToolUse", cwd: repo.path, tool: "Bash"), at: Date(timeIntervalSinceNow: AgentStore.snapshotInterval))
        try await wait { turn()?.parts.count == 2 && turn()?.parts.allSatisfy { $0.files != nil } == true }
        send(bash("git -C ../\(name) push", cwd: repo.path))
        send(event("Stop", cwd: repo.path))
        send(event("SessionEnd"), "other")
        if resumes { send(event("SessionStart", cwd: repo.path), "resume") }
        try await wait { names(TurnArchive.load(sessionID: "s1", from: archive)?.worktrees) == [name] }
        #expect(names(TurnArchive.load(sessionID: "s1", from: archive)?.worktrees) == [name])
        guard resumes else { return }
        try await wait { names(store.roster["pane-1"]?.worktrees) == [name] }
        send(event("UserPromptSubmit", cwd: repo.path))
        store.saveNow(synchronously: true)
        #expect(names(TurnArchive.load(sessionID: "s1", from: archive)?.worktrees) == [name])
    }

    @Test func aRemovedTurnLeavesItsSavedFile() async throws {
        let repo = try await repository("removed")
        let archive = repo.deletingLastPathComponent().appendingPathComponent(repo.lastPathComponent + "-turns")
        defer {
            try? FileManager.default.removeItem(at: repo)
            try? FileManager.default.removeItem(at: archive)
        }
        var start = event("SessionStart", cwd: repo.path)
        start.sessionID = "s1"
        var prompt = event("UserPromptSubmit", cwd: repo.path)
        prompt.sessionID = "s1"
        var stop = event("Stop", cwd: repo.path)
        stop.sessionID = "s1"
        let store = AgentStore(archive: archive)
        store.apply(start)
        for _ in 0..<2 {
            store.apply(prompt)
            store.apply(stop)
        }
        store.saveNow(synchronously: true)
        let turns = try #require(store.roster["pane-1"]?.turns)
        #expect(turns.count == 2)

        store.remove(turn: turns[0].id, paneID: "pane-1")
        #expect(store.roster["pane-1"]?.turns.map(\.id) == [turns[1].id])
        #expect(store.removedTurns.contains(.init(pane: "pane-1", session: "s1", started: turns[0].started)))
        store.saveNow(synchronously: true)
        #expect(TurnArchive.load(sessionID: "s1", from: archive)?.turns.map(\.id) == [turns[1].id])

        // With nothing else known of the session, its last turn takes the file with it.
        store.remove(turn: turns[1].id, paneID: "pane-1")
        try await wait { TurnArchive.load(sessionID: "s1", from: archive) == nil }
        #expect(TurnArchive.load(sessionID: "s1", from: archive) == nil)
    }

    /// Clearing every finished turn rewrites a session that keeps a running
    /// turn, and leaves one with none its pull requests and name alone.
    @Test func clearingFinishedTurnsLeavesTheSavedFilesAsThePanelShowsThem() async throws {
        let archive = FileManager.default.temporaryDirectory
            .appendingPathComponent("ttyrant-clear-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: archive) }
        let store = AgentStore(archive: archive)
        for (pane, session) in [("p", "s1"), ("q", "s2")] {
            for name in ["SessionStart", "UserPromptSubmit", "Stop", "UserPromptSubmit", "Stop", "UserPromptSubmit"] {
                var event = AgentEvent(paneID: pane, name: name)
                event.sessionID = session
                event.prompt = name == "UserPromptSubmit" ? "go" : nil
                store.apply(event)
            }
        }
        // q's last turn finishes, so its session is left with none.
        var stop = AgentEvent(paneID: "q", name: "Stop")
        stop.sessionID = "s2"
        store.apply(stop)
        store.saveNow(synchronously: true)
        let running = try #require(store.roster["p"]?.turns.last)
        #expect(running.isRunning)
        #expect(TurnArchive.load(sessionID: "s1", from: archive)?.turns.count == 3)
        #expect(TurnArchive.load(sessionID: "s2", from: archive)?.turns.count == 3)
        var withPulls = try #require(TurnArchive.load(sessionID: "s2", from: archive))
        withPulls.pullRequests = ["https://github.com/o/r/pull/7"]
        try withPulls.save(in: archive)

        #expect(store.removeFinishedTurns() == 5)
        #expect(store.roster["p"]?.turns.map(\.id) == [running.id])
        #expect(store.roster["q"]?.turns.isEmpty == true)
        #expect(store.removedTurns.count == 5)
        store.saveNow(synchronously: true)
        try await wait { TurnArchive.load(sessionID: "s2", from: archive)?.turns.isEmpty == true }
        #expect(TurnArchive.load(sessionID: "s2", from: archive)?.pullRequests == ["https://github.com/o/r/pull/7"])
        #expect(TurnArchive.load(sessionID: "s1", from: archive)?.turns.map(\.prompt) == ["go"])
        #expect(TurnArchive.load(sessionID: "s1", from: archive)?.turns.first?.isRunning == true)
    }

    /// Brought back, turns are in their session's file again, and a review
    /// tab opened on one stays open.
    @Test func turnsBroughtBackAreSavedAgain() async throws {
        let archive = FileManager.default.temporaryDirectory
            .appendingPathComponent("ttyrant-undo-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: archive) }
        let store = AgentStore(archive: archive)
        for name in ["SessionStart", "UserPromptSubmit", "Stop", "UserPromptSubmit", "Stop"] {
            var event = AgentEvent(paneID: "p", name: name)
            event.sessionID = "s1"
            event.prompt = name == "UserPromptSubmit" ? "go" : nil
            store.apply(event)
        }
        let turns = try #require(store.roster["p"]?.turns)
        store.saveNow(synchronously: true)
        store.removeFinishedTurns(paneID: "p")
        store.saveNow(synchronously: true)
        #expect(TurnArchive.load(sessionID: "s1", from: archive) == nil)
        #expect(store.removedTurns.count == 2)

        store.undoClearingTurns(paneID: "p")
        #expect(store.roster["p"]?.turns == turns)
        #expect(store.removedTurns.isEmpty)
        store.saveNow(synchronously: true)
        #expect(TurnArchive.load(sessionID: "s1", from: archive)?.turns.map(\.id) == turns.map(\.id))
    }

    /// A background save of older turns landed after the save that came
    /// after it, and a turn lost its reviewed mark on disk.
    @Test func theLastSaveOfASessionIsTheOneThatStays() async throws {
        let repo = try await repository("order")
        let archive = repo.deletingLastPathComponent().appendingPathComponent(repo.lastPathComponent + "-turns")
        defer {
            try? FileManager.default.removeItem(at: repo)
            try? FileManager.default.removeItem(at: archive)
        }
        var start = event("SessionStart", cwd: repo.path)
        start.sessionID = "s1"
        var prompt = event("UserPromptSubmit", cwd: repo.path)
        prompt.sessionID = "s1"
        let store = AgentStore(archive: archive)
        store.apply(start)
        store.apply(prompt)
        let id = try #require(store.roster["pane-1"]?.turns.last?.id)
        for round in 0..<50 {
            store.mark(turn: id, reviewed: round % 2 == 0, paneID: "pane-1")
            store.saveNow()
            store.mark(turn: id, reviewed: round % 2 != 0, paneID: "pane-1")
            store.saveNow(synchronously: true)
            let saved = try #require(TurnArchive.load(sessionID: "s1", from: archive))
            #expect(saved.turns.last?.reviewed == (round % 2 != 0), "round \(round)")
        }
    }

    @Test func theLastOfABurstOfEditsShowsWithoutWaitingForTheTurnToEnd() async throws {
        let repo = try await repository("burst")
        defer { try? FileManager.default.removeItem(at: repo) }
        let store = AgentStore()
        store.apply(event("UserPromptSubmit", cwd: repo.path))
        try await wait { store.roster["pane-1"]?.turns.last?.looked == true }
        for name in ["a.txt", "b.txt"] {
            let file = repo.appendingPathComponent(name)
            try "x\n".write(to: file, atomically: true, encoding: .utf8)
            store.apply(event("PostToolUse", cwd: repo.path, tool: "Write", detail: file.path))
        }
        // The second write came too soon to be looked at; the look put off
        // until the interval is up finds it, the turn still running.
        try await wait { store.roster["pane-1"]?.turns.last?.parts.first?.files?.count == 2 }
        let turn = try #require(store.roster["pane-1"]?.turns.last)
        #expect(turn.isRunning)
        #expect(turn.parts.first?.files?.map(\.path) == ["a.txt", "b.txt"])
    }

    @Test func aResumedSessionShowsItsModelAndContextWithoutAPrompt() async throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("ttyrant-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let transcript = scratch.appendingPathComponent("t.jsonl")
        let reply = #"{"type":"assistant","isSidechain":false,"message":{"model":"claude-opus-5-5","usage":{"input_tokens":2,"cache_creation_input_tokens":8,"cache_read_input_tokens":49990}}}"#
        try Data((reply + "\n").utf8).write(to: transcript)
        // What Claude gives a SessionStart hook on resume: no model, no window.
        let payload = """
            {"hook_event_name":"SessionStart","source":"resume","session_id":"s1","cwd":"\(scratch.path)",
             "transcript_path":"\(transcript.path)","context_tokens":50000}
            """
        let store = AgentStore()
        var changes = 0
        store.onChange = { changes += 1 }
        store.apply(try #require(AgentEvent(paneID: "p", payload: Data(payload.utf8))))
        await waitUntil { store.roster["p"]?.model != nil }
        #expect(store.roster["p"]?.model == "Opus 5.5")
        #expect(store.roster["p"]?.contextPercent == 25)
        #expect(changes >= 2)
    }

    /// The switch itself has the transcript read, which ends with the old model.
    @Test func aSwitchedModelStaysWhenTheTranscriptIsRead() async throws {
        let transcript = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).jsonl")
        let reply = #"{"type":"assistant","message":{"model":"claude-opus-5-5","usage":{"input_tokens":50000}}}"#
        try Data((reply + "\n").utf8).write(to: transcript)
        defer { try? FileManager.default.removeItem(at: transcript) }
        let store = AgentStore()
        let payload = """
            {"hook_event_name":"PostModelSwitch","session_id":"s1","transcript_path":"\(transcript.path)",
             "from_model":"claude-opus-5-5","to_model":"claude-fable-5-2","source":"command"}
            """
        store.apply(try #require(AgentEvent(paneID: "p", payload: Data(payload.utf8))))
        #expect(store.roster["p"]?.model == "Fable 5.2")
        // The tokens tell that it has been read.
        try await wait { store.roster["p"]?.contextTokens == 50000 }
        #expect(store.roster["p"]?.model == "Fable 5.2")
    }

    /// Claude may report a turn's end just before it writes the reply.
    @Test func aReplyWrittenAfterTheTurnsEndStillCounts() async throws {
        let transcript = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).jsonl")
        try Data().write(to: transcript)
        defer { try? FileManager.default.removeItem(at: transcript) }
        let store = AgentStore()
        for name in ["UserPromptSubmit", "Stop"] {
            var event = event(name, pane: "p")
            event.sessionID = "s1"
            event.transcriptPath = transcript.path
            store.apply(event)
        }
        try await Task.sleep(for: .milliseconds(100))
        #expect(store.roster["p"]?.contextTokens == nil)
        let reply = #"{"type":"assistant","message":{"model":"claude-opus-5-5","usage":{"input_tokens":2,"cache_read_input_tokens":49998}}}"#
        try Data((reply + "\n").utf8).write(to: transcript)
        try await wait { store.roster["p"]?.contextTokens == 50000 }
        #expect(store.roster["p"]?.contextTokens == 50000)
    }

    /// Claude makes the transcript, which has the name, just after it reports
    /// the first prompt. A long command or an open permission request then
    /// reports nothing more to read it at.
    @Test(arguments: [["PreToolUse"], ["PreToolUse", "PermissionRequest"]])
    func aSessionShowsItsNameDuringItsFirstTurn(events: [String]) async throws {
        let transcript = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: transcript) }
        let store = AgentStore()
        func apply(_ name: String) {
            var event = event(name, pane: "p")
            if name == "SessionStart" { event.reason = "startup" }
            event.sessionID = "s1"
            event.directory = "/tmp/sea"
            event.transcriptPath = transcript.path
            store.apply(event)
        }
        apply("SessionStart")
        apply("UserPromptSubmit")
        try await Task.sleep(for: .milliseconds(100))
        #expect(store.roster["p"]?.title == "sea")
        try Data((#"{"type":"custom-title","customTitle":"Feed the sharks","sessionId":"s1"}"# + "\n").utf8).write(to: transcript)
        for name in events { apply(name) }
        await waitUntil(every: .milliseconds(50)) { store.roster["p"]?.sessionName != nil }
        #expect(store.roster["p"]?.title == "Feed the sharks")
    }

    /// Claude may make up a title later than the looks after the prompt, and
    /// makes the transcript itself later when another hook on the prompt is
    /// slow. The next tool call shows the name, however soon it comes.
    @Test(arguments: [true, false])
    func aNameWrittenLongAfterThePromptShowsAtTheNextToolCall(hasTranscript: Bool) async throws {
        let transcript = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: transcript) }
        let store = AgentStore()
        let start = Date()
        func apply(_ name: String, after seconds: TimeInterval) {
            var event = event(name, pane: "p")
            event.sessionID = "s1"
            event.directory = "/tmp/sea"
            event.transcriptPath = transcript.path
            store.apply(event, at: start + seconds)
        }
        apply("SessionStart", after: 0)
        let mode = #"{"type":"mode"}"# + "\n"
        if hasTranscript { try Data(mode.utf8).write(to: transcript) }
        apply("UserPromptSubmit", after: 12)
        // The looks after the prompt end after 3 seconds.
        try await Task.sleep(for: .seconds(3.5))
        #expect(store.roster["p"]?.title == "sea")
        let title = hasTranscript
            ? #"{"type":"ai-title","aiTitle":"Feed the sharks"}"# : #"{"type":"custom-title","customTitle":"Feed the sharks"}"#
        try Data((mode + title + "\n").utf8).write(to: transcript)
        apply("PreToolUse", after: 19)
        await waitUntil(every: .milliseconds(50)) { store.roster["p"]?.sessionName != nil }
        #expect(store.roster["p"]?.title == "Feed the sharks")
    }

    @Test func aSessionThatGetsNoNameKeepsItsFoldersName() async throws {
        let transcript = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: transcript) }
        let store = AgentStore()
        for name in ["SessionStart", "UserPromptSubmit"] {
            var event = event(name, pane: "p")
            event.sessionID = "s1"
            event.directory = "/tmp/sea"
            event.transcriptPath = transcript.path
            store.apply(event)
        }
        try await Task.sleep(for: .milliseconds(100))
        let reply = #"{"type":"assistant","message":{"model":"claude-opus-5-5","usage":{"input_tokens":50000}}}"#
        try Data((reply + "\n").utf8).write(to: transcript)
        // The tokens tell that it has been read.
        try await wait { store.roster["p"]?.contextTokens == 50000 }
        #expect(store.roster["p"]?.contextTokens == 50000)
        #expect(store.roster["p"]?.title == "sea")
    }

    /// A compaction while Claude is idle has no later event to read it at.
    @Test func aCompactionWrittenAfterItsEventStillCounts() async throws {
        let transcript = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).jsonl")
        try Data().write(to: transcript)
        defer { try? FileManager.default.removeItem(at: transcript) }
        let store = AgentStore()
        var event = event("SessionStart", pane: "p")
        event.reason = "compact"
        event.sessionID = "s1"
        event.transcriptPath = transcript.path
        store.apply(event)
        try await Task.sleep(for: .milliseconds(100))
        #expect(store.roster["p"]?.compactions == 0)
        try Data((#"{"type":"system","subtype":"compact_boundary"}"# + "\n").utf8).write(to: transcript)
        try await wait { store.roster["p"]?.compactions == 1 }
        #expect(store.roster["p"]?.compactions == 1)
    }

    /// What only the hooks say goes into the usage by day, saved at quit.
    @Test func turnsAndTimeGoIntoTheUsageByDay() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("usage-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let usage = { UsageRecorder(file: folder.appendingPathComponent("usage.json"), transcripts: folder) }
        let store = AgentStore(usage: usage())
        for (name, tool) in [("UserPromptSubmit", nil), ("PermissionRequest", "Bash"), ("Stop", nil)] {
            var event = event(name, pane: "p")
            event.sessionID = "s1"
            event.toolName = tool
            store.apply(event)
        }
        store.saveNow(synchronously: true)
        let time = try #require(usage().current().days.values.first?["s1"]?.time)
        #expect(time.turns == 1)
        #expect(time.approvals == 1)
        #expect(time.working > 0)
        #expect(time.blocked > 0)
    }
}
