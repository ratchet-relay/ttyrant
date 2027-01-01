import Foundation
import Testing
@testable import TTYrantKit

@Suite struct GitDiffTests {
    @Test func readsHunksWithTheirLineNumbers() {
        let output = """
            diff --git a/a.txt b/a.txt
            index 1111111..2222222 100644
            --- a/a.txt
            +++ b/a.txt
            @@ -3,4 +3,5 @@ func top()
             three
            -four
            +FOUR
            +four and a half
             five
            \\ No newline at end of file

            """
        let diff = GitDiff(Data(output.utf8))
        #expect(diff.added == 2)
        #expect(diff.deleted == 1)
        #expect(diff.lines.map(\.kind) == [.hunk, .context, .deleted, .added, .added, .context, .note])
        #expect(diff.lines[1].old == 3 && diff.lines[1].new == 3)
        #expect(diff.lines[2].old == 4 && diff.lines[2].new == nil)
        #expect(diff.lines[3].old == nil && diff.lines[3].new == 4)
        #expect(diff.lines[5].old == 5 && diff.lines[5].new == 6)
        #expect(diff.lines[3].text == "FOUR")
        #expect(diff.lines[6].text == "No newline at end of file")
    }

    /// Windows line ends on every line, and on only some of them.
    @Test(arguments: [
        " one\r\n-two\r\n+TWO\r\n three\r\n", " one\n-two\r\n+TWO\n three\r\n", " one\r\n-two\n+TWO\r\n three\n",
    ])
    func readsWindowsLineEnds(body: String) {
        let diff = GitDiff(Data("--- a/a.txt\n+++ b/a.txt\n@@ -1,3 +1,3 @@\n\(body)".utf8))
        #expect(diff.added == 1 && diff.deleted == 1)
        #expect(diff.lines.map(\.kind) == [.hunk, .context, .deleted, .added, .context])
        #expect(diff.lines.map(\.text) == ["@@ -1,3 +1,3 @@", "one", "two", "TWO", "three"])
        #expect(diff.lines.map(\.old) == [nil, 1, 2, nil, 3])
        #expect(diff.lines.map(\.new) == [nil, 1, nil, 2, 3])
    }

