import AppKit
import Testing
import TerminalEngine
@testable import TTYrantUI

@MainActor
@Suite struct FindBarEditTests {
    /// Paste and the other Edit commands are the terminal's only while the
    /// terminal itself has the keyboard: in its find bar's field they are the
    /// field's, though the pane still has the keyboard and takes Find Next.
    @Test func theFindBarsFieldKeepsTheEditCommands() throws {
        let app = AppDelegate()
        let controller = TerminalWindowController(app: app)
        defer { controller.window?.close() }
        controller.newTab(directory: nil)
        let pane = try #require(controller.activePane as? TerminalPane)
        let window = try #require(controller.window)
        window.makeFirstResponder(pane.keyView)
        #expect(controller.terminalTakingEdits === pane)

        pane.engine.performFind(.showFindInterface)
        #expect(window.firstResponder is NSText)
        #expect(controller.paneWithKeyboard === pane)
        #expect(controller.terminalTakingEdits == nil)

        pane.engine.performFind(.hideFindInterface)
        #expect(controller.terminalTakingEdits === pane)
    }
}
