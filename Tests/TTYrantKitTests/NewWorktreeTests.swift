import Foundation
import Testing
@testable import TTYrantKit

@Suite struct NewWorktreeTests {
    @Test func theDirectoryIsBesideTheRepositoryAndNamedAfterTheBranch() {
        let main = "/work/ratchet-server"
        #expect(NewWorktree.directory(forBranch: "spike", mainWorktree: main) == "/work/ratchet-server-spike")
        #expect(
            NewWorktree.directory(forBranch: "bugfix/267-hold-a-lost-copy", mainWorktree: main)
                == "/work/ratchet-server-bugfix-267-hold-a-lost-copy")
        #expect(NewWorktree.directory(forBranch: "spike", mainWorktree: main, in: "/trees") == "/trees/ratchet-server-spike")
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
        let path = NewWorktree.directory(forBranch: "feature/12-do-it", mainWorktree: repo.path)
        #expect(NewWorktree.create(branch: "feature/12-do-it", at: path, from: "HEAD", in: repo.path) == nil)

        let status = try #require(GitStatus.load(directory: path))
        #expect(status.headName == "feature/12-do-it")
        #expect(GitStatus.load(directory: repo.path)?.headName == "trunk")

        // From either working tree, the main one is found; outside, none is.
        // Git names it with /private/var, not /var.
        let main = try #require(repo.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath)
        #expect(NewWorktree.mainWorktree(of: repo.path) == main)
        #expect(NewWorktree.mainWorktree(of: path) == main)
        #expect(NewWorktree.mainWorktree(of: base.path) == nil)

        // The same again is refused, and says why.
        let refused = try #require(NewWorktree.create(branch: "feature/12-do-it", at: path, from: "HEAD", in: repo.path))
        #expect(refused.contains("already exists"))
        let taken = try #require(
            NewWorktree.create(branch: "feature/12-do-it", at: path + "-2", from: "HEAD", in: repo.path))
        #expect(taken.contains("already exists"))
        #expect(NewWorktree.create(branch: " ", at: path + "-3", from: "HEAD", in: repo.path) != nil)
    }
}
