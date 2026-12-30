import AppKit
import SwiftUI
import Testing
import TTYrantKit
@testable import TTYrantUI

@MainActor @Suite struct DialogTests {
    private func window() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: -4000, y: 0, width: 1000, height: 800), styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return window
    }

    /// Presses a key until it did what it is for: its button may not be there yet.
    private func press(_ character: String, code: UInt16, in window: NSWindow, until isDone: () -> Bool) async throws {
        let event = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: character, charactersIgnoringModifiers: character, isARepeat: false, keyCode: code))
        let isDone = await waitUntil(every: .milliseconds(20)) {
            if !isDone() { _ = window.performKeyEquivalent(with: event) }
            return isDone()
        }
        #expect(isDone, "key \(code) did nothing")
    }

    /// Return takes the marked database and Escape leaves. What only works in
    /// the key window is not looked at: other tests' windows take that away.
    @Test func returnAndEscapeWorkInBothSteps() async throws {
        let parent = window()
        let model = ConnectionSheetModel(registry: Drivers.registry, editing: nil, taken: [])
        let dialog = try #require(DialogSheet.show(ConnectionSheet(model: model), titled: "New Connection", on: parent))
        model.onCancel = { dialog.close() }
        let sheet = try #require(parent.attachedSheet)
        try await press("\r", code: 36, in: sheet) { !model.isChoosingDriver }
        #expect(model.driverID == Drivers.registry.drivers.first?.id && parent.attachedSheet === sheet)
        // Return is now the main button, which finds the host missing.
        try await press("\r", code: 36, in: sheet) { model.showsProblems }
        try await press("\u{1B}", code: 53, in: sheet) { parent.attachedSheet == nil }
    }

    @Test func returnAndEscapeWorkInNewAgent() async throws {
        let parent = window()
        let model = NewAgentModel(directory: "/no/such/directory")
        let dialog = try #require(DialogSheet.show(NewAgentSheet(model: model), titled: "New Agent", on: parent))
        model.onCancel = { dialog.close() }
        let sheet = try #require(parent.attachedSheet)
        try await press("\r", code: 36, in: sheet) { model.directoryProblem != nil }
        try await press("\u{1B}", code: 53, in: sheet) { parent.attachedSheet == nil }
    }

    @Test func returnAndEscapeWorkInNewMacro() async throws {
        let parent = window()
        var chosen: Macro.Kind?
        var dialog: DialogSheet?
        let chooser = NewMacroChooser(choose: { chosen = $0 }, cancel: { dialog?.close() })
        dialog = DialogSheet.show(chooser, titled: "New Macro", on: parent)
        let sheet = try #require(parent.attachedSheet)
        try await press("\r", code: 36, in: sheet) { chosen == .command }
        try await press("\u{1B}", code: 53, in: sheet) { parent.attachedSheet == nil }
    }

    /// A dialog that asked for more than its width lost the edges of its outer cards.
    @Test(arguments: 2...4) func theCardsFitTheDialog(count: Int) {
        let titles = ["PostgreSQL", "SQL Server", "MySQL", "PostgreSQL"]
        let chooser = DialogChooser(
            title: "New", question: "Which?", choices: titles.prefix(count).enumerated().map { .init(id: "\($0)", title: $1, icon: .server, color: .red) },
            choose: { _ in }, cancel: {})
        #expect(NSHostingView(rootView: chooser).fittingSize.width == DialogChooser.width)
        let cards = DialogChooser.Cards(count: count)
        for title in titles {
            let width = (title as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: cards.title, weight: .semibold)]).width
            #expect(width <= cards.width - 2 * cards.padding, "\(title)")
        }
    }

    @Test func aSecondDialogDoesNotGoOnTheSameWindow() throws {
        let parent = window()
        let first = try #require(DialogSheet.show(Text("1"), titled: "1", on: parent))
        #expect(DialogSheet.show(Text("2"), titled: "2", on: parent) == nil)
        first.close()
        #expect(parent.attachedSheet == nil)
        let third = DialogSheet.show(Text("3"), titled: "3", on: parent)
        #expect(third != nil)
        third?.close()
    }
}
