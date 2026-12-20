import Foundation
import Testing
@testable import TTYrantKit

@Suite struct GitRebaseTests {
    @discardableResult
    private func git(_ arguments: [String], in directory: URL) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Git.executable)
        process.arguments = ["-C", directory.path] + arguments
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        for key in ["GIT_AUTHOR_NAME", "GIT_COMMITTER_NAME"] { environment[key] = "T" }
        for key in ["GIT_AUTHOR_EMAIL", "GIT_COMMITTER_EMAIL"] { environment[key] = "t@example.com" }
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = Pipe()
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0, "git \(arguments.joined(separator: " ")) failed")
        return String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func write(_ text: String, _ name: String, in repo: URL) throws {
        try Data(text.utf8).write(to: repo.appendingPathComponent(name))
    }

    private func commit(_ text: String, _ name: String, in repo: URL) throws {
        try write(text, name, in: repo)
        try git(["add", name], in: repo)
        try git(["commit", "--quiet", "-m", "\(name): \(text)"], in: repo)
    }

    /// A bare remote whose main has one commit, and a clone on a pushed
    /// branch `feature` with one commit of its own; then main moves on.
    private func setUp() throws -> (root: URL, remote: URL, clone: URL, other: URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ttyrant-rebase-\(UUID().uuidString)").resolvingSymlinksInPath()
        let remote = root.appendingPathComponent("remote.git")
        let clone = root.appendingPathComponent("clone")
        let other = root.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: remote, withIntermediateDirectories: true)
        try git(["init", "--quiet", "--bare", "-b", "main"], in: remote)
        try git(["clone", "--quiet", remote.path, other.path], in: root)
        try commit("one\n", "a.txt", in: other)
        try git(["push", "--quiet", "origin", "main"], in: other)
        try git(["clone", "--quiet", remote.path, clone.path], in: root)
        try git(["switch", "--quiet", "-c", "feature"], in: clone)
        try commit("mine\n", "b.txt", in: clone)
        try git(["push", "--quiet", "-u", "origin", "feature"], in: clone)
        return (root, remote, clone, other)
    }

    @Test func aBranchIsRebasedOntoTheMovedMainAndThenForcePushed() throws {
        let (root, _, clone, other) = try setUp()
        defer { try? FileManager.default.removeItem(at: root) }
        try commit("two\n", "a.txt", in: other)
        try git(["push", "--quiet", "origin", "main"], in: other)
        try git(["fetch", "--quiet"], in: clone)

        var status = try #require(GitStatus.load(directory: clone.path))
        #expect(status.base == "origin/main" && status.behindBase == 1)

        #expect(Git.rebase(in: clone.path, onto: "origin/main") == nil)
        status = try #require(GitStatus.load(directory: clone.path))
        #expect(status.behindBase == 0)
        #expect(status.ahead == 2 && status.behind == 1 && status.upstreamIsRebasedAway)

        #expect(Git.forcePush(in: clone.path) == nil)
        status = try #require(GitStatus.load(directory: clone.path))
        #expect(status.ahead == 0 && status.behind == 0)
    }

    @Test func aConflictIsUndoneAndNamed() throws {
        let (root, _, clone, other) = try setUp()
        defer { try? FileManager.default.removeItem(at: root) }
        try commit("theirs\n", "b.txt", in: other)
        try git(["push", "--quiet", "origin", "main"], in: other)
        let before = try git(["rev-parse", "HEAD"], in: clone)

        let problem = try #require(Git.rebase(in: clone.path, onto: "origin/main"))
        #expect(problem.contains("b.txt") && problem.contains("back as it was"))
        #expect(try git(["rev-parse", "HEAD"], in: clone) == before)
        #expect(!Git.isRebasing(clone.path))
    }

    @Test func uncommittedChangesStopIt() throws {
        let (root, _, clone, other) = try setUp()
        defer { try? FileManager.default.removeItem(at: root) }
        try commit("two\n", "a.txt", in: other)
        try git(["push", "--quiet", "origin", "main"], in: other)
        try write("edited\n", "b.txt", in: clone)

        let problem = try #require(Git.rebase(in: clone.path, onto: "origin/main"))
        #expect(problem.contains("Commit or discard"))
        #expect(try String(contentsOf: clone.appendingPathComponent("b.txt"), encoding: .utf8) == "edited\n")
    }

    @Test func aBranchWithNewWorkOnTheRemoteIsNotRebasedAway() throws {
        let (root, remote, clone, _) = try setUp()
        defer { try? FileManager.default.removeItem(at: root) }
        // Someone else pushes to feature; the clone commits too.
        let third = root.appendingPathComponent("third")
        try git(["clone", "--quiet", "-b", "feature", remote.path, third.path], in: root)
        try commit("theirs\n", "c.txt", in: third)
        try git(["push", "--quiet"], in: third)
        try commit("more\n", "d.txt", in: clone)
        try git(["fetch", "--quiet"], in: clone)

        let status = try #require(GitStatus.load(directory: clone.path))
        #expect(status.ahead == 1 && status.behind == 1 && !status.upstreamIsRebasedAway)
    }

    @Test func theLeaseRefusesWhenTheRemoteMovedSinceTheFetch() throws {
        let (root, remote, clone, _) = try setUp()
        defer { try? FileManager.default.removeItem(at: root) }
        try git(["commit", "--quiet", "--amend", "-m", "reworded"], in: clone)
        let third = root.appendingPathComponent("third")
        try git(["clone", "--quiet", "-b", "feature", remote.path, third.path], in: root)
        try commit("theirs\n", "c.txt", in: third)
        try git(["push", "--quiet"], in: third)

        let problem = try #require(Git.forcePush(in: clone.path))
        #expect(problem.contains("moved since the last fetch"))
    }
}
