import AppKit
import SwiftUI
import SwiftTermEngine
import TerminalEngine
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
        let taken = try #require(KeyChord("cmd+k"))
        model.chord = taken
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

    private func press(_ typed: String, _ plain: String, _ code: UInt16, in window: NSWindow) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .option, timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: typed, charactersIgnoringModifiers: plain, isARepeat: false, keyCode: code))
    }

    /// Option-5 shows a panel, but on a German keyboard it types a bracket in a text.
    @Test(arguments: [("[", "5", 23 as UInt16), ("]", "6", 22), ("€", "2", 19)])
    func aDefaultOptionShortcutLeavesTypingToAText(typed: String, plain: String, code: UInt16) throws {
        let app = AppDelegate()
        let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        let window = NSWindow(contentRect: editor.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = editor
        window.makeFirstResponder(editor)
        editor.inputContext?.activate()
        defer { editor.inputContext?.deactivate() }
        #expect(try press(typed, plain, code, in: window).window === window)
        // Taken, so that the menu does not get it, and typed once.
        let chord = try #require(KeyChord("opt+\(plain)"))
        #expect(app.take(try press(typed, plain, code, in: window), chord))
        #expect(editor.string == typed)

        editor.isEditable = false
        #expect(!AppDelegate.isTyping(try press(typed, plain, code, in: window), chord, into: editor))
    }

    /// What a US keyboard types with Option and 1 to 6 gives way to the panels.
    @Test func aDefaultOptionShortcutWorksInATextOnAUSKeyboard() throws {
        let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        for (place, typed) in "¡™£¢∞§".enumerated() {
            let chord = try #require(KeyChord("opt+\(place + 1)"))
            #expect(Keybindings.defaults[chord] != nil)
            let event = try press(String(typed), "\(place + 1)", 18, in: window)
            #expect(!AppDelegate.isTyping(event, chord, into: NSTextView()))
        }
    }

    /// Option is Meta in a terminal, so the shortcut works there, until the
    /// user turns Meta off to type the keyboard's characters.
    @Test func aDefaultOptionShortcutWorksInATerminalWhileOptionIsMeta() throws {
        final class Typist: NSView, OptionTyping { var optionTypesCharacters = false }
        let view = Typist()
        let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let event = try press("[", "5", 23, in: window)
        let chord = try #require(KeyChord("opt+5"))
        #expect(!AppDelegate.isTyping(event, chord, into: view))
        view.optionTypesCharacters = true
        #expect(AppDelegate.isTyping(event, chord, into: view))

        let terminal = SwiftTermEngine().view
        #expect((terminal as? any OptionTyping)?.optionTypesCharacters == false)
    }
}
