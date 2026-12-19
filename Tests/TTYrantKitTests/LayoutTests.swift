import Foundation
import Testing
@testable import TTYrantKit

@Suite struct LayoutTests {
    @Test func splittingPutsTheNewPaneAfterTheActiveOneAndActivatesIt() {
        let a = PaneID(), b = PaneID(), c = PaneID()
        var tab = Tab(pane: a)
        tab.splitActivePane(along: .horizontal, adding: b)
        tab.activate(a)
        tab.splitActivePane(along: .vertical, adding: c)

        #expect(tab.panes == [a, c, b])
        #expect(tab.activePane == c)
        #expect(
            tab.root
                == .split(
                    axis: .horizontal, ratio: 0.5,
                    first: .split(axis: .vertical, ratio: 0.5, first: .pane(a), second: .pane(c)),
                    second: .pane(b)))
    }

    @Test func closingAPaneGivesItsSiblingTheSpace() {
        let a = PaneID(), b = PaneID(), c = PaneID()
        var tab = Tab(pane: a)
        tab.splitActivePane(along: .horizontal, adding: b)
        tab.splitActivePane(along: .vertical, adding: c)

        let closedc = tab.close(c)
        #expect(closedc)
        #expect(tab.root == .split(axis: .horizontal, ratio: 0.5, first: .pane(a), second: .pane(b)))
        #expect(tab.activePane == b)
    }

    @Test func closingTheActivePaneActivatesTheOneThatTakesItsPlace() {
        let a = PaneID(), b = PaneID(), c = PaneID()
        var tab = Tab(pane: a)
        tab.splitActivePane(along: .horizontal, adding: b)
        tab.splitActivePane(along: .horizontal, adding: c)
        tab.activate(b)

        let closedb = tab.close(b)
        #expect(closedb)
        #expect(tab.panes == [a, c])
        #expect(tab.activePane == c)
    }

    @Test func theLastPaneCannotBeClosed() {
        let a = PaneID()
        var tab = Tab(pane: a)
        let closeda = tab.close(a)
        #expect(!closeda)
        #expect(tab.panes == [a])
    }

    @Test func aRatioIsSetOnTheSplitAtAPathAndKeptInRange() {
        let a = PaneID(), b = PaneID(), c = PaneID()
        var tab = Tab(pane: a)
        tab.splitActivePane(along: .horizontal, adding: b)
        tab.splitActivePane(along: .vertical, adding: c)

        tab.setRatio(0.3, at: [])
        tab.setRatio(2, at: [1])
        #expect(
            tab.root
                == .split(
                    axis: .horizontal, ratio: 0.3, first: .pane(a),
                    second: .split(axis: .vertical, ratio: 0.95, first: .pane(b), second: .pane(c))))
    }

    @Test func neighborsWrapInReadingOrder() {
        let a = PaneID(), b = PaneID()
        var tab = Tab(pane: a)
        tab.splitActivePane(along: .horizontal, adding: b)
        #expect(tab.neighbor(offset: 1) == a)
        #expect(tab.neighbor(offset: -1) == a)
        tab.activate(a)
        #expect(tab.neighbor(offset: -1) == b)
    }

    @Test func aNewTabGoesAfterTheSelectedOneAndIsSelected() {
        let first = Tab(pane: PaneID()), second = Tab(pane: PaneID()), third = Tab(pane: PaneID())
        var layout = WindowLayout()
        layout.insert(first)
        layout.insert(second)
        layout.select(first.id)
        layout.insert(third)

        #expect(layout.tabs.map(\.id) == [first.id, third.id, second.id])
        #expect(layout.selectedTab == third.id)
    }

    @Test func removingTheSelectedTabSelectsTheOneThatTakesItsPlace() {
        let first = Tab(pane: PaneID()), second = Tab(pane: PaneID()), third = Tab(pane: PaneID())
        var layout = WindowLayout()
        for tab in [first, second, third] { layout.insert(tab) }

        layout.select(second.id)
        let removed = layout.remove(second.id)
        #expect(removed == second)
        #expect(layout.selectedTab == third.id)
        layout.remove(third.id)
        #expect(layout.selectedTab == first.id)
        layout.remove(first.id)
        #expect(layout.selectedTab == nil)
    }

    @Test func movingATabKeepsTheSelection() {
        let first = Tab(pane: PaneID()), second = Tab(pane: PaneID()), third = Tab(pane: PaneID())
        var layout = WindowLayout()
        for tab in [first, second, third] { layout.insert(tab) }

        layout.move(third.id, to: 0)
        #expect(layout.tabs.map(\.id) == [third.id, first.id, second.id])
        #expect(layout.selectedTab == third.id)
        layout.move(third.id, to: 99)
        #expect(layout.tabs.map(\.id) == [first.id, second.id, third.id])
    }

    @Test func selectingANeighborWraps() {
        let first = Tab(pane: PaneID()), second = Tab(pane: PaneID())
        var layout = WindowLayout()
        layout.insert(first)
        layout.insert(second)
        layout.selectNeighbor(offset: 1)
        #expect(layout.selectedTab == first.id)
        layout.selectNeighbor(offset: -1)
        #expect(layout.selectedTab == second.id)
    }

    @Test func aLayoutSurvivesEncoding() throws {
        let a = PaneID(), b = PaneID()
        var tab = Tab(pane: a)
        tab.splitActivePane(along: .vertical, adding: b)
        var layout = WindowLayout()
        layout.insert(tab)
        layout.docks[.left] = Dock()

        let decoded = try JSONDecoder().decode(WindowLayout.self, from: JSONEncoder().encode(layout))
        #expect(decoded == layout)
    }
}
