import Foundation
import Testing
@testable import TTYrantKit

@Suite struct UserShellTests {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    init() throws { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }

    private func write(_ text: String, to name: String, mode: Int = 0o755) throws -> String {
        let file = folder.appendingPathComponent(name)
        try Data(text.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: file.path)
        return file.path
    }

    /// Only an interactive shell reads `.zshrc`.
    @Test func whatZshrcSetsIsFound() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        _ = try write(
            "echo noise\nprintf 'A=1\\0'\nexport PATH=/from/zshrc:relative:/bin\nexport FROM_ZSHRC='a\nb=c'\nset_here=1\nalias x=y\n", to: ".zshrc")
        let environment = ["ZDOTDIR": folder.path, "HOME": folder.path, "PATH": "/usr/bin:/bin", "TTYRANT_PANE_ID": "1", "CLAUDECODE": "1"]
        let shell = try #require(UserShell.ask("/bin/zsh", environment: environment))
        #expect(shell.path == ["/from/zshrc", "/bin"])
        #expect(shell.exported.contains("FROM_ZSHRC") && shell.exported.contains("HOME"))
        for name in ["set_here", "A", "b", "x", "_", "TTYRANT_PANE_ID", "CLAUDECODE"] { #expect(!shell.exported.contains(name), "\(name)") }
    }

    @Test func whatBashProfileSetsIsFound() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        _ = try write("export PATH=/from/profile:/bin\n", to: ".bash_profile")
        #expect(UserShell.ask("/bin/bash", environment: ["HOME": folder.path])?.path == ["/from/profile", "/bin"])
    }

    @Test(arguments: ["sleep 60", "trap '' TERM HUP INT; while :; do sleep 60; done", "yes", "sleep 60 & exit 1"])
    func aShellThatHangsOrFailsIsGivenUp(_ script: String) throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let own = folder.appendingPathComponent("pid").path
        let shell = try write("#!/bin/bash\necho $$ > '\(own)'\n\(script)\n", to: "shell")
        var group: pid_t?
        // On a busy machine the first may be over before the shell has begun.
        for limit in [1.5, 10, 30] where group == nil {
            let start = ContinuousClock.now
            #expect(UserShell.ask(shell, environment: [:], limit: limit) == nil)
            #expect(start.duration(to: .now) < .seconds(limit + 25))
            group = (try? String(contentsOfFile: own, encoding: .utf8)).flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        }
        // Nothing of it is left running.
        let left = try #require(group)
        var isGone = false
        for _ in 0..<200 where !isGone {
            isGone = kill(-left, 0) != 0
            if !isGone { usleep(10_000) }
        }
        #expect(isGone)
    }

    @Test func aShellThatIsNotThereIsGivenUp() {
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(UserShell.ask("/nonexistent/shell") == nil)
    }

    @Test func theFallbackHasTheUsualFolders() {
        defer { try? FileManager.default.removeItem(at: folder) }
        let shell = UserShell.fallback(environment: ["PATH": "/usr/bin:/usr/local/bin", "MINE": "1"])
        #expect(shell.path == ["/usr/bin", "/usr/local/bin", "/opt/homebrew/bin"])
        #expect(shell.exported.contains("MINE"))
        #expect(UserShell.fallback(environment: [:]).path.contains("/bin"))
    }

    @Test func programsAreTheFilesThatRun() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let run = try write("", to: "run")
        for name in ["a;b", "it's", ".hidden", "Zed", "g++"] { _ = try write("", to: name) }
        _ = try write("", to: "readme", mode: 0o644)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("folder"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: folder.appendingPathComponent("link").path, withDestinationPath: run)
        try FileManager.default.createSymbolicLink(atPath: folder.appendingPathComponent("broken").path, withDestinationPath: run + "x")
        let shell = UserShell(environment: ["PATH": "/nonexistent:\(folder.path):\(folder.path)"])
        #expect(shell.programs() == ["g++", "link", "run", "Zed"])
    }
}
