import AppKit
import SwiftUI
import Testing
import TTYrantKit
@testable import TTYrantUI

@MainActor
@Suite struct SilentClaudeNoteTests {
    @Test func aPaneIsNamedUntilItsClaudeReports() throws {
        let store = AgentStore()
        let start = Date(timeIntervalSince1970: 1000)
        store.look(atPanesRunningClaude: ["p", "q"], at: start)
        #expect(store.silentPanes == [])
        store.look(atPanesRunningClaude: ["p", "q"], at: start + 30)
        #expect(store.silentPanes == ["p", "q"])
        // At once, not at the next look.
        let json = #"{"hook_event_name":"SessionStart","source":"startup","session_id":"s"}"#
        store.apply(try #require(AgentEvent(paneID: "p", payload: Data(json.utf8))))
        #expect(store.silentPanes == ["q"])
        store.look(atPanesRunningClaude: ["p"], at: start + 35)
        #expect(store.silentPanes == [])
    }

    @Test func theNoteFitsANarrowPanel() {
        let height = { (width: CGFloat) in
            NSHostingController(rootView: SilentClaudeNote(count: 2).frame(width: width))
                .sizeThatFits(in: NSSize(width: width, height: 10_000)).height
        }
        #expect(height(200) > height(500))
    }
}
