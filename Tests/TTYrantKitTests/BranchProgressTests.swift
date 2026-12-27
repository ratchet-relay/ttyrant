import Foundation
import Testing
@testable import TTYrantKit

@Suite struct BranchProgressTests {
    @Test func aBranchIsMeasuredAgainstTheRemotesDefault() throws {
        let made = FileManager.default.temporaryDirectory.appendingPathComponent("ttyrant-progress-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: made) }
        let repo = made.appendingPathComponent("repo").path
        let remote = made.appendingPathComponent("remote.git").path
        let identity = ["-c", "user.name=T", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false"]
        func git(_ arguments: [String], in directory: String) throws {
            try #require(Git.run(identity + arguments, in: directory) != nil, "git \(arguments.joined(separator: " "))")
        }
        func commit(_ text: String, _ file: String) throws {
            try Data(text.utf8).write(to: URL(fileURLWithPath: repo).appendingPathComponent(file))
            try git(["add", file], in: repo)
            try git(["commit", "--quiet", "-m", file], in: repo)
        }
        try git(["init", "--quiet", "--initial-branch=trunk", repo], in: made.path)
        try commit("one\ntwo\n", "a.txt")
        // No remote: nothing to measure against.
        #expect(BranchProgress.load(in: repo) == nil)

        try git(["init", "--quiet", "--bare", remote], in: made.path)
        try git(["remote", "add", "origin", remote], in: repo)
        try git(["push", "--quiet", "-u", "origin", "trunk"], in: repo)
        try git(["remote", "set-head", "origin", "trunk"], in: repo)
        #expect(BranchProgress.load(in: repo) == nil)

        try git(["checkout", "--quiet", "-b", "feature/3-more"], in: repo)
        try commit("one\n", "a.txt")
        try commit("new\nlines\nhere\n", "b.txt")
        #expect(BranchProgress.load(in: repo) == BranchProgress(base: "origin/trunk", commits: 2, added: 3, deleted: 1))
    }
}
