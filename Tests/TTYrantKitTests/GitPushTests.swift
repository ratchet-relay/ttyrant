import Foundation
import Testing
@testable import TTYrantKit

@Suite struct GitPushTests {
    private let identity = ["-c", "user.name=T", "-c", "user.email=t@example.com"]

    /// A bare remote and a clone of it with one commit on `trunk`, published.
    private func clone() throws -> (base: URL, remote: String, path: String) {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("ttyrant-push-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let remote = base.appendingPathComponent("remote.git").path
        let path = base.appendingPathComponent("repo").path
        try git(["init", "--quiet", "--bare", "--initial-branch=trunk", remote], in: base.path)
        try git(["clone", "--quiet", remote, path], in: base.path)
        try git(["checkout", "--quiet", "-b", "trunk"], in: path)
        try commit("first", in: path)
        #expect(Git.push(in: path, publishingTo: "origin") == nil)
        return (base, remote, path)
    }

    private func git(_ arguments: [String], in directory: String) throws {
        try #require(Git.run(identity + arguments, in: directory) != nil, "git \(arguments.joined(separator: " "))")
    }

    private func commit(_ message: String, in directory: String) throws {
        try "\(message)\n".write(toFile: directory + "/\(message).txt", atomically: true, encoding: .utf8)
        try git(["add", "-A"], in: directory)
        try git(["commit", "--quiet", "-m", message], in: directory)
    }

    private func status(_ path: String) throws -> GitStatus {
        try #require(GitStatus.load(directory: path))
    }

    @Test func publishingSetsTheUpstreamAndPushingSendsWhatIsAhead() throws {
        let (base, _, path) = try clone()
        defer { try? FileManager.default.removeItem(at: base) }
        #expect(Git.remotes(in: path) == ["origin"])
        #expect(try status(path).upstream == "origin/trunk")

        try commit("second", in: path)
        #expect(try status(path).ahead == 1)
        #expect(Git.push(in: path) == nil)
        #expect(try status(path).ahead == 0)
    }

    @Test func aRemoteThatMovedOnIsNotOverwritten() throws {
        let (base, remote, path) = try clone()
        defer { try? FileManager.default.removeItem(at: base) }
        let other = base.appendingPathComponent("other").path
        try git(["clone", "--quiet", remote, other], in: base.path)
        try commit("theirs", in: other)
        try git(["push", "--quiet"], in: other)

        try commit("mine", in: path)
        #expect(Git.push(in: path) == "The remote has commits this branch does not. Pull them first.")
    }

    @Test func fetchingBringsInTheBehindCountAndDropsDeletedBranches() throws {
        let (base, remote, path) = try clone()
        defer { try? FileManager.default.removeItem(at: base) }
        let other = base.appendingPathComponent("other").path
        try git(["clone", "--quiet", remote, other], in: base.path)
        try commit("theirs", in: other)
        try git(["push", "--quiet"], in: other)
        try git(["push", "--quiet", "origin", "HEAD:gone"], in: other)
        #expect(Git.fetch(in: path) == nil)
        #expect(try status(path).behind == 1)
        #expect(Git.run(["rev-parse", "--verify", "-q", "origin/gone"], in: path) != nil)

        try git(["push", "--quiet", "origin", "--delete", "gone"], in: other)
        #expect(Git.fetch(in: path) == nil)
        #expect(Git.run(["rev-parse", "--verify", "-q", "origin/gone"], in: path) == nil)
    }

    @Test func fetchingWithNoRemoteIsNothingAndABadOneSaysSo() throws {
        let (base, _, path) = try clone()
        defer { try? FileManager.default.removeItem(at: base) }
        try git(["remote", "set-url", "origin", base.appendingPathComponent("missing.git").path], in: path)
        let problem = try #require(Git.fetch(in: path))
        #expect(!problem.contains("hint:"))
        try git(["remote", "remove", "origin"], in: path)
        #expect(Git.fetch(in: path) == nil)
    }

    @Test func gitsHintsAreLeftOut() {
        let said = "fatal: The current branch x has no upstream branch.\nhint: one\nhint: two\n"
        #expect(Git.pushProblem(said, status: 128) == "fatal: The current branch x has no upstream branch.")
        #expect(Git.pushProblem("", status: 1) == "git push failed.")
    }
}
