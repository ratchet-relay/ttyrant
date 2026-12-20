import Foundation
import Testing
@testable import TTYrantKit

@Suite struct ClosedTabsTests {
    private func closed(_ index: Int) -> ClosedTab {
        let pane = PaneID()
        return ClosedTab(
            tab: Tab(pane: pane), panes: [SavedState.Pane(id: pane, directory: "/tmp/\(index)")],
            workspace: WorkspaceID(), index: index)
    }

    @Test func theLatestComesBackFirstAndOnlyTheLastTwentyAreKept() {
        var tabs = ClosedTabs()
        #expect(tabs.takeLatest() == nil)
        for index in 0..<25 { tabs.remember(closed(index)) }
        #expect(tabs.tabs.count == ClosedTabs.limit)
        #expect(tabs.takeLatest()?.index == 24)
        #expect(tabs.takeLatest()?.index == 23)
        #expect(tabs.tabs.first?.index == 5)
    }

    @Test func reopenTakesCommandShiftTAndTheQueryTabMoves() {
        #expect(ActionID.reopenClosedTab.defaultChord == "cmd+shift+t")
        #expect(ActionID.newQueryTab.defaultChord == "cmd+opt+t")
        let chords = ActionID.allCases.compactMap(\.defaultChord)
        #expect(Set(chords).count == chords.count)
    }
}
