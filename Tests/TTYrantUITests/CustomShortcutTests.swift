import AppKit
import SwiftUI
import Testing
import TTYrantKit
@testable import TTYrantUI

@MainActor @Suite struct CustomShortcutTests {
    private let store = KeybindingStore()

    @Test func nothingIsSavedUntilItIsWhole() throws {
        let model = CustomShortcutModel(store: store)
        var closed = 0
        model.onClose = { closed += 1 }
        #expect(!model.showsProblems)
        model.add()
        #expect(model.showsProblems && model.chordProblem != nil && model.contentProblem != nil)
        let chord = try #require(KeyChord("ctrl+opt+g"))
        model.chord = chord
        model.add()
        #expect(closed == 0 && store.keybindings.bindings[chord] == nil)
        model.text = #"git status\n"#
        model.add()
        #expect(closed == 1 && store.keybindings.bindings[chord] == .sendText("git status\n"))
    }

    @Test func takenKeysSayWhoseTheyAreAndGoToTheNewOne() throws {
        let model = CustomShortcutModel(store: store)
        model.chord = try #require(KeyChord("cmd+k"))
        #expect(model.holder == "Clear")
        model.kind = .command
        model.command = "  "
        #expect(model.contentProblem != nil)
        model.command = "make"
        model.place = .tab
        #expect(store.keybindings.chord(for: .clear) != nil)
        model.add()
        #expect(store.keybindings.bindings[try #require(KeyChord("cmd+k"))] == .runCommand(ShellCommand("make", in: .tab)))
        #expect(store.keybindings.chord(for: .clear) == nil)
    }

    /// It records as it opens, then the text has the keyboard.
    @Test func itStartsByRecording() async throws {
        let parent = NSWindow(
            contentRect: NSRect(x: -4000, y: 0, width: 900, height: 700), styleMask: .titled, backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        let model = CustomShortcutModel(store: store)
        let dialog = try #require(DialogSheet.show(CustomShortcutSheet(model: model), titled: "New", on: parent))
        defer { dialog.close() }
        let chord = try #require(KeyChord("ctrl+opt+g"))
        let recorder = ChordRecorder.shared
        #expect(await waitUntil { recorder.activeField != nil })
        #expect(recorder.take(chord))
        #expect(model.chord == chord && recorder.activeField == nil)
    }

    /// Through the editor of a query tab, as typing goes: it can be undone.
    @Test func textIsTypedInAnEditorToo() throws {
        let pane = QueryPane(
            settings: ["text": "select x"], appearance: Appearance(), connections: ConnectionStore(fileURL: nil))
        let editor = try #require(pane.keyView as? NSTextView)
        editor.setSelectedRange(NSRange(location: 7, length: 1))
        #expect(AppDelegate.type("*\nfrom\torders\u{1b}", into: editor))
        #expect(editor.string == "select *\nfrom\torders")
        #expect(pane.isEdited)
        editor.isEditable = false
        #expect(!AppDelegate.type("no", into: editor))
        #expect(!AppDelegate.type("no", into: nil))
    }

    /// Option-5 shows a panel, but on a German keyboard it types a bracket.
    @Test func aDefaultOptionShortcutLeavesPlainCharactersToAText() throws {
        func press(_ typed: String, _ plain: String = "5", flags: NSEvent.ModifierFlags = .option) throws -> NSEvent {
            try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                characters: typed, charactersIgnoringModifiers: plain, isARepeat: false, keyCode: 23))
        }
        let editor = NSTextView()
        let option = try #require(KeyChord("opt+5"))
        #expect(AppDelegate.isTyping(try press("["), option, into: editor))
        #expect(!AppDelegate.isTyping(try press("∞"), option, into: editor))
        #expect(!AppDelegate.isTyping(try press("["), option, into: NSView()))
        #expect(!AppDelegate.isTyping(try press("5", flags: .command), try #require(KeyChord("cmd+5")), into: editor))
        editor.isEditable = false
        #expect(!AppDelegate.isTyping(try press("["), option, into: editor))
    }
}
