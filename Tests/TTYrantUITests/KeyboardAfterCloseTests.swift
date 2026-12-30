import AppKit
import SwiftUI
import Testing
import TTYrantKit
@testable import TTYrantUI

/// Who has the keyboard after a tab or a pane closed by itself, when it was in
/// a view that turns to the next tab or pane.
@MainActor
@Suite struct KeyboardAfterCloseTests {
    private let app = AppDelegate(connections: ConnectionStore(fileURL: nil))
    private let window: TerminalWindowController

    init() {
        window = TerminalWindowController(app: app)
        window.newTab(directory: "/tmp")
    }

    private var responder: NSResponder? { window.window?.firstResponder }
    private var paneHasKeyboard: Bool { responder === window.activePane?.keyView }

    private func active() throws -> PaneID { try #require(window.layout.selected?.activePane) }

    private func views<V: NSView>(_ type: V.Type, in view: NSView?) -> [V] {
        guard let view else { return [] }
        return (view as? V).map { [$0] } ?? view.subviews.flatMap { views(type, in: $0) }
    }

    /// Opens the selected tab's bar and types in it.
    private func broadcast(_ line: String) throws -> NSTextView {
        window.toggleBroadcastBar()
        let editor = try #require(responder as? NSTextView)
        editor.insertText(line, replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(editor.string == line)
        return editor
    }

    @Test func theNextTabsBarDoesNotGetWhatWasTypedForAnother() throws {
        defer { window.window?.close() }
        window.toggleBroadcastBar()
        window.newTab(directory: "/tmp")
        _ = try broadcast("rm x")
        window.remove(try active())
        #expect(window.isBroadcastBarOpen && paneHasKeyboard)
        let bars = views(BroadcastBar.self, in: window.window?.contentView)
        let bar = try #require(bars.first)
        bar.takeKeyboard()
        #expect((responder as? NSTextView)?.string.isEmpty == true)
    }

    @Test(arguments: [false, true]) func theBarKeepsTheKeyboardWhileItsTabIsOnShow(aTabBehindCloses: Bool) throws {
        defer { window.window?.close() }
        let first = try active()
        if aTabBehindCloses { window.newTab(directory: "/tmp") } else { window.split(.horizontal) }
        let editor = try broadcast("ls")
        window.remove(aTabBehindCloses ? first : try active())
        #expect(responder === editor && editor.string == "ls")
    }

    /// The commit box commits in the working tree of the pane on show.
    @Test(arguments: [false, true]) func aCommitMessageIsLeftOnlyWithItsPane(itsPaneCloses: Bool) async throws {
        defer { window.window?.close() }
        let first = try active()
        window.newTab(directory: "/tmp")
        if !window.layout.isShowing(TerminalWindowController.gitPanel) { window.togglePanel(TerminalWindowController.gitPanel) }
        window.gitModel.status = GitStatus(root: "/repo", porcelain: Data("1 M. N... 100644 100644 100644 a b a.txt\0".utf8))
        let panel = window.keyboardPanels[TerminalWindowController.gitPanel]
        await waitUntil { !views(NSTextView.self, in: panel).isEmpty }
        let boxes = views(NSTextView.self, in: panel)
        let box = try #require(boxes.first)
        window.window?.makeFirstResponder(box)
        #expect(responder === box)
        window.remove(itsPaneCloses ? try active() : first)
        #expect(itsPaneCloses ? paneHasKeyboard : responder === box)
    }

    /// The field to add a ticket goes with the agent the details are about.
    @Test(arguments: [false, true]) func aFieldInTheDetailsIsLeftOnlyWithItsAgent(itsAgentCloses: Bool) throws {
        defer { window.window?.close() }
        let agent = try active()
        window.newTab(directory: "/tmp")
        let other = try active()
        window.newTab(directory: "/tmp")
        let json = #"{"hook_event_name":"SessionStart","session_id":"s"}"#
        app.agents.apply(try #require(AgentEvent(paneID: agent.rawValue.uuidString, payload: Data(json.utf8))))
        // Pinned while its tab is on show, to stay there with another one.
        window.showTab(at: 0)
        window.agentsModel.togglePin()
        window.showLastTab()
        #expect(window.agentsModel.detailed?.paneID == agent.rawValue.uuidString)
        window.togglePanel(TerminalWindowController.agentDetailPanel)
        // Stands in for the ticket's field, which needs a plugin.
        let hosts = views(NSHostingView<AgentDetailView>.self, in: window.window?.contentView)
        let details = try #require(hosts.first)
        let field = NSTextField(string: "")
        details.addSubview(field)
        window.window?.makeFirstResponder(field)
        #expect(field.currentEditor() != nil)
        window.remove(itsAgentCloses ? agent : other)
        #expect(itsAgentCloses ? paneHasKeyboard : field.currentEditor() != nil)
    }
}
