import Foundation
import Testing
@testable import TTYrantKit

@Suite struct KeyChordTests {
    @Test func onlyChordsWithCommandAreLeftToTheMenus() {
        #expect(KeyChord("cmd+opt+]")?.reachesMenus == true)
        #expect(KeyChord("opt+shift+]")?.reachesMenus == false)
        #expect(KeyChord("ctrl+tab")?.reachesMenus == false)
    }

    @Test func parsesModifiersAndKey() throws {
        let chord = try #require(KeyChord("Cmd+Shift+D"))
        #expect(chord.modifiers == [.command, .shift])
        #expect(chord.key == "d")
        #expect(chord.description == "shift+cmd+d")
    }

    @Test func parsesThePlusKey() {
        #expect(KeyChord("cmd++")?.key == "+")
        #expect(KeyChord("+")?.key == "+")
    }

    @Test func resolvesAliases() {
        #expect(KeyChord("command+return") == KeyChord("cmd+enter"))
        #expect(KeyChord("alt+esc") == KeyChord("opt+escape"))
        #expect(KeyChord("ctrl+f5")?.key == "f5")
    }

    @Test func rejectsNonsense() {
        #expect(KeyChord("") == nil)
        #expect(KeyChord("cmd+") == nil)
        #expect(KeyChord("hyper+k") == nil)
        #expect(KeyChord("cmd+banana") == nil)
        #expect(KeyChord("cmd+f99") == nil)
    }
}

@Suite struct KeybindingsTests {
    private func chord(_ text: String) -> KeyChord { KeyChord(text)! }

    @Test func everyDefaultChordParsesAndIsUnique() {
        let chords = ActionID.allCases.compactMap(\.defaultChord).map { KeyChord($0) }
        #expect(!chords.contains(nil))
        #expect(Set(chords).count == chords.count)
    }

    @Test func commandKClearsByDefault() {
        let bindings = Keybindings()
        #expect(bindings.bindings[chord("cmd+k")] == .action(.clear))
        #expect(bindings.chord(for: .clear) == chord("cmd+k"))
        #expect(bindings.problems.isEmpty)
    }

    @Test func userFileOverridesAddsAndRemoves() {
        let json = #"{"cmd+l": "terminal.clear", "cmd+w": null, "ctrl+shift+g": {"send": "git status\n"}}"#
        let bindings = Keybindings(userJSON: Data(json.utf8))
        #expect(bindings.bindings[chord("cmd+l")] == .action(.clear))
        #expect(bindings.bindings[chord("cmd+k")] == .action(.clear))
        #expect(bindings.bindings[chord("cmd+w")] == nil)
        #expect(bindings.chord(for: .closePane) == nil)
        #expect(bindings.bindings[chord("ctrl+shift+g")] == .sendText("git status\n"))
        #expect(bindings.problems.isEmpty)
    }

    @Test func reportsBadEntriesAndKeepsTheRest() {
        let json = #"{"cmd+banana": "terminal.clear", "cmd+j": "terminal.explode", "cmd+u": 7, "cmd+l": "terminal.clear"}"#
        let bindings = Keybindings(userJSON: Data(json.utf8))
        #expect(bindings.problems.count == 3)
        #expect(bindings.bindings[chord("cmd+l")] == .action(.clear))
    }

    @Test func aBrokenFileFallsBackToDefaults() {
        let bindings = Keybindings(userJSON: Data("[1, 2".utf8))
        #expect(bindings.problems.count == 1)
        #expect(bindings.bindings == Keybindings().bindings)
    }
}
