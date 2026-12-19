import Foundation
import Testing
@testable import TTYrantKit

@Suite struct GitStatusTests {
    /// Entries as `-z` prints them: each ended by a NUL.
    private func nul(_ entries: [String]) -> Data {
        Data(entries.map { $0 + "\0" }.joined().utf8)
    }

    @Test func readsTheBranchAndItsDistanceFromUpstream() {
        let status = GitStatus(
            root: "/repo",
            porcelain: nul([
                "# branch.oid 449bce3d1f0a4b2c8e7f6a5d4c3b2a1908f7e6d5",
                "# branch.head feature/git-panel",
                "# branch.upstream origin/feature/git-panel",
                "# branch.ab +2 -3",
                "# stash 1",
            ]))
        #expect(status.branch == "feature/git-panel")
        #expect(status.headName == "feature/git-panel")
        #expect(status.upstream == "origin/feature/git-panel")
        #expect(status.ahead == 2)
        #expect(status.behind == 3)
        #expect(status.stashes == 1)
        #expect(status.files.isEmpty)
    }

    @Test func aDetachedHeadIsNamedByItsCommit() {
        let status = GitStatus(
            root: "/repo",
            porcelain: nul(["# branch.oid 449bce3d1f0a4b2c8e7f6a5d4c3b2a1908f7e6d5", "# branch.head (detached)"]))
        #expect(status.branch == nil)
        #expect(status.headName == "449bce3")
    }

    @Test func aRepositoryWithNoCommitStillHasABranch() {
        let status = GitStatus(root: "/repo", porcelain: nul(["# branch.oid (initial)", "# branch.head main"]))
        #expect(status.commit == nil)
        #expect(status.headName == "main")
    }

    @Test func sortsFilesIntoStagedChangedUntrackedAndConflicted() {
        let zeros = "100644 100644 100644 1111111 2222222"
        let status = GitStatus(
            root: "/repo",
            porcelain: nul([
                "# branch.head main",
                "1 M. N... \(zeros) Sources/staged.swift",
                "1 .M N... \(zeros) Sources/changed file.swift",
                "1 MM N... \(zeros) both.swift",
                "1 .D N... \(zeros) gone.swift",
                "2 R. N... \(zeros) R100 new name.swift",
                "old name.swift",
                "u UU N... 100644 100644 100644 100644 1111111 2222222 3333333 fight.swift",
                "? notes.txt",
            ]))
        #expect(status.stagedFiles.map(\.path) == ["Sources/staged.swift", "both.swift", "new name.swift"])
        #expect(status.changedFiles.map(\.path) == ["Sources/changed file.swift", "both.swift", "gone.swift"])
        #expect(status.untrackedFiles.map(\.path) == ["notes.txt"])
        #expect(status.conflicts.map(\.path) == ["fight.swift"])

        let renamed = status.files.first { $0.path == "new name.swift" }
        #expect(renamed?.staged == .renamed)
        #expect(renamed?.originalPath == "old name.swift")
        #expect(status.files.first { $0.path == "gone.swift" }?.unstaged == .deleted)
    }

    @Test func givesEachSideOfAFileItsOwnLineCounts() {
        let zeros = "100644 100644 100644 1111111 2222222"
        let status = GitStatus(
            root: "/repo",
            porcelain: nul([
                "1 MM N... \(zeros) both.swift",
                "1 .M N... \(zeros) image.png",
                "2 R. N... \(zeros) R090 new.swift",
                "old.swift",
            ]),
            unstagedNumstat: nul(["4\t1\tboth.swift", "-\t-\timage.png"]),
            stagedNumstat: nul(["10\t0\tboth.swift", "2\t3\t", "old.swift", "new.swift"]))
        let both = status.files[0]
        #expect(both.unstagedLines == GitLines(added: 4, deleted: 1))
        #expect(both.stagedLines == GitLines(added: 10, deleted: 0))
        // A binary file has no line counts.
        #expect(status.files[1].unstagedLines == GitLines(added: nil, deleted: nil))
        #expect(status.files[2].stagedLines == GitLines(added: 2, deleted: 3))
    }

