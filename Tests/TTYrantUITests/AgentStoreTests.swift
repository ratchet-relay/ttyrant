import Foundation
import Testing
import TTYrantKit
@testable import TTYrantUI

@MainActor
@Suite struct AgentStoreTests {
    private func event(_ name: String, pane: String) -> AgentEvent {
        AgentEvent(paneID: pane, name: name)
    }

    @Test func anAgentCallsForTheUserUnlessTheyAreLooking() {
        let store = AgentStore()
        var called: [String] = []
        var changes = 0
        store.isWatched = { $0 == "watched" }
        store.onNeedsUser = { called.append($0.paneID) }
        store.onAttentionChange = { changes += 1 }

        store.apply(event("UserPromptSubmit", pane: "watched"))
        store.apply(event("UserPromptSubmit", pane: "elsewhere"))
        store.apply(event("Stop", pane: "watched"))
        #expect(called.isEmpty)
        #expect(store.roster.needingAttention.isEmpty)
        #expect(changes == 0)

        store.apply(event("Stop", pane: "elsewhere"))
        #expect(called == ["elsewhere"])
        #expect(store.roster.needingAttention == ["elsewhere"])
        #expect(changes == 1)

        // Looked at: quiet again, and still done.
        store.seen(pane: "elsewhere")
        #expect(store.roster.needingAttention.isEmpty)
        #expect(store.roster["elsewhere"]?.state == .done)
        #expect(changes == 2)

        // Working again takes the call back too.
        store.apply(event("UserPromptSubmit", pane: "elsewhere"))
        store.apply(event("PermissionRequest", pane: "elsewhere"))
        #expect(called == ["elsewhere", "elsewhere"])
        store.apply(event("PostToolUse", pane: "elsewhere"))
        #expect(store.roster.needingAttention.isEmpty)
    }
}
