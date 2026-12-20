import Foundation
import Testing
@testable import TTYrantKit

@Suite struct ShellCommandBindingTests {
    private func chord(_ text: String) -> KeyChord { KeyChord(text)! }

    @Test func readsCommandsInTheBackgroundAndInPanes() {
        let keybindings = Keybindings(userJSON: Data(#"""
            {"cmd+shift+o": {"run": "open ."}, "cmd+opt+g": {"run": "lazygit", "in": "splitRight"}}
            """#.utf8))
        #expect(keybindings.problems.isEmpty)
        #expect(keybindings.bindings[chord("cmd+shift+o")] == .runCommand(ShellCommand("open .")))
        #expect(keybindings.bindings[chord("cmd+opt+g")] == .runCommand(ShellCommand("lazygit", in: .splitRight)))
        #expect(keybindings.commandBindings.map(\.command.command) == ["lazygit", "open ."])
    }

    @Test func skipsAnUnknownPlace() {
        let keybindings = Keybindings(userJSON: Data(#"{"cmd+opt+g": {"run": "lazygit", "in": "window"}}"#.utf8))
        #expect(keybindings.bindings[chord("cmd+opt+g")] == nil)
        #expect(keybindings.problems.count == 1)
        #expect(keybindings.problems.first?.contains("\"window\"") == true)
    }

    @Test func writesCommandsBackAsTheyWereRead() throws {
        var keybindings = Keybindings()
        keybindings.setCommand(ShellCommand("open ."), for: chord("cmd+shift+o"))
        keybindings.setCommand(ShellCommand("htop", in: .tab), for: chord("cmd+opt+h"))
        let object = try #require(JSONSerialization.jsonObject(with: keybindings.encoded()) as? [String: Any])
        // The background is the default, so it is left out.
        #expect(object["shift+cmd+o"] as? [String: String] == ["run": "open ."])
        #expect(object["opt+cmd+h"] as? [String: String] == ["run": "htop", "in": "tab"])
        #expect(Keybindings(userJSON: keybindings.encoded()) == keybindings)
    }

    @Test func aCommandTakesItsChordFromAnAction() {
        var keybindings = Keybindings()
        keybindings.setCommand(ShellCommand("open ."), for: chord("cmd+k"))
        #expect(keybindings.chord(for: .clear) == nil)
        keybindings.removeBinding(chord("cmd+k"))
        #expect(keybindings.bindings[chord("cmd+k")] == nil)
    }

    @Test func versionTwoKeepsOlderBuildsFromSavingOverCommands() {
        #expect(FileFormat.keybindings.currentVersion == 2)
        let old = FileFormat.keybindings.read(Data(#"{"cmd+k": null}"#.utf8))
        #expect(old.status == .upgraded(from: 1))
        #expect(Keybindings(userJSON: old.body).problems.isEmpty)
    }

    @Test func findHasTheUsualChords() {
        let keybindings = Keybindings()
        #expect(keybindings.chord(for: .find) == chord("cmd+f"))
        #expect(keybindings.chord(for: .findNext) == chord("cmd+g"))
        #expect(keybindings.chord(for: .findPrevious) == chord("cmd+shift+g"))
        #expect(keybindings.chord(for: .useSelectionForFind) == chord("cmd+e"))
    }
}

@Suite struct ShellCommandRunTests {
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func runsInTheGivenFolder() throws {
        let directory = try folder()
        let outcome = ShellCommand("touch ran-here").runInBackground(shell: "/bin/sh", directory: directory.path)
        #expect(outcome.succeeded)
        #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent("ran-here").path))
    }

    @Test func aFailureKeepsTheLastErrorLines() {
        let script = "for i in 1 2 3 4 5 6 7 8 9 10; do echo line $i >&2; done; exit 3"
        let outcome = ShellCommand(script).runInBackground(shell: "/bin/sh", directory: nil)
        #expect(outcome.status == 3)
        #expect(!outcome.succeeded)
        #expect(outcome.errorTail.split(separator: "\n").count == ShellCommand.errorTailLines)
        #expect(outcome.errorTail.hasSuffix("line 10"))
    }

    @Test func aShellThatIsNotThereIsAFailure() {
        let outcome = ShellCommand("true").runInBackground(shell: "/nonexistent/shell", directory: nil)
        #expect(outcome.status == -1)
        #expect(outcome.errorTail.contains("Could not start"))
    }
}
