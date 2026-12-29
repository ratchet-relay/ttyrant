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

    /// Read together, each file's change is what it is read alone, whatever its name and the user's settings.
    @Test func changesReadTogetherAreThoseReadAlone() throws {
        let repo = try repository()
        defer { try? FileManager.default.removeItem(at: repo) }
        for setting in [["diff.noprefix", "true"], ["diff.renames", "true"]] {
            try #require(Git.run(["config"] + setting, in: repo.path) != nil)
        }
        let names = ["a.txt", "a b/c d.txt", "caf\u{E9}.txt", "a \"quote\".txt", "line\nbreak.txt", "gone.txt", "same.txt", "link", "bytes"]
        for name in names where name != "bytes" { try write("one\ntwo\n", name, in: repo) }
        let before = try #require(GitSnapshot.take(in: repo.path))
        for name in names.prefix(5) { try write("one\ndiff --git a/a.txt b/a.txt\n@@ \(name.count)", name, in: repo) }
        try FileManager.default.removeItem(at: repo.appendingPathComponent("gone.txt"))
        // Of another type now, which git tells as two changes.
        try FileManager.default.removeItem(at: repo.appendingPathComponent("link"))
        try FileManager.default.createSymbolicLink(atPath: repo.appendingPathComponent("link").path, withDestinationPath: "a.txt")
        try Data([0, 1, 2, 0]).write(to: repo.appendingPathComponent("bytes"))
        let after = try #require(GitSnapshot.take(in: repo.path))

        let together = GitSnapshot.diffs(of: names, from: before, to: after, in: repo.path)
        #expect(together.count == names.count)
        // Alone the prefixes are the user's, and git names a binary file with them.
        try #require(Git.run(["config", "--unset", "diff.noprefix"], in: repo.path) != nil)
        for name in names {
            let alone = try #require(GitSnapshot.diff(of: name, from: before, to: after, in: repo.path))
            #expect(together[name] == alone, "\(name)")
            #expect(alone.lines.isEmpty == (name == "same.txt"), "\(name)")
        }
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

    @Test(arguments: [
        "git -C ../repo-b1 push -u origin HEAD",
        "cd /p/repo-b1 && swift build && git commit -m 'Fix it; then (some) more'",
        "cd \"../repo-b1/Sources\"\ngit --no-pager -c user.name=x commit -qF msg",
        "cd ../repo-b1; cd Sources; gh pr create --fill",
        "(cd repo-b1 && GIT_EDITOR=true git commit --amend)",
        "if cd ../repo-b1; then /usr/bin/git push; fi",
        "W=../repo-b1\ncd $W && git push",
        "for w in ../repo-b1 ../other; do git -C \"$w\" push; done",
        "cat > ../msg <<'EOF'\nIt's done\nEOF\ncd ../repo-b1 && git commit -F ../msg",
        "cd ../repo-b1 && # don't wait\ngit push",
        "git -C ../repo-b1 cherry-pick -x abc123",
        "git -C ../repo-b1 revert --no-edit abc123",
        "cd ../repo-b1 && git am < ../fix.patch",
        "git -C ../repo-b1 merge origin/main",
        "cd ../repo-b1 && git rebase origin/main",
    ])
    func aCommandPublishesFromATree(command: String) {
        #expect(GitSnapshot.publishes(from: "/p/repo-b1", in: command, commands: [["gh", "pr", "create"]]))
    }

    /// What opens a pull request is data from a plugin's manifest: the app knows of git alone.
    /// The commands listed are given here with a comma between them.
    @Test(arguments: [
        "cd ../repo-b1; gh pr create --fill|gh pr create|yes",
        "cd ../repo-b1; /opt/homebrew/bin/gh pr create|gh pr create|yes",
        "cd ../repo-b1 && glab mr create|gh pr create,glab mr create|yes",
        "cd ../repo-b1 && publish|publish|yes",
        "cd ../repo-b1; gh pr create --fill||no",
        "cd ../repo-b1; gh pr create --fill|glab mr create|no",
        "cd ../repo-b1; gh pr view|gh pr create|no",
        "cd ../repo-b1; gh --repo o/r pr create|gh pr create|no",
        "cd ../repo-b1; echo gh pr create|gh pr create|no",
        "cd ../repo-b1; git status|git status|no",
        "cd ../repo-b1 && git push||yes",
    ])
    func whatElsePublishesIsListedByThePlugins(example: String) {
        let parts = example.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        let commands = parts[1].split(separator: ",").map { $0.split(separator: " ").map(String.init) }
        #expect(GitSnapshot.publishes(from: "/p/repo-b1", in: parts[0], commands: commands) == (parts[2] == "yes"))
    }

    @Test(arguments: [
        "cd ../repo-b1 && git status --short && git diff",
        "git -C ../repo-b1 log --grep commit",
        "git -C ../repo-b1 status; git push",
        "git -C ../repo-b1 cherry-pick --abort",
        "git -C ../repo-b1 rebase --quit",
        "git -C ../repo-b1 merge --ff-only origin/main",
        "git -C ../repo-b1 merge-base HEAD origin/main",
        "cd ../repo-b1 && git status; cd ../repo && git push",
        "git worktree remove ../repo-b1 && git commit -m x",
        "git -C ../repo-b12 push",
        "cd /p/repo-b1-0.3 && git push",
        "git commit -m 'Read ../repo-b1' -m 'cd ../repo-b1 && git push'",
        "gh pr view 7 # cd ../repo-b1 && git push",
        "cat > issue.md <<'EOF'\nThe session ran this:\ncd ../repo-b1 && gh pr create\ngit -C ../repo-b1 push\nEOF\ngh issue create -F issue.md",
        "grep -rn 'git push' ../repo-b1",
        "/p/repo-b1/Sources/a.swift",
    ])
    func aCommandThatOnlyReadsOrMentionsATreeDoesNot(command: String) {
        #expect(!GitSnapshot.publishes(from: "/p/repo-b1", in: command, commands: [["gh", "pr", "create"]]))
    }

    @Test func outsideARepositoryThereIsNoRoot() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ttyrant-plain-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(GitSnapshot.root(of: folder.path) == nil)
    }
}
