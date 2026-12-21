import Testing
import TTYrantKit
@testable import TTYrantUI

@MainActor
@Suite struct AgentsPanelModelTests {
    private func model(agents panes: [String]) -> AgentsPanelModel {
        let store = AgentStore()
        for pane in panes { store.apply(AgentEvent(paneID: pane, name: "SessionStart")) }
        return AgentsPanelModel(store: store)
    }

    @Test func aPinHoldsTheDetailUntilUnpinned() {
        let model = model(agents: ["one", "two"])
        model.activePane = "two"
        model.togglePin()
        #expect(model.isPinned)

        // Leaving and coming back keeps it.
        model.activePane = "one"
        #expect(model.detailed?.paneID == "two")
        model.activePane = "two"
        model.activePane = "one"
        #expect(model.isPinned)
        #expect(model.detailed?.paneID == "two")

        model.togglePin()
        #expect(!model.isPinned)
        #expect(model.detailed?.paneID == "one")
    }
}