    @Test func listsWorktreesWithTheirBranches() {
        let listed = GitWorktree.list(
            Data(
                [
                    "worktree /work/ttyrant", "HEAD 449bce3d1f0a4b2c8e7f6a5d4c3b2a1908f7e6d5", "branch refs/heads/main", "",
                    "worktree /work/ttyrant-git panel", "HEAD 1111111d1f0a4b2c8e7f6a5d4c3b2a1908f7e6d5",
                    "branch refs/heads/feature/git-panel", "locked needed", "",
                    "worktree /work/ttyrant-old", "HEAD 2222222d1f0a4b2c8e7f6a5d4c3b2a1908f7e6d5", "detached",
                    "prunable gitdir file points to non-existent location", "",
                ].map { $0 + "\0" }.joined().utf8))
        #expect(listed.map(\.path) == ["/work/ttyrant", "/work/ttyrant-git panel", "/work/ttyrant-old"])
        #expect(listed.map(\.name) == ["main", "feature/git-panel", "2222222"])
        #expect(listed.map(\.isLocked) == [false, true, false])
        #expect(listed.map(\.isPrunable) == [false, false, true])
    }

    @Test func aDirectoryBelongsToTheDeepestWorktreeHoldingIt() {
        let paths = ["/work/ttyrant", "/work/ttyrant-b12", "/work/ttyrant/.worktrees/inner"]
        #expect(GitWorktree.path(holding: "/work/ttyrant/Sources", among: paths) == "/work/ttyrant")
        #expect(GitWorktree.path(holding: "/work/ttyrant-b12", among: paths) == "/work/ttyrant-b12")
        #expect(
            GitWorktree.path(holding: "/work/ttyrant/.worktrees/inner/x", among: paths)
                == "/work/ttyrant/.worktrees/inner")
        #expect(GitWorktree.path(holding: "/elsewhere", among: paths) == nil)
    }

    @Test func aLinkedWorktreeKnowsItsSiblingsAndItsGitDirectories() throws {
        let made = FileManager.default.temporaryDirectory.appendingPathComponent("ttyrant-worktree-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: made) }
        // Git names real paths; the temporary directory is behind a link.
        let base = try #require(realpath(made.path, nil).map { String(cString: $0) })
        let repo = base + "/repo", linked = base + "/repo-side"
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try #require(Git.run(["init", "--quiet", "--initial-branch=trunk"], in: repo) != nil)
        let identity = ["-c", "user.name=Test", "-c", "user.email=test@example.invalid"]
        try #require(Git.run(identity + ["commit", "--quiet", "--allow-empty", "-m", "first"], in: repo) != nil)
        try #require(Git.run(["worktree", "add", "--quiet", "-b", "side", linked], in: repo) != nil)

        let status = try #require(GitStatus.load(directory: linked))
        #expect(status.root == linked)
        #expect(status.branch == "side")
        #expect(status.worktrees.map(\.path) == [repo, linked])
        #expect(status.worktrees.map(\.name) == ["trunk", "side"])
        // Its commits land in the main repository's git directory.
        #expect(status.gitDirectories.contains(repo + "/.git"))
        #expect(GitStatus.load(directory: repo)?.worktrees.count == 2)
    }

    @Test func loadsARealRepositoryAndNothingOutsideOne() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("ttyrant-git-\(UUID().uuidString)").resolvingSymlinksInPath()
        let repo = base.appendingPathComponent("repo")
        try FileManager.default.createDirectory(
            at: repo.appendingPathComponent("sub"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        // Above the repository there may be another one (a temporary
        // directory is not in one, but do not lean on it): only check inside.
        try #require(Git.run(["init", "--quiet", "--initial-branch=trunk"], in: repo.path) != nil)
        try Data("one\ntwo\n".utf8).write(to: repo.appendingPathComponent("tracked.txt"))
        try #require(Git.run(["add", "tracked.txt"], in: repo.path) != nil)
        try Data("new\n".utf8).write(to: repo.appendingPathComponent("sub/loose.txt"))

        // Asked from a subdirectory, it finds the top.
        let status = try #require(GitStatus.load(directory: repo.appendingPathComponent("sub").path))
        // Git names the real path; the temporary directory is behind a link.
        #expect(status.root == realpath(repo.path, nil).map { String(cString: $0) })
        #expect(status.branch == "trunk")
        #expect(status.gitDirectories.isEmpty)
        #expect(status.stagedFiles.map(\.path) == ["tracked.txt"])
        #expect(status.stagedFiles.first?.stagedLines == GitLines(added: 2, deleted: 0))
        #expect(status.untrackedFiles.map(\.path) == ["sub/"])
    }
}