    @Test func keepsWhatIsSaidOfAFileWithNoHunks() {
        let output = "diff --git a/i.png b/i.png\nnew file mode 100644\nBinary files /dev/null and b/i.png differ\n"
        #expect(
            GitDiff(Data(output.utf8)).lines.map(\.text) == [
                "new file mode 100644", "Binary files /dev/null and b/i.png differ",
            ])
        #expect(GitDiff(Data()).lines.isEmpty)
    }

    @Test func comparesTwoTexts() {
        func shown(_ old: String, _ new: String) -> [String] {
            GitDiff(from: old, to: new, contextLines: 1).lines.map { line in
                let sign = switch line.kind { case .hunk: "@"; case .added: "+"; case .deleted: "-"; default: " " }
                return "\(sign)\(line.old.map(String.init) ?? "")/\(line.new.map(String.init) ?? "") \(line.text)"
            }
        }
        #expect(shown("a\nb\n", "a\nb") == [])
        #expect(shown("a\nb\nc\nd\ne\nf\ng\n", "a\nB\nc\nd\ne\nf\ng\nh\n") == [
            "@/ Line 1", " 1/1 a", "-2/ b", "+/2 B", " 3/3 c", "@/ Line 7", " 7/7 g", "+/8 h",
        ])
        #expect(shown("a", "") == ["@/ Line 1", "-1/ a"])
        #expect(shown("", "a") == ["@/ Line 1", "+/1 a"])
        // Windows line ends, which the lines typed since need not have.
        #expect(shown("a\r\nb\r\nc\r\n", "a\r\nB\nc\r\n") == ["@/ Line 1", " 1/1 a", "-2/ b", "+/2 B", " 3/3 c"])
        let diff = GitDiff(from: "a\nb", to: "a\nc\nd")
        #expect(diff.added == 2 && diff.deleted == 1 && diff.lines.map(\.id) == Array(diff.lines.indices))
    }

    @Test func cutsADiffThatIsTooLong() {
        let body = (0..<(GitDiff.limit + 50)).map { "+line \($0)" }.joined(separator: "\n")
        let diff = GitDiff(Data("@@ -0,0 +1,\(GitDiff.limit + 50) @@\n\(body)\n".utf8))
        #expect(diff.lines.count == GitDiff.limit + 1)
        #expect(diff.lines.last?.kind == .note)
    }

    @Test func commitsWhatIsStagedAndSaysWhyNot() throws {
        let repo = FileManager.default.temporaryDirectory
            .appendingPathComponent("ttyrant-commit-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: repo) }
        try #require(Git.run(["init", "--quiet"], in: repo.path) != nil)
        for setting in [["user.name", "T"], ["user.email", "t@example.com"], ["commit.gpgsign", "false"]] {
            try #require(Git.run(["config"] + setting, in: repo.path) != nil)
        }
        try Data("one\n".utf8).write(to: repo.appendingPathComponent("a.txt"))
        try Data("two\n".utf8).write(to: repo.appendingPathComponent("b.txt"))
        func status() throws -> GitStatus { try #require(GitStatus.load(directory: repo.path)) }
        func log(_ format: String) -> String? {
            Git.run(["log", "-1", "--format=\(format)"], in: repo.path).map {
                String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        #expect(Git.commit(message: "first", in: repo.path) == "Nothing is staged.")
        let a = try #require(try status().untrackedFiles.first { $0.path == "a.txt" })
        #expect(Git.stage([a], in: repo.path) == nil)
        #expect(Git.commit(message: " \n", in: repo.path) == "Give the commit a message.")
        #expect(Git.commit(message: "Add a\n\nIt was missing.\n", in: repo.path) == nil)
        #expect(log("%s") == "Add a")
        #expect(log("%b") == "It was missing.")
        // Only what was staged went in.
        #expect(try status().stagedFiles.isEmpty)
        #expect(try status().untrackedFiles.map(\.path) == ["b.txt"])

        // A hook that says no is heard, and nothing is committed.
        let hook = repo.appendingPathComponent(".git/hooks/pre-commit")
        try Data("#!/bin/sh\necho 'the hook says no' >&2\nexit 1\n".utf8).write(to: hook)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)
        let b = try #require(try status().untrackedFiles.first)
        #expect(Git.stage([b], in: repo.path) == nil)
        #expect(Git.commit(message: "Add b", in: repo.path) == "the hook says no")
        #expect(log("%s") == "Add a")
        #expect(try status().stagedFiles.map(\.path) == ["b.txt"])
    }

    @Test func stagesUnstagesAndShowsChangesInARealRepository() throws {
        let repo = FileManager.default.temporaryDirectory
            .appendingPathComponent("ttyrant-diff-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: repo) }
        func write(_ text: String, _ name: String) throws {
            try Data(text.utf8).write(to: repo.appendingPathComponent(name))
        }
        func status() throws -> GitStatus { try #require(GitStatus.load(directory: repo.path)) }
        try #require(Git.run(["init", "--quiet"], in: repo.path) != nil)
        try write("one\ntwo\n", "kept.txt")

        // Before the first commit: an untracked file is shown whole, staged, and taken back out.
        var loose = try #require(try status().untrackedFiles.first)
        var diff = try #require(GitDiff.load(loose, staged: false, in: repo.path))
        #expect(diff.lines.filter { $0.kind == .added }.map(\.text) == ["one", "two"])
        #expect(Git.stage([loose], in: repo.path) == nil)
        #expect(try status().stagedFiles.map(\.path) == ["kept.txt"])
        #expect(Git.unstage(try status().stagedFiles, in: repo.path) == nil)
        #expect(try status().stagedFiles.isEmpty)
        #expect(FileManager.default.fileExists(atPath: repo.appendingPathComponent("kept.txt").path))

        loose = try #require(try status().untrackedFiles.first)
        #expect(Git.stage([loose], in: repo.path) == nil)
        let identity = ["-c", "user.name=T", "-c", "user.email=t@example.com"]
        try #require(Git.change(identity + ["commit", "-q", "-m", "first"], in: repo.path) == nil)

        // After it: an edit shows in the working tree, then in the index, then in the working tree again.
        try write("one\nTWO\n", "kept.txt")
        let edited = try #require(try status().changedFiles.first)
        diff = try #require(GitDiff.load(edited, staged: false, in: repo.path))
        #expect(diff.added == 1 && diff.deleted == 1)
        #expect(GitDiff.load(edited, staged: true, in: repo.path)?.lines.isEmpty == true)
        #expect(Git.stage([edited], in: repo.path) == nil)
        let staged = try #require(try status().stagedFiles.first)
        #expect(GitDiff.load(staged, staged: true, in: repo.path)?.added == 1)
        #expect(Git.unstage([staged], in: repo.path) == nil)
        #expect(try status().stagedFiles.isEmpty)
        #expect(try status().changedFiles.map(\.path) == ["kept.txt"])

        // Context and whitespace follow the settings; untracked files can be left out.
        try write("a\nb\nc\nd\ne\nf\ng\n", "lines.txt")
        let fresh = try #require(try status().untrackedFiles.first { $0.path == "lines.txt" })
        #expect(Git.stage([fresh], in: repo.path) == nil)
        try #require(Git.change(identity + ["commit", "-q", "-m", "lines"], in: repo.path) == nil)
        try write("a\nb\nc\nD\ne\nf\ng  \n", "lines.txt")
        try write("new\n", "loose.txt")
        let lines = try #require(try status().changedFiles.first { $0.path == "lines.txt" })
        let wide = try #require(GitDiff.load(lines, staged: false, in: repo.path))
        let narrow = try #require(GitDiff.load(lines, staged: false, options: .init(contextLines: 0), in: repo.path))
        #expect(wide.lines.filter { $0.kind == .context }.count > 0)
        #expect(narrow.lines.filter { $0.kind == .context }.isEmpty)
        #expect(wide.added == 2)
        let quiet = try #require(GitDiff.load(lines, staged: false, options: .init(ignoresWhitespace: true), in: repo.path))
        #expect(quiet.added == 1)
        #expect(try status().untrackedFiles.map(\.path) == ["loose.txt"])
        #expect(try #require(GitStatus.load(directory: repo.path, untracked: false)).untrackedFiles.isEmpty)

        // A file with Windows line ends, as git itself prints its change.
        try #require(Git.run(["config", "core.autocrlf", "false"], in: repo.path) != nil)
        try write("one\r\ntwo\r\nthree\r\n", "windows.txt")
        let windows = try #require(try status().untrackedFiles.first { $0.path == "windows.txt" })
        #expect(Git.stage([windows], in: repo.path) == nil)
        try write("one\r\nTWO\r\nthree\r\n", "windows.txt")
        let typed = try #require(try status().changedFiles.first { $0.path == "windows.txt" })
        diff = try #require(GitDiff.load(typed, staged: false, in: repo.path))
        #expect(diff.lines.dropFirst().map(\.kind) == [.context, .deleted, .added, .context])
        #expect(diff.lines.dropFirst().map(\.text) == ["one", "two", "TWO", "three"])

        // Git's refusal comes back in its words.
        #expect(Git.change(["add", "--", "no-such-file"], in: repo.path)?.contains("no-such-file") == true)
    }
}
