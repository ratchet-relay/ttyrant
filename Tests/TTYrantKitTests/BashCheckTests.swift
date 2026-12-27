import Foundation
import Testing
@testable import TTYrantKit

@Suite struct BashCheckTests {
    /// The one of macOS, and a newer one where there is one.
    static let all = ["/bin/bash", "/opt/homebrew/bin/bash", "/usr/local/bin/bash"].filter(FileManager.default.isExecutableFile)

    private func marked(_ script: String, _ bash: String) throws -> [String] {
        try #require(BashCheck.problems(in: script, bash: bash)).map { (script as NSString).substring(with: $0.range) }
    }

    @Test(arguments: all) func theFirstErrorIsMarkedOnItsLine(bash: String) throws {
        let found = try #require(BashCheck.problems(in: "echo é\r\n  foo ( bar  \r\ndone\n", bash: bash))
        #expect(found == [
            .init(range: NSRange(location: 10, length: 9), message: "syntax error near unexpected token `bar'", isWarning: false)
        ])
        // One error, though it is said in two lines.
        #expect(try marked("echo a\necho \"b\necho c\n", bash) == ["echo \"b"])
    }

    @Test(arguments: all) func whatIsValidIsNotMarked(bash: String) throws {
        for script in [
            "", "echo a", "if true; then\r\n  echo a\r\nfi\r\n", "deploy {$name} --to {$place}",
            "shopt -s nullglob extglob\nls !(a|b)", "cat <<END\nhi\nEND",
        ] { #expect(try marked(script, bash) == [], "\(script)") }
    }

    @Test(arguments: all) func whatIsNotClosedIsMarkedInTheScript(bash: String) throws {
        let found = try marked("if true; then\n  echo a\n\n", bash)
        #expect(found == ["if true; then"] || found == ["echo a"])
    }

    @Test(arguments: all) func nothingOfTheScriptIsRun(bash: String) throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("ttyrant-check-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        let touch = "/usr/bin/touch \(file.path)"
        for script in [touch, "x=$(\(touch))", "set +n\n\(touch)", "trap '\(touch)' EXIT", "\(touch)\nfi"] {
            _ = try #require(BashCheck.problems(in: script, bash: bash))
            #expect(!FileManager.default.fileExists(atPath: file.path), "\(script)")
        }
    }

    @Test func aLongScriptThatFailsAtOnceIsAnswered() throws {
        let script = "done\n" + String(repeating: "echo a long line of a script\n", count: 50_000)
        #expect(try marked(script, "/bin/bash") == ["done"])
    }

    @Test func oneThatHangsIsStopped() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("ttyrant-hang-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("#!/bin/bash\nexec /bin/sleep 60\n".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        let start = ContinuousClock.now
        #expect(BashCheck.problems(in: "echo", bash: file.path, limit: 0.2) == nil)
        #expect(start.duration(to: .now) < .seconds(20))
    }

    @Test func whatEachBashSaysIsRead() {
        let script = "if true; then\n  cat <<A\nx\n"
        func read(_ said: String) -> [BashCheck.Problem] { BashCheck.problems(said: said, by: "/b", in: script) }
        let (first, second, last) = (NSRange(location: 0, length: 13), NSRange(location: 16, length: 7), NSRange(location: 24, length: 1))
        #expect(read("/b: line 4: syntax error: unexpected end of file") == [
            .init(range: last, message: "syntax error: unexpected end of file", isWarning: false)
        ])
        #expect(read("""
            /b: line 3: warning: here-document at line 2 delimited by end-of-file (wanted `A')
            /b: line 4: syntax error: unexpected end of file from `if' command on line 1
            """) == [
                .init(range: second, message: "here-document at line 2 delimited by end-of-file (wanted `A')", isWarning: true),
                .init(range: first, message: "syntax error: unexpected end of file from `if' command on line 1", isWarning: false),
            ])
        #expect(read("something else\n").isEmpty)
    }

    @Test func theScriptSaysWhatRunsIt() {
        #expect(BashCheck.interpreter(of: "echo") == .inPath)
        #expect(BashCheck.interpreter(of: "#!/usr/bin/env bash\n") == .inPath)
        #expect(BashCheck.interpreter(of: "#!/bin/bash -e\n") == .at("/bin/bash"))
        for other in ["#!/bin/zsh", "#!/bin/sh", "#!/usr/bin/env python3", "#!/usr/bin/python3"] {
            #expect(BashCheck.interpreter(of: other + "\necho") == nil)
        }
    }
}
