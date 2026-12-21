import Foundation
import Testing
@testable import TTYrantKit

@Suite struct GitSnapshotTests {
    private func repository() throws -> URL {
        let repo = FileManager.default.temporaryDirectory
            .appendingPathComponent("ttyrant-snapshot-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try #require(Git.run(["init", "--quiet"], in: repo.path) != nil)
        for setting in [["user.name", "T"], ["user.email", "t@example.com"], ["commit.gpgsign", "false"]] {
            try #require(Git.run(["config"] + setting, in: repo.path) != nil)
        }
        return repo
    }

    private func write(_ text: String, _ name: String, in repo: URL) throws {
        let url = repo.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    @Test func aTurnsChangesAreToldFromTwoSnapshotsWithoutTouchingTheIndex() throws {
        let repo = try repository()
        defer { try? FileManager.default.removeItem(at: repo) }
        try write("one\ntwo\n", "a.txt", in: repo)
        try write("keep\n", "b.txt", in: repo)
        try write("ignored\n", ".gitignore", in: repo)
        try #require(Git.run(["add", "a.txt", "b.txt", ".gitignore"], in: repo.path) != nil)
        try #require(Git.run(["commit", "--quiet", "-m", "start"], in: repo.path) != nil)
        // Uncommitted work from before the turn is not the turn's.
        try write("one\ntwo\nthree\n", "b.txt", in: repo)
        try #require(Git.run(["add", "b.txt"], in: repo.path) != nil)
        let stagedBefore = Git.run(["diff", "--cached", "--name-only"], in: repo.path)

        let root = try #require(GitSnapshot.root(of: repo.path))
        #expect(URL(fileURLWithPath: root).resolvingSymlinksInPath().path == repo.resolvingSymlinksInPath().path)
        let before = try #require(GitSnapshot.take(in: root))

        // The turn: an edit, a new file, a commit, and an ignored file.
        try write("one\n2\n", "a.txt", in: repo)
        try write("new\n", "dir/c.txt", in: repo)
        try write("x\n", "ignored", in: repo)
        try #require(Git.run(["commit", "--quiet", "-am", "turn"], in: repo.path) != nil)
        let after = try #require(GitSnapshot.take(in: root))

        let files = try #require(GitSnapshot.changes(from: before, to: after, in: root))
        #expect(files == [
            GitSnapshot.File(path: "a.txt", added: 1, deleted: 1),
            GitSnapshot.File(path: "dir/c.txt", added: 1, deleted: 0),
        ])
        let diff = try #require(GitSnapshot.diff(of: "a.txt", from: before, to: after, in: root))
        #expect(diff.lines.filter { $0.kind == .added }.map(\.text) == ["2"])
        #expect(diff.lines.filter { $0.kind == .deleted }.map(\.text) == ["two"])
        #expect(GitSnapshot.changes(from: after, to: after, in: root) == [])

        // The user's index is as it was: the commit took b.txt with it, and
        // c.txt was never staged.
        #expect(stagedBefore != nil)
        #expect(Git.run(["status", "--porcelain"], in: repo.path).map { String(decoding: $0, as: UTF8.self) } == "?? dir/\n")
    }

    @Test func anUntrackedFileTooLargeIsLeftOutAndNamed() throws {
        let repo = try repository()
        defer { try? FileManager.default.removeItem(at: repo) }
        try write("start\n", "a.txt", in: repo)
        try #require(Git.run(["add", "a.txt"], in: repo.path) != nil)
        try #require(Git.run(["commit", "--quiet", "-m", "start"], in: repo.path) != nil)
        try write(String(repeating: "x", count: 2000), "data/big.csv", in: repo)
        // Names git would read as patterns or quote are taken as written.
        try write("small\n", "notes/[draft] *1*.txt", in: repo)
        try write("changed\n", "a.txt", in: repo)

        let taken = try #require(GitSnapshot.snapshot(in: repo.path, largest: 1000))
        #expect(Array(taken.skipped.keys) == ["data/big.csv"])
        let head = try #require(Git.run(["rev-parse", "HEAD^{tree}"], in: repo.path).flatMap { String(decoding: $0, as: UTF8.self).split(separator: "\n").first.map(String.init) })
        let files = try #require(GitSnapshot.changes(from: head, to: taken.tree, in: repo.path))
        #expect(files.map(\.path) == ["a.txt", "notes/[draft] *1*.txt"])
        // The user's own index is left as it was.
        #expect(Git.run(["diff", "--cached", "--name-only"], in: repo.path)?.isEmpty == true)
    }

    @Test func aCommandNamesAWorkingTreeOnlyByItsWholeName() {
        let root = "/Users/x/projects/ratchet-sdk-java-scratch"
        #expect(GitSnapshot.names(root, in: "git -C ../ratchet-sdk-java-scratch rm NOTICE"))
        #expect(GitSnapshot.names(root, in: "cd ratchet-sdk-java-scratch && make"))
        #expect(GitSnapshot.names(root, in: "sed -i '' s/a/b/ \(root)/README.md"))
        #expect(GitSnapshot.names(root, in: "echo x > \"ratchet-sdk-java-scratch/a\""))
        #expect(!GitSnapshot.names(root, in: "git -C ../ratchet-sdk-java-scratch2 status"))
        #expect(!GitSnapshot.names(root, in: "git -C ../ratchet-sdk-java status"))
        #expect(!GitSnapshot.names("/p/x-1", in: "cd ../x-12"))
    }

    @Test func outsideARepositoryThereIsNoRoot() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ttyrant-plain-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(GitSnapshot.root(of: folder.path) == nil)
    }
}
