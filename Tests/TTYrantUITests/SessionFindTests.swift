import AppKit
import Testing
import TerminalEngine
import TTYrantKit
@testable import TTYrantUI

/// The find bar's button that searches a whole Claude session.
@MainActor
@Suite struct SessionFindTests {
    private func button(in pane: TerminalPane) -> NSButton? {
        func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        return all(pane.view).lazy.compactMap { $0 as? NSButton }
            .first { $0.title == "Search whole session" && !$0.isHiddenOrHasHiddenAncestor }
    }

    private func feed(_ pane: TerminalPane, _ text: String) { pane.engine.feed(Array(text.utf8)[...]) }

    @Test func aFullScreenClaudeIsSearchedFromTheFindBar() async throws {
        let archive = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: archive) }
        let store = AgentStore(archive: archive)
        let app = AppDelegate(connections: ConnectionStore(fileURL: nil), panels: PanelStore(), agents: store)
        let controller = TerminalWindowController(app: app)
        defer { controller.window?.close() }
        controller.newTab(directory: "/")
        let pane = try #require(controller.activePane as? TerminalPane)
        let name = try #require(controller.activePaneName)
        var isReady = false
        let started = pane.onPromptStarted
        pane.onPromptStarted = { started?(); isReady = true }
        await waitUntil { isReady && !pane.hasForegroundJob }

        // Another full-screen program.
        pane.send(text: "\(sleepsForGood)\r")
        await waitUntil { pane.busyWith == "sleep" }
        feed(pane, "\u{1b}[?1049h")
        pane.find(.showFindInterface)
        #expect(pane.engine.isFullScreen && pane.engine.isFinding && button(in: pane) == nil)
        feed(pane, "\u{1b}[?1049l")
        pane.find(.hideFindInterface)
        isReady = false
        pane.send(text: "\u{3}")
        await waitUntil { isReady && !pane.hasForegroundJob }

        // The shell.
        pane.find(.showFindInterface)
        #expect(button(in: pane) == nil)
        pane.find(.hideFindInterface)

        // A stand-in that goes by Claude's name holds the terminal.
        pane.send(text: "(exec -a claude \(sleepsForGood))\r")
        await waitUntil { pane.runsClaude }
        func apply(_ fields: [String: Any]) throws {
            let payload = try JSONSerialization.data(withJSONObject: fields)
            store.apply(try #require(AgentEvent(paneID: name, payload: payload)))
        }
        try apply(["hook_event_name": "SessionStart", "source": "startup", "session_id": "s"])
        for (prompt, reply) in [("fix the popover", "It was the triage list."), ("go on", "Done.")] {
            try apply(["hook_event_name": "UserPromptSubmit", "prompt": prompt, "session_id": "s"])
            try apply(["hook_event_name": "Stop", "session_id": "s", "last_assistant_message": reply])
        }
        pane.find(.showFindInterface)
        #expect(pane.runsClaude && button(in: pane) == nil, "not full screen")

        // The button comes and goes with the full screen while the bar is open.
        feed(pane, "\u{1b}[?1049h")
        await waitUntil { button(in: pane) != nil }
        let shown = try #require(button(in: pane))
        let bar = try #require(shown.superview?.superview)
        bar.layoutSubtreeIfNeeded()
        #expect(shown.frame.width > 0 && bar.bounds.contains(shown.convert(shown.bounds, to: bar)))
        func field(in view: NSView) -> NSSearchField? {
            view as? NSSearchField ?? view.subviews.lazy.compactMap(field).first
        }
        func note() -> Bool {
            func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
            return all(bar).contains {
                ($0 as? NSTextField)?.stringValue.hasPrefix("Not found in prompts") == true && !$0.isHiddenOrHasHiddenAncestor
            }
        }
        let search = try #require(field(in: bar))
        let width = bar.fittingSize.width
        search.stringValue = "nowhere"
        shown.sendAction(shown.action, to: shown.target)
        await waitUntil { note() }
        #expect(note() && controller.agentsModel.found == nil)
        #expect(bar.fittingSize.width == width)
        // Typing takes the line away.
        search.stringValue = "Triage"
        search.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: search))
        #expect(!note())
        shown.sendAction(shown.action, to: shown.target)
        await waitUntil { controller.agentsModel.found != nil }
        let first = try #require(store.roster[name]?.turns.first)
        #expect(controller.agentsModel.found == FoundTurn(pane: name, turn: first.id, query: SearchQuery("Triage")))
        #expect(pane.engine.isFinding)

        feed(pane, "\u{1b}[?1049l")
        await waitUntil { button(in: pane) == nil }
        #expect(button(in: pane) == nil)
    }
}
