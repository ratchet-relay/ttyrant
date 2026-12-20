import Foundation
import Testing
@testable import TTYrantKit

@Suite struct GitPullTests {
    /// Runs git for the test's own setup, failing the test when git does.
    @discardableResult
    private func git(_ arguments: [String], in directory: URL) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Git.executable)
        process.arguments = ["-C", directory.path] + arguments
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        environment["GIT_AUTHOR_NAME"] = "T"
        environment["GIT_AUTHOR_EMAIL"] = "t@example.com"
        environment["GIT_COMMITTER_NAME"] = "T"
        environment["GIT_COMMITTER_EMAIL"] = "t@example.com"
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = Pipe()
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0, "git \(arguments.joined(separator: " ")) failed")
        return String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }

    private func write(_ text: String, _ name: String, in repo: URL) throws {
        try Data(text.utf8).write(to: repo.appendingPathComponent(name))
    }

    /// An "upstream" repository with one commit, and a clone of it tracking main.
    private func upstreamAndClone() throws -> (root: URL, upstream: URL, clone: URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ttyrant-pull-\(UUID().uuidString)").resolvingSymlinksInPath()
        let upstream = root.appendingPathComponent("upstream")
        let clone = root.appendingPathComponent("clone")
        try FileManager.default.createDirectory(at: upstream, withIntermediateDirectories: true)
        try git(["init", "--quiet", "-b", "main"], in: upstream)
        try write("one\n", "a.txt", in: upstream)
        try git(["add", "a.txt"], in: upstream)
        try git(["commit", "--quiet", "-m", "One"], in: upstream)
        try git(["clone", "--quiet", upstream.path, clone.path], in: root)
        return (root, upstream, clone)
    }

    private func commitUpstream(_ text: String, _ upstream: URL) throws {
        try write(text, "a.txt", in: upstream)
        try git(["commit", "--quiet", "-am", text], in: upstream)
    }

    @Test func aBranchBehindItsUpstreamFastForwards() throws {
        let (root, upstream, clone) = try upstreamAndClone()
        defer { try? FileManager.default.removeItem(at: root) }
        try commitUpstream("two\n", upstream)

        #expect(Git.pull(in: clone.path) == nil)
        #expect(try git(["rev-parse", "HEAD"], in: clone) == git(["rev-parse", "HEAD"], in: upstream))
        // Nothing left to pull is not a problem either.
        #expect(Git.pull(in: clone.path) == nil)
    }

    @Test func aDivergedBranchIsLeftAlone() throws {
        let (root, upstream, clone) = try upstreamAndClone()
        defer { try? FileManager.default.removeItem(at: root) }
        try commitUpstream("two\n", upstream)
        try write("one\n", "b.txt", in: clone)
        try git(["add", "b.txt"], in: clone)
        try git(["commit", "--quiet", "-m", "Mine"], in: clone)
        let before = try git(["rev-parse", "HEAD"], in: clone)

        let problem = try #require(Git.pull(in: clone.path))
        #expect(problem.contains("cannot fast-forward"))
        #expect(try git(["rev-parse", "HEAD"], in: clone) == before)
    }

    @Test func uncommittedChangesInTheWayStopThePullAndAreKept() throws {
        let (root, upstream, clone) = try upstreamAndClone()
        defer { try? FileManager.default.removeItem(at: root) }
        try commitUpstream("two\n", upstream)
        try write("mine\n", "a.txt", in: clone)

        let problem = try #require(Git.pull(in: clone.path))
        #expect(problem.contains("a.txt") && problem.contains("Commit or discard"))
        #expect(try String(contentsOf: clone.appendingPathComponent("a.txt"), encoding: .utf8) == "mine\n")
    }

    @Test func uncommittedChangesElsewhereDoNotStopIt() throws {
        let (root, upstream, clone) = try upstreamAndClone()
        defer { try? FileManager.default.removeItem(at: root) }
        try commitUpstream("two\n", upstream)
        try write("scratch\n", "notes.txt", in: clone)

        #expect(Git.pull(in: clone.path) == nil)
        #expect(try String(contentsOf: clone.appendingPathComponent("a.txt"), encoding: .utf8) == "two\n")
    }
}
