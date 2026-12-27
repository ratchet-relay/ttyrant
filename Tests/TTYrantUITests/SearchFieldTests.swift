import AppKit
import SwiftUI
import Testing
@testable import TTYrantUI

@MainActor
@Suite struct SearchFieldTests {
    private final class Log {
        var text = "font"
        var steps: [Int] = []
        var submits = 0
    }

    private func make(_ log: Log, submits: Bool = true) -> (SearchField.Coordinator, NSSearchField) {
        let view = SearchField(
            text: Binding(get: { log.text }, set: { log.text = $0 }),
            onStep: {
                log.steps.append($0)
                return true
            },
            onSubmit: submits ? { log.submits += 1 } : nil)
        let field = NSSearchField()
        field.stringValue = log.text
        return (SearchField.Coordinator(view), field)
    }

    private func press(_ command: Selector, _ made: (SearchField.Coordinator, NSSearchField)) -> Bool {
        made.0.control(made.1, textView: NSTextView(), doCommandBy: command)
    }

    @Test func escapeClearsItOnceAndIsThenLeftAlone() {
        let log = Log()
        let made = make(log)
        #expect(press(#selector(NSResponder.cancelOperation), made))
        #expect(log.text.isEmpty && made.1.stringValue.isEmpty)
        #expect(!press(#selector(NSResponder.cancelOperation), made))
    }

    @Test func theArrowsStepAndReturnSubmits() {
        let log = Log()
        let made = make(log)
        #expect(press(#selector(NSResponder.moveUp), made) && press(#selector(NSResponder.moveDown), made))
        #expect(log.steps == [-1, 1])
        #expect(press(#selector(NSResponder.insertNewline), made) && log.submits == 1)
        #expect(!press(#selector(NSResponder.insertNewline), make(log, submits: false)))
    }

    @Test func typingAndTheClearButtonSetTheText() {
        let log = Log()
        let (coordinator, field) = make(log)
        field.stringValue = "tab"
        coordinator.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        #expect(log.text == "tab")
        field.stringValue = ""
        coordinator.changed(field)
        #expect(log.text.isEmpty)
    }

    /// What Find does with the Settings window in front.
    @Test func findingInSettingsGivesTheSearchFieldTheKeyboard() async throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let settings = SettingsWindowController(
            keybindings: KeybindingStore(),
            appearance: AppearanceStore(fileURL: folder.appendingPathComponent("config.json"), isDark: { true }),
            accounts: AccountStore(), agents: AgentStore(), plugins: PluginStore(sources: { [] }),
            openFile: { _ in }, newShortcut: {}, scrollbackOver: { _ in 0 })
        let window = try #require(settings.window)
        window.orderBack(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(300))
        window.contentView?.layoutSubtreeIfNeeded()
        func isSearching() -> Bool { (window.firstResponder as? NSTextView)?.delegate is NSSearchField }

        #expect(!isSearching())
        settings.find()
        #expect(isSearching())
        // Pressed again, it stays there.
        settings.find()
        #expect(isSearching())
    }
}
