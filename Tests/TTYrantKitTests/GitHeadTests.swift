import Foundation
import Testing
@testable import TTYrantKit

struct GitHeadTests {
    @Test func aHeadFileNamesABranchOrACommit() {
        #expect(GitHead.branch(fromHead: "ref: refs/heads/feature/x\n") == "feature/x")
        #expect(GitHead.branch(fromHead: "0123456789abcdef\n") == "0123456")
        #expect(GitHead.branch(fromHead: "") == nil)
    }

    @Test func theBranchIsFoundFromBelowTheRootAndThroughALinkedWorktree() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let main = root.appendingPathComponent("main")
        let git = main.appendingPathComponent(".git")
        let nested = main.appendingPathComponent("a/b")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: git, withIntermediateDirectories: true)
        try "ref: refs/heads/main\n".write(to: git.appendingPathComponent("HEAD"), atomically: true, encoding: .utf8)
        #expect(GitHead.branch(holding: nested.path) == "main")

        let linkedGit = git.appendingPathComponent("worktrees/side")
        try FileManager.default.createDirectory(at: linkedGit, withIntermediateDirectories: true)
        try "ref: refs/heads/side\n".write(to: linkedGit.appendingPathComponent("HEAD"), atomically: true, encoding: .utf8)
        let side = root.appendingPathComponent("side")
        try FileManager.default.createDirectory(at: side, withIntermediateDirectories: true)
        try "gitdir: \(linkedGit.path)\n".write(to: side.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
        #expect(GitHead.branch(holding: side.path) == "side")

        #expect(GitHead.branch(holding: root.path) == nil)
    }
}
