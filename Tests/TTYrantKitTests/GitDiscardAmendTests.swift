import Foundation
import Testing
@testable import TTYrantKit

@Suite struct GitDiscardAmendTests {
    private func repository() throws -> URL {
        let repo = FileManager.default.temporaryDirectory
            .appendingPathComponent("ttyrant-discard-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try #require(Git.run(["init", "--quiet"], in: repo.path) != nil)
        for setting in [["user.name", "T"], ["user.email", "t@example.com"], ["commit.gpgsign", "false"]] {
            try #require(Git.run(["config"] + setting, in: repo.path) != nil)
        }
        return repo
    }

    private func write(_ text: String, _ name: String, in repo: URL) throws {
        try Data(text.utf8).write(to: repo.appendingPathComponent(name))
    }

    private func read(_ name: String, in repo: URL) throws -> String {
        try String(contentsOf: repo.appendingPathComponent(name), encoding: .utf8)
    }

    private func status(_ repo: URL) throws -> GitStatus { try #require(GitStatus.load(directory: repo.path)) }

    @Test func discardKeepsWhatIsStagedAndTrashesUntrackedFiles() throws {
        let repo = try repository()
        defer { try? FileManager.default.removeItem(at: repo) }
        try write("one\n", "a.txt", in: repo)
        try #require(Git.stage(try status(repo).untrackedFiles, in: repo.path) == nil)
        try #require(Git.commit(message: "Add a", in: repo.path) == nil)

        // A staged edit, then a second edit on top of it in the working tree.
        try write("two\n", "a.txt", in: repo)
        try #require(Git.stage(try status(repo).changedFiles, in: repo.path) == nil)
        try write("three\n", "a.txt", in: repo)
        try write("scratch\n", "new.txt", in: repo)

        var trashed: [String] = []
        let files = try status(repo).files.filter { $0.unstaged != nil }
        #expect(Set(files.map(\.path)) == ["a.txt", "new.txt"])
        let refusal = Git.discard(files, in: repo.path) { url in
            trashed.append(url.lastPathComponent)
            try FileManager.default.removeItem(at: url)
        }
        #expect(refusal == nil)
        #expect(trashed == ["new.txt"])
        #expect(try read("a.txt", in: repo) == "two\n")
        #expect(try status(repo).stagedFiles.map(\.path) == ["a.txt"])
        #expect(try status(repo).changedFiles.isEmpty)
        #expect(try status(repo).untrackedFiles.isEmpty)
    }

    @Test func discardSaysWhenTheTrashRefuses() throws {
        let repo = try repository()
        defer { try? FileManager.default.removeItem(at: repo) }
        try write("x\n", "new.txt", in: repo)
        struct Refused: Error {}
        let refusal = Git.discard(try status(repo).untrackedFiles, in: repo.path) { _ in throw Refused() }
        #expect(refusal?.hasPrefix("Could not move new.txt to the Trash") == true)
        #expect(FileManager.default.fileExists(atPath: repo.appendingPathComponent("new.txt").path))
    }

    @Test func amendRewordsAndAddsWhatIsStaged() throws {
        let repo = try repository()
        defer { try? FileManager.default.removeItem(at: repo) }
        try write("one\n", "a.txt", in: repo)
        #expect(Git.commit(message: "Too soon", amend: true, in: repo.path) == "There is no commit to amend yet.")
        try #require(Git.stage(try status(repo).untrackedFiles, in: repo.path) == nil)
        try #require(Git.commit(message: "Add a\n\nFirst.", in: repo.path) == nil)
        #expect(Git.lastCommitMessage(in: repo.path) == "Add a\n\nFirst.")

        // Nothing staged: only the message changes.
        #expect(Git.commit(message: "Add the a file", amend: true, in: repo.path) == nil)
        #expect(Git.lastCommitMessage(in: repo.path) == "Add the a file")

        // Something staged: it joins the same commit.
        try write("two\n", "b.txt", in: repo)
        try #require(Git.stage(try status(repo).untrackedFiles, in: repo.path) == nil)
        #expect(Git.commit(message: "Add a and b", amend: true, in: repo.path) == nil)
        let count = Git.run(["rev-list", "--count", "HEAD"], in: repo.path).map { String(decoding: $0, as: UTF8.self) }
        #expect(count?.trimmingCharacters(in: .whitespacesAndNewlines) == "1")
        #expect(try status(repo).files.isEmpty)
    }

    @Test func aPushedCommitIsNotAmended() {
        var status = GitStatus(root: "/repo", porcelain: Data())
        #expect(!status.canAmendLastCommit)
        status.commit = "abc"
        #expect(status.canAmendLastCommit)
        status.upstream = "origin/main"
        #expect(!status.canAmendLastCommit)
        status.ahead = 1
        #expect(status.canAmendLastCommit)
    }
}
