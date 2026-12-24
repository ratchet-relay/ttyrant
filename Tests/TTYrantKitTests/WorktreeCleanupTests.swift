import Foundation
import Testing
@testable import TTYrantKit

@Suite struct WorktreeCleanupTests {
    private let identity = ["-c", "user.name=T", "-c", "user.email=t@example.com"]

    /// A repository with one commit on `trunk`, in a directory of its own.
    private func repository() throws -> (base: URL, path: String) {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("ttyrant-cleanup-\(UUID().uuidString)").resolvingSymlinksInPath()
        let repo = base.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try git(["init", "--quiet", "--initial-branch=trunk"], in: repo.path)
        // Git names real paths; the temporary directory is behind a link.
        let top = try #require(Git.run(["rev-parse", "--show-toplevel"], in: repo.path))
        let path = String(decoding: top, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        try commit("first", file: "a.txt", in: path)
        return (URL(fileURLWithPath: path).deletingLastPathComponent(), path)
    }

    private func git(_ arguments: [String], in directory: String) throws {
        try #require(Git.run(identity + arguments, in: directory) != nil, "git \(arguments.joined(separator: " "))")
    }

    private func commit(_ message: String, file: String, in directory: String) throws {
        try "\(message)\n".write(toFile: directory + "/" + file, atomically: true, encoding: .utf8)
        try git(["add", file], in: directory)
        try git(["commit", "--quiet", "-m", message], in: directory)
    }

    private func worktree(_ branch: String, in repo: String) throws -> GitWorktree {
        let path = NewWorktree.directory(forBranch: branch, mainWorktree: repo)
        #expect(NewWorktree.create(branch: branch, at: path, from: "HEAD", in: repo) == nil)
        return try listed(path, in: repo)
    }

    private func listed(_ path: String, in repo: String) throws -> GitWorktree {
        let data = try #require(Git.run(["worktree", "list", "--porcelain", "-z"], in: repo))
        return try #require(GitWorktree.list(data).first { $0.path == path })
    }

    private func branches(in repo: String) -> String {
        Git.run(["branch", "--list"], in: repo).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    @Test func theMainWorkingTreeAndUnmergedOrDirtyOnesStay() throws {
        let (base, repo) = try repository()
        defer { try? FileManager.default.removeItem(at: base) }
        let main = try listed(repo, in: repo)
        #expect(WorktreeCleanup.plan(for: main, main: repo) == .refused("The main working tree stays."))

        var tree = try worktree("feature/7-do-it", in: repo)
        try commit("work", file: "b.txt", in: tree.path)
        tree = try listed(tree.path, in: repo)
        guard case .refused(let unmerged) = WorktreeCleanup.plan(for: tree, main: repo) else {
            Issue.record("an unmerged branch was offered")
            return
        }
        #expect(unmerged.contains("not merged"))

        try git(["merge", "--quiet", "--no-ff", "-m", "merge", "feature/7-do-it"], in: repo)
        try "stray\n".write(toFile: tree.path + "/stray.txt", atomically: true, encoding: .utf8)
        guard case .refused(let dirty) = WorktreeCleanup.plan(for: tree, main: repo) else {
            Issue.record("a working tree with changes was offered")
            return
        }
        #expect(dirty.contains("not committed"))
        #expect(FileManager.default.fileExists(atPath: tree.path))
    }

    @Test func aMergedWorkingTreeGoesWithItsBranch() throws {
        let (base, repo) = try repository()
        defer { try? FileManager.default.removeItem(at: base) }
        var tree = try worktree("feature/7-do-it", in: repo)
        try commit("work", file: "b.txt", in: tree.path)
        tree = try listed(tree.path, in: repo)
        try git(["merge", "--quiet", "--no-ff", "-m", "merge", "feature/7-do-it"], in: repo)

        guard case .ready(let plan) = WorktreeCleanup.plan(for: tree, main: repo) else {
            Issue.record("a merged branch was refused")
            return
        }
        #expect(plan.branch == "feature/7-do-it")
        #expect(plan.remoteTip == nil)

        // A commit made after the look keeps everything.
        try commit("more", file: "c.txt", in: tree.path)
        let moved = try #require(WorktreeCleanup.remove(plan, main: repo, deleteRemote: true))
        #expect(moved.contains("has changed"))
        #expect(FileManager.default.fileExists(atPath: tree.path))
        try git(["reset", "--quiet", "--hard", "HEAD~1"], in: tree.path)

        #expect(WorktreeCleanup.remove(plan, main: repo, deleteRemote: true) == nil)
        #expect(!FileManager.default.fileExists(atPath: tree.path))
        #expect(!branches(in: repo).contains("feature/7-do-it"))
        #expect(GitStatus.load(directory: repo)?.headName == "trunk")
    }

    @Test func squashedAndRebasedWorkCountsAsMerged() throws {
        let (base, repo) = try repository()
        defer { try? FileManager.default.removeItem(at: base) }
        let squashed = try worktree("feature/squashed", in: repo)
        try commit("one", file: "b.txt", in: squashed.path)
        try commit("two", file: "c.txt", in: squashed.path)
        let rebased = try worktree("feature/rebased", in: repo)
        try commit("three", file: "d.txt", in: rebased.path)
        try commit("four", file: "e.txt", in: rebased.path)
        #expect(!WorktreeCleanup.isMerged("feature/squashed", into: "trunk", in: repo))
        #expect(!WorktreeCleanup.isMerged("feature/rebased", into: "trunk", in: repo))

        try git(["merge", "--quiet", "--squash", "feature/squashed"], in: repo)
        try git(["commit", "--quiet", "-m", "squashed"], in: repo)
        #expect(WorktreeCleanup.isMerged("feature/squashed", into: "trunk", in: repo))
        #expect(!WorktreeCleanup.isMerged("feature/rebased", into: "trunk", in: repo))

        try git(["cherry-pick", "feature/rebased~1", "feature/rebased"], in: repo)
        #expect(WorktreeCleanup.isMerged("feature/rebased", into: "trunk", in: repo))

        // A squashed branch needs more than `git branch -d` to go.
        guard case .ready(let plan) = WorktreeCleanup.plan(for: try listed(squashed.path, in: repo), main: repo) else {
            Issue.record("a squashed branch was refused")
            return
        }
        #expect(WorktreeCleanup.remove(plan, main: repo, deleteRemote: false) == nil)
        #expect(!branches(in: repo).contains("feature/squashed"))
    }

    @Test func theBranchOnTheRemoteGoesOnlyWhenAsked() throws {
        let (base, repo) = try repository()
        defer { try? FileManager.default.removeItem(at: base) }
        let remote = base.appendingPathComponent("remote.git").path
        try git(["init", "--quiet", "--bare", "--initial-branch=trunk", remote], in: base.path)
        try git(["remote", "add", "origin", remote], in: repo)
        try git(["push", "--quiet", "-u", "origin", "trunk"], in: repo)
        try git(["remote", "set-head", "origin", "trunk"], in: repo)

        var tree = try worktree("feature/9-pushed", in: repo)
        try commit("work", file: "b.txt", in: tree.path)
        try git(["push", "--quiet", "-u", "origin", "feature/9-pushed"], in: tree.path)
        tree = try listed(tree.path, in: repo)
        // Merged on the remote only, as a pull request is.
        try git(["push", "--quiet", "origin", "feature/9-pushed:trunk"], in: repo)

        guard case .ready(let plan) = WorktreeCleanup.plan(for: tree, main: repo) else {
            Issue.record("a branch merged on the remote was refused")
            return
        }
        #expect(plan.base == "origin/trunk")
        #expect(plan.remoteTip == plan.tip)
        #expect(WorktreeCleanup.remove(plan, main: repo, deleteRemote: true) == nil)
        let heads = try #require(Git.run(["ls-remote", "--heads", "origin"], in: repo))
        #expect(!String(decoding: heads, as: UTF8.self).contains("feature/9-pushed"))
        #expect(String(decoding: heads, as: UTF8.self).contains("trunk"))
    }
}
