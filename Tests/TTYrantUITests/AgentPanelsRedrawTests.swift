import AppKit
import SwiftUI
import Testing
import TTYrantKit
@testable import TTYrantUI

/// The panels' clocks move the elapsed times and nothing else. Serialized,
/// as the previews built are kept for the whole process.
@MainActor
@Suite(.serialized) struct AgentPanelsRedrawTests {
    private func send(_ json: String, to store: AgentStore) throws {
        store.apply(try #require(AgentEvent(paneID: "p", payload: Data(json.utf8))))
    }

    /// An agent with finished turns, each with a message in Markdown.
    private func model(turns: Int = 3) throws -> AgentsPanelModel {
        let store = AgentStore()
        try send(#"{"hook_event_name":"SessionStart","source":"startup","session_id":"s"}"#, to: store)
        for turn in 0..<turns { try finishTurn(turn, in: store) }
        let model = AgentsPanelModel(store: store)
        model.activePane = "p"
        return model
    }

    private func finishTurn(_ turn: Int, in store: AgentStore) throws {
        try send(#"{"hook_event_name":"UserPromptSubmit","prompt":"ask \#(turn)","session_id":"s"}"#, to: store)
        try send(
            #"{"hook_event_name":"Stop","session_id":"s","last_assistant_message":"**Redrawn** in `turn` \#(turn)"}"#,
            to: store)
    }

    private func show(_ view: NSView) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 800), styleMask: [.titled], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderBack(nil)
        view.layoutSubtreeIfNeeded()
        return window
    }

    /// Panels showing the same agent: its detail, and its row in the list.
    private func panels(_ model: AgentsPanelModel) -> [NSView] {
        [AgentDetailView.hosted(model), AgentsPanelView.hosted(model)]
    }

    /// How many of this suite's previews have been built: other suites show
    /// agents in the same process.
    private var built: Int { MarkdownPreview.built.count { $0.hasPrefix("**Redrawn**") } }

    /// Waits for previews to be built, for up to five seconds.
    private func previewsAreBuilt() async throws -> Bool {
        for _ in 0..<250 where built == 0 { try await Task.sleep(for: .milliseconds(20)) }
        return built > 0
    }

    @Test func theClockBuildsNoPreviewAgain() async throws {
        let model = try model()
        for panel in panels(model) {
            MarkdownPreview.built = []
            let window = show(panel)
            defer { window.close() }
            #expect(try await previewsAreBuilt())
            try await Task.sleep(for: .milliseconds(500))
            let before = built
            try await Task.sleep(for: .milliseconds(2500))
            #expect(built == before)
        }
    }

    /// A tool call changes the running turn, and no finished one.
    @Test func aToolCallDrawsOnlyTheRunningCardAgain() async throws {
        let model = try model()
        try send(#"{"hook_event_name":"UserPromptSubmit","prompt":"running","session_id":"s"}"#, to: model.store)
        TurnCard.built = []
        let window = show(AgentDetailView.hosted(model))
        defer { window.close() }
        #expect(try await cardsAreBuilt("ask 0"))
        try await Task.sleep(for: .milliseconds(500))

        // Another suite may change the theme meanwhile, which draws every
        // card again: one call that draws only the running one will do.
        var drewOnlyTheRunning = false
        for call in 0..<8 where !drewOnlyTheRunning {
            TurnCard.built = []
            try send(
                #"{"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"ls \#(call)"},"tool_use_id":"t\#(call)","session_id":"s"}"#,
                to: model.store)
            #expect(try await cardsAreBuilt("running"))
            try await Task.sleep(for: .milliseconds(300))
            drewOnlyTheRunning = !TurnCard.built.contains { $0.hasPrefix("ask") }
        }
        #expect(drewOnlyTheRunning)

        // A finished one that did change is drawn again.
        TurnCard.built = []
        let first = try #require(model.store.roster["p"]?.turns.first)
        model.show(FoundTurn(pane: "p", turn: first.id, query: SearchQuery("ask")))
        #expect(try await cardsAreBuilt("ask 0"))
    }

    /// What a card shows, and the pane its buttons act on, tell cards apart.
    @Test func cardsAreComparedByWhatTheyShowAndTheirPane() throws {
        let turns = try #require(try model().store.roster["p"]?.turns)
        let card = TurnCard(pane: "p", turn: turns[0])
        #expect(card == TurnCard(pane: "p", turn: turns[0], remove: { Issue.record("not called") }))
        #expect(card != TurnCard(pane: "q", turn: turns[0]))
        #expect(card != TurnCard(pane: "p", turn: turns[1]))
        #expect(card != TurnCard(pane: "p", turn: turns[0], font: .systemFont(ofSize: 20)))
        #expect(card != TurnCard(pane: "p", turn: turns[0], found: SearchQuery("ask")))
        var reviewed = turns[0]
        reviewed.reviewed.toggle()
        #expect(card != TurnCard(pane: "p", turn: reviewed))
    }

    /// Waits for the card with a prompt to be built, for up to five seconds.
    private func cardsAreBuilt(_ prompt: String) async throws -> Bool {
        for _ in 0..<250 where !TurnCard.built.contains(prompt) { try await Task.sleep(for: .milliseconds(20)) }
        return TurnCard.built.contains(prompt)
    }

    /// Changing tabs shows another agent's turns: the cards out of view are
    /// not waited for.
    @Test func aLongSessionBuildsOnlyTheCardsNearTheView() async throws {
        let model = try model(turns: 60)
        MarkdownPreview.built = []
        let window = show(AgentDetailView.hosted(model))
        defer { window.close() }
        #expect(try await previewsAreBuilt())
        try await Task.sleep(for: .milliseconds(500))
        #expect(built < 30)
    }

    @Test func aNewMessageAndANewFontBuildPreviews() async throws {
        let model = try model()
        for (index, panel) in panels(model).enumerated() {
            MarkdownPreview.built = []
            let window = show(panel)
            defer { window.close() }
            #expect(try await previewsAreBuilt())
            try await Task.sleep(for: .milliseconds(500))

            MarkdownPreview.built = []
            try finishTurn(10 + index, in: model.store)
            #expect(try await previewsAreBuilt())
            try await Task.sleep(for: .milliseconds(500))

            MarkdownPreview.built = []
            model.font = .systemFont(ofSize: CGFloat(20 + index))
            #expect(try await previewsAreBuilt())
        }
    }

    /// What a view looks like now.
    private func picture(of view: NSView) throws -> Data {
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return try #require(bitmap.tiffRepresentation)
    }

    @Test func anElapsedTimeCountsUntilItEnds() async throws {
        let start = Date(timeIntervalSinceNow: -5)
        for (end, counts) in [(nil, true), (start.addingTimeInterval(3), false)] as [(Date?, Bool)] {
            let view = NSHostingView(rootView: ElapsedTime(since: start, until: end).frame(width: 80, height: 30))
            let window = show(view)
            defer { window.close() }
            try await Task.sleep(for: .milliseconds(500))
            let before = try picture(of: view)
            try await Task.sleep(for: .milliseconds(2200))
            #expect(try (picture(of: view) != before) == counts)
        }
    }
}
