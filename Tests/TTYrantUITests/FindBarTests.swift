import AppKit
import SwiftTermEngine
import Testing
@testable import TTYrantKit
@testable import TTYrantUI

/// The terminal's find bar in the tabs that are not terminals.
@MainActor
@Suite struct FindBarTests {
    private func all<V: NSView>(_ type: V.Type, in view: NSView) -> [V] {
        ((view as? V).map { [$0] } ?? []) + view.subviews.flatMap { all(type, in: $0) }
    }

    private func wait(_ what: String, until isTrue: () -> Bool) async throws {
        for _ in 0..<100 where !isTrue() { try await Task.sleep(for: .milliseconds(20)) }
        try #require(isTrue(), "\(what)")
    }

    private func type(_ text: String, code: UInt16 = 0, in window: NSWindow) throws {
        for kind in [NSEvent.EventType.keyDown, .keyUp] {
            window.sendEvent(
                try #require(
                    NSEvent.keyEvent(
                        with: kind, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                        context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)))
        }
    }

    /// Opens Find, types, checks a box, steps, closes with Escape, and opens it again.
    private func drive(
        _ view: NSView, name: String, find: () -> Void, isFinding: () -> Bool, text: () -> String,
        options: () -> SearchQuery.Options, steps: () -> Int
    ) async throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = view
        window.orderFront(nil)
        defer { window.close() }
        find()
        try await wait("the field has the keyboard") { window.firstResponder is NSText }
        let bar = try #require(all(FindBarView.self, in: view).first)
        #expect(bar.frame.width <= 520 && bar.frame.height > 20)

        // A bracket moves between a review's files, but not from the field.
        for key in ["[", "]"] { try type(key, in: window) }
        try await wait("typed brackets") { text() == "[]" }
        for _ in 0..<2 { try type("\u{7f}", code: 51, in: window) }
        for key in "needle" { try type(String(key), in: window) }
        try await wait("typed") { text() == "needle" }
        // The field sends its action a moment later: no step to the next match.
        let typed = steps()
        try await Task.sleep(for: .milliseconds(800))
        #expect(steps() == typed)
        for box in all(NSButton.self, in: bar) where box.title == "Word" || box.title == "Aa" {
            // Not performClick: it runs the run loop, and that can end the whole test run.
            box.state = .on
            box.sendAction(box.action, to: box.target)
        }
        try await wait("options") { options() == .init(isCaseSensitive: true, isWholeWord: true) }
        let before = steps()
        try type("\r", code: 36, in: window)
        try await wait("return steps") { steps() > before }

        if let folder = ProcessInfo.processInfo.environment["FIND_BAR_PNG"] {
            let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: image)
            try image.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(folder)/\(name).png"))
        }

        try type("\u{1b}", code: 53, in: window)
        try await wait("closed") { !isFinding() && all(FindBarView.self, in: view).isEmpty }
        try await Task.sleep(for: .milliseconds(800))
        #expect(!isFinding())
        find()
        try await wait("open again") { window.firstResponder is NSText }
        // It keeps the text and the options, as a terminal's does.
        let again = try #require(all(FindBarView.self, in: view).first)
        #expect(again.text == "needle")
        #expect(all(NSButton.self, in: again).filter { $0.state == .on && $0.title == "Word" }.count == 1)
    }

    @Test func aReviewHasIt() async throws {
        var turn = Agent.Turn(id: 1, prompt: "a needle, needles", started: Date(timeIntervalSince1970: 10))
        turn.ended = Date(timeIntervalSince1970: 20)
        turn.message = "The needle is found."
        let model = ReviewModel(agentPane: "p", turn: turn, agentTitle: "repo", store: nil)
        let pane = ReviewPane(model: model, appearance: Appearance())
        try await drive(
            pane.view, name: "review", find: { _ = pane.performFind(.showFindInterface) }, isFinding: { model.isFinding },
            text: { model.findText }, options: { model.findOptions }, steps: { model.matchCount })
    }

    @Test func aSubagentsTabHasIt() async throws {
        var subagent = Agent.Subagent(id: "a", type: "Explore", started: Date(timeIntervalSince1970: 10))
        subagent.tools = ["needle", "a needle"].enumerated().map {
            Agent.ToolCall(id: $0.offset, name: "Grep", detail: $0.element, date: Date(timeIntervalSince1970: 15), isSubagent: true)
        }
        let model = SubagentModel(
            saved: .init(agentPane: "p", agentTitle: "repo", subagent: subagent, sessionTranscript: nil), store: nil)
        defer { model.stop() }
        let pane = SubagentPane(model: model, appearance: Appearance())
        try await drive(
            pane.view, name: "subagent", find: { model.find(.showFindInterface) }, isFinding: { model.isFinding },
            text: { model.findText }, options: { model.findOptions }, steps: { model.scrolls })
    }
}
