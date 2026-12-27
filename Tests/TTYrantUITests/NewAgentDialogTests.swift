import AppKit
import SwiftUI
import Testing
@testable import TTYrantUI

@MainActor
@Suite struct NewAgentDialogTests {
    private func model(in window: NSWindow) throws -> NewAgentModel {
        let sheet = try #require(window.attachedSheet)
        return try #require(sheet.contentViewController as? NSHostingController<NewAgentSheet>).rootView.model
    }

    /// The dialog in any directory, and the agent in the same terminal.
    @Test func theAgentStartsInTheSameTerminalWhenAskedTo() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("ttyrant new agent \(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let app = AppDelegate()
        let controller = TerminalWindowController(app: app)
        let window = try #require(controller.window)
        defer { window.close() }
        controller.newTab(directory: "/")
        let pane = try #require(controller.activePane as? TerminalPane)
        var isReady = false
        pane.onPromptStarted = { isReady = true }
        await waitUntil { isReady && !pane.hasForegroundJob }

        controller.newAgent()
        #expect(try model(in: window).directory == "/")
        #expect(try model(in: window).mainWorktree == nil)
        #expect(try model(in: window).needsNewTab == nil)
        try model(in: window).onCancel()

        controller.agentCommand = "touch started"
        controller.showAgentSheet(NewAgentModel(directory: base.path))
        let asked = try model(in: window)
        asked.wantsNewTab = false
        asked.create()
        let marker = base.appendingPathComponent("started").path
        await waitUntil { FileManager.default.fileExists(atPath: marker) }
        #expect(FileManager.default.fileExists(atPath: marker))
        #expect(controller.layout.allTabs.count == 1)

        // A stand-in that goes by Claude's name holds the terminal.
        await waitUntil { !pane.hasForegroundJob }
        pane.send(text: "(exec -a claude \(sleepsForGood))\r")
        await waitUntil { pane.runsClaude }
        controller.newAgent()
        #expect(try model(in: window).needsNewTab == "Claude is already running in this terminal.")
        #expect(try model(in: window).opensNewTab)
        try model(in: window).onCancel()
    }
}
