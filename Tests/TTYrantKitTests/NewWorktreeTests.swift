import Foundation
import Testing
@testable import TTYrantKit

@Suite struct NewWorktreeTests {
    @Test func theFolderIsBesideTheRepositoryAndNamedAfterTheBranch() {
        let main = "/work/ratchet-server"
        #expect(NewWorktree.folder(forBranch: "bugfix/267-hold-a-lost-copy", mainWorktree: main) == "/work/ratchet-server-b267")
        #expect(
            NewWorktree.folder(forBranch: "fix/correct-the-readme-build-steps", mainWorktree: main)
                == "/work/ratchet-server-correct-the-readme")
        #expect(NewWorktree.folder(forBranch: "Spike", mainWorktree: main) == "/work/ratchet-server-spike")
        #expect(NewWorktree.folder(forBranch: "", mainWorktree: main) == "/work/ratchet-server")
    }

    @Test func makesABranchInANewWorkingTreeAndLeavesTheMainOneAlone() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("ttyrant-worktree-\(UUID().uuidString)").resolvingSymlinksInPath()
        let repo = base.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try #require(Git.run(["init", "--quiet", "--initial-branch=trunk"], in: repo.path) != nil)
        try #require(
            Git.run(
                ["-c", "user.name=T", "-c", "user.email=t@example.com", "commit", "--quiet", "--allow-empty", "-m", "first"],
                in: repo.path) != nil)

        // No remote: a branch starts from where the repository is.
        #expect(NewWorktree.base(in: repo.path) == "HEAD")
        let path = NewWorktree.folder(forBranch: "feature/12-do-it", mainWorktree: repo.path)
        #expect(NewWorktree.create(branch: "feature/12-do-it", at: path, from: "HEAD", in: repo.path) == nil)

        let status = try #require(GitStatus.load(directory: path))
        #expect(status.headName == "feature/12-do-it")
        #expect(GitStatus.load(directory: repo.path)?.headName == "trunk")

        // The same again is refused, and says why.
        let refused = try #require(NewWorktree.create(branch: "feature/12-do-it", at: path, from: "HEAD", in: repo.path))
        #expect(refused.contains("already exists"))
        let taken = try #require(
            NewWorktree.create(branch: "feature/12-do-it", at: path + "-2", from: "HEAD", in: repo.path))
        #expect(taken.contains("already exists"))
        #expect(NewWorktree.create(branch: " ", at: path + "-3", from: "HEAD", in: repo.path) != nil)
    }
}
