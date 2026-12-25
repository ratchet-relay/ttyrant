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

    @Test func aNewWorkspaceIsSelectedAndKeepsItsOwnTabs() {
        let first = Tab(pane: PaneID()), second = Tab(pane: PaneID())
        var layout = WindowLayout()
        let home = layout.selectedWorkspace
        layout.insert(first)

        let other = layout.addWorkspace()
        #expect(layout.selectedWorkspace == other)
        #expect(layout.workspaces.map(\.title) == ["Workspace 1", "Workspace 2"])
        #expect(layout.tabs.isEmpty)
        layout.insert(second)
        #expect(layout.tabs.map(\.id) == [second.id])
        #expect(layout.allTabs.map(\.id) == [first.id, second.id])
        #expect(layout.panes.count == 2)

        layout.selectWorkspaceNeighbor(offset: 1)
        #expect(layout.selectedWorkspace == home)
        #expect(layout.selectedTab == first.id)
        // A tab is found, changed and selected wherever it is.
        #expect(layout.tab(second.id) != nil)
        layout.select(second.id)
        #expect(layout.selectedWorkspace == other)
    }

    /// Three tabs with the middle one selected.
    private func threeTabs() -> (WindowLayout, [TabID]) {
        var layout = WindowLayout()
        let tabs = (0..<3).map { _ in Tab(pane: PaneID()) }
        tabs.forEach { layout.insert($0) }
        layout.select(tabs[1].id)
        return (layout, tabs.map(\.id))
    }

    @Test func closingATabGoesBackToTheOneItWasOpenedFrom() {
        var (layout, tabs) = threeTabs()
        let opened = (0..<3).map { _ in Tab(pane: PaneID()) }
        opened.forEach { layout.insert($0) }
        // One closed out of view is not gone back to.
        layout.remove(opened[1].id)
        #expect(layout.selectedTab == opened[2].id)
        // Selecting the tab on show is not a switch.
        layout.select(opened[2].id)
        layout.remove(opened[2].id)
        #expect(layout.selectedTab == opened[0].id)
        layout.remove(opened[0].id)
        #expect(layout.selectedTab == tabs[1])
        // Nothing opened it since: the neighbor, as before.
        layout.remove(tabs[1])
        #expect(layout.selectedTab == tabs[2])
    }

    @Test func aTabSwitchForgetsWhereTabsWereOpenedFrom() {
        for step in [false, true] {
            var (layout, tabs) = threeTabs()
            let opened = Tab(pane: PaneID())
            layout.insert(opened)
            if step {
                layout.selectNeighbor(offset: 1)
                layout.selectNeighbor(offset: -1)
            } else {
                layout.select(tabs[0])
                layout.select(opened.id)
            }
            layout.remove(opened.id)
            #expect(layout.selectedTab == tabs[2])
        }
    }

    @Test func anotherWorkspaceInBetweenKeepsWhereATabWasOpenedFrom() {
        var (layout, tabs) = threeTabs()
        let home = layout.selectedWorkspace
        let opened = Tab(pane: PaneID())
        layout.insert(opened)
        layout.addWorkspace()
        layout.insert(Tab(pane: PaneID()))
        layout.selectWorkspace(home)
        layout.remove(opened.id)
        #expect(layout.selectedTab == tabs[1])
    }

    /// Selects tabs in turn, each on show for a while.
    private func visit(_ ids: [TabID], in layout: inout WindowLayout) {
        for id in ids {
            layout.select(id)
            layout.noteShown()
        }
    }

    @Test func closingCanGoBackToTheLastTabUsed() {
        var layout = WindowLayout()
        let tabs = (0..<9).map { _ in Tab(pane: PaneID()) }
        for tab in tabs { layout.insert(tab) }
        let ids = tabs.map(\.id)
        // Straight from the third to the eighth.
        visit([ids[0], ids[2], ids[7]], in: &layout)
        var clicked = layout
        clicked.remove(ids[7], toLastUsed: true)
        #expect(clicked.selectedTab == ids[2])
        clicked.noteShown()
        clicked.remove(ids[2], toLastUsed: true)
        #expect(clicked.selectedTab == ids[0])
        // With no more to go back to, a neighbor.
        clicked.noteShown()
        clicked.remove(ids[0], toLastUsed: true)
        #expect(clicked.selectedTab == ids[1])
        // Without the setting, the neighbor.
        layout.remove(ids[7])
        #expect(layout.selectedTab == ids[8])

        // One tab at a time goes back the same way.
        var stepped = WindowLayout()
        for tab in tabs { stepped.insert(tab) }
        visit(Array(ids[2...7]), in: &stepped)
        for at in [7, 6, 5] {
            stepped.remove(ids[at], toLastUsed: true)
            #expect(stepped.selectedTab == ids[at - 1])
            stepped.noteShown()
        }
    }

    @Test func theLastTabUsedMayBeInAnotherWorkspace() {
        var (layout, tabs) = threeTabs()
        let home = layout.selectedWorkspace
        layout.noteShown()
        let other = layout.addWorkspace()
        let (first, second) = (Tab(pane: PaneID()), Tab(pane: PaneID()))
        layout.insert(first)
        layout.insert(second)
        layout.noteShown()

        // One out of view is closed without a switch.
        var kept = layout
        kept.remove(tabs[1], toLastUsed: true)
        #expect(kept.selectedTab == second.id)
        // The one gone back to may be gone itself; `first` was never on show.
        kept.remove(second.id, toLastUsed: true)
        #expect(kept.selectedTab == first.id && kept.selectedWorkspace == other)

        layout.remove(second.id, toLastUsed: true)
        #expect(layout.selectedTab == tabs[1] && layout.selectedWorkspace == home)
        // The last tab of a workspace takes it along.
        layout.noteShown()
        visit([first.id], in: &layout)
        layout.remove(first.id, toLastUsed: true)
        #expect(layout.selectedTab == tabs[1] && layout.workspaces.map(\.id) == [home])
    }

    @Test func theTabsUsedAreNotSaved() throws {
        var (layout, _) = threeTabs()
        layout.noteShown()
        let data = try JSONEncoder().encode(layout)
        #expect(!String(decoding: data, as: UTF8.self).contains("shownTabs"))
        #expect(try JSONDecoder().decode(WindowLayout.self, from: data).selectedTab == layout.selectedTab)
    }

    @Test func whereATabWasOpenedFromIsNotSaved() throws {
        var (layout, _) = threeTabs()
        layout.insert(Tab(pane: PaneID()))
        let data = try JSONEncoder().encode(layout)
        #expect(!String(decoding: data, as: UTF8.self).contains("openers"))
        let read = try JSONDecoder().decode(WindowLayout.self, from: data)
        #expect(read.tabs == layout.tabs && read.selectedTab == layout.selectedTab)
    }

    @Test func aWorkspaceGoesWithItsLastTabUnlessItIsTheOnlyOne() {
        let first = Tab(pane: PaneID()), second = Tab(pane: PaneID())
        var layout = WindowLayout()
        let home = layout.selectedWorkspace
        layout.insert(first)
        layout.addWorkspace()
        layout.insert(second)

        layout.remove(second.id)
        #expect(layout.workspaces.map(\.id) == [home])
        #expect(layout.selectedWorkspace == home)
        #expect(layout.selectedTab == first.id)

        layout.remove(first.id)
        #expect(layout.workspaces.count == 1)
        #expect(layout.allTabs.isEmpty)
    }

    @Test func workspacesAreRenamedAndRemoved() {
        var layout = WindowLayout()
        let home = layout.selectedWorkspace
        #expect(layout.removeWorkspace(home) == nil)

        layout.renameWorkspace(home, to: "  api  ")
        layout.renameWorkspace(home, to: "   ")
        #expect(layout.workspace(home)?.title == "api")

        let second = layout.addWorkspace(title: "Workspace 3")
        let third = layout.addWorkspace()
        #expect(layout.workspace(third)?.title == "Workspace 4")
        #expect(layout.workspaces.map(\.id) == [home, second, third])

        #expect(layout.removeWorkspace(third)?.id == third)
        #expect(layout.selectedWorkspace == second)
    }

    @Test func aPanelShortcutShowsThenTakesTheKeyboardThenHides() {
        var dock = Dock()
        dock.panels = ["workspaces", "git"]
        #expect(dock.shortcutStep(for: "git", panelHasKeyboard: false) == .showWithKeyboard)
        dock.toggle("workspaces")
        // Another panel on show: the shortcut switches to this one.
        #expect(dock.shortcutStep(for: "git", panelHasKeyboard: false) == .showWithKeyboard)
        dock.toggle("git")
        #expect(dock.shortcutStep(for: "git", panelHasKeyboard: false) == .takeKeyboard)
        #expect(dock.shortcutStep(for: "git", panelHasKeyboard: true) == .hide)
    }

    @Test func aDockTogglesItsPanel() {
        var dock = Dock()
        dock.panels = ["workspaces", "agents"]
        dock.toggle("workspaces")
        #expect(dock.isVisible && dock.selectedPanel == "workspaces")
        dock.toggle("agents")
        #expect(dock.isVisible && dock.selectedPanel == "agents")
        dock.toggle("agents")
        #expect(!dock.isVisible && dock.selectedPanel == "agents")
        dock.toggle("nothing")
        #expect(!dock.isVisible)
    }

    @Test func savedStateSurvivesAFile() throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let file = scratch.appendingPathComponent("state.json")
        #expect(SavedState.load(from: file) == nil)

        let pane = PaneID()
        var layout = WindowLayout()
        layout.insert(Tab(pane: pane))
        var dock = Dock()
        dock.length = 312
        layout.docks[.left] = dock
        let state = SavedState(
            windows: [
                SavedState.Window(
                    frame: .init(x: 10, y: 20, width: 900, height: 600), layout: layout,
                    panes: [.init(id: pane, directory: "/tmp")])
            ],
            docks: [.left: dock])
        try state.save(to: file)
        let loaded = try #require(SavedState.load(from: file))
        #expect(loaded == state)
        #expect(loaded.windows[0].pane(pane)?.directory == "/tmp")
        #expect(!loaded.isFromACrash)

        // A state written while running says the app has not quit; one from
        // a build that wrote only at quit says nothing and is believed.
        var running = state
        running.endedCleanly = false
        try running.save(to: file)
        #expect(SavedState.load(from: file)?.isFromACrash == true)
        let old = try String(contentsOf: file, encoding: .utf8).replacingOccurrences(of: "\"endedCleanly\" : false,", with: "")
        try old.write(to: file, atomically: true, encoding: .utf8)
        let believed = try #require(SavedState.load(from: file))
        #expect(believed.endedCleanly == nil)
        #expect(!believed.isFromACrash)

        try "not json".write(to: file, atomically: true, encoding: .utf8)
        #expect(SavedState.load(from: file) == nil)
    }

    @Test func aLayoutSurvivesEncoding() throws {
        let a = PaneID(), b = PaneID()
        var tab = Tab(pane: a)
        tab.splitActivePane(along: .vertical, adding: b)
        var layout = WindowLayout()
        layout.insert(tab)
        layout.addWorkspace(title: "api")
        layout.insert(Tab(pane: PaneID()))
        layout.docks[.left] = Dock()

        let decoded = try JSONDecoder().decode(WindowLayout.self, from: JSONEncoder().encode(layout))
        #expect(decoded == layout)
    }

    @Test func aTabMovedToAnotherWorkspaceIsSelectedThereAndTheViewStays() {
        var layout = WindowLayout()
        let home = layout.selectedWorkspace
        let a = Tab(pane: PaneID()), b = Tab(pane: PaneID())
        layout.insert(a)
        layout.insert(b)
        let other = layout.addWorkspace()
        let c = Tab(pane: PaneID())
        layout.insert(c)
        layout.selectWorkspace(home)

        layout.move(b.id, toWorkspace: other)
        #expect(layout.selectedWorkspace == home)
        #expect(layout.workspace(home)?.tabs.map(\.id) == [a.id])
        #expect(layout.workspace(other)?.tabs.map(\.id) == [c.id, b.id])
        #expect(layout.workspace(other)?.selectedTab == b.id)
    }

    @Test func movingTheLastTabOutTakesItsWorkspaceAndShowsTheOther() {
        var layout = WindowLayout()
        let home = layout.selectedWorkspace
        let a = Tab(pane: PaneID())
        layout.insert(a)
        let other = layout.addWorkspace()
        layout.insert(Tab(pane: PaneID()))
        layout.selectWorkspace(home)

        layout.move(a.id, toWorkspace: other, at: 0)
        #expect(layout.workspaces.map(\.id) == [other])
        #expect(layout.selectedWorkspace == other)
        #expect(layout.tabs.first?.id == a.id)
    }

    @Test func workspacesReorderAndSelectByPosition() {
        var layout = WindowLayout()
        let first = layout.selectedWorkspace
        let second = layout.addWorkspace()
        let third = layout.addWorkspace()

        layout.moveWorkspace(third, to: 0)
        #expect(layout.workspaces.map(\.id) == [third, first, second])
        layout.moveWorkspace(third, to: 99)
        #expect(layout.workspaces.map(\.id) == [first, second, third])

        layout.selectWorkspace(at: 1)
        #expect(layout.selectedWorkspace == second)
        layout.selectWorkspace(at: 8)
        #expect(layout.selectedWorkspace == second)
    }

    @Test func tabsSelectByPositionInTheCurrentWorkspace() {
        var layout = WindowLayout()
        layout.insert(Tab(pane: PaneID()))
        layout.addWorkspace()
        let tabs = [Tab(pane: PaneID()), Tab(pane: PaneID())]
        tabs.forEach { layout.insert($0) }

        layout.selectTab(at: 0)
        #expect(layout.selectedTab == tabs[0].id)
        layout.selectTab(at: 2)
        #expect(layout.selectedTab == tabs[0].id)
    }

    @Test func aWorkspaceKeepsItsLookAndCannotLoseItsTitleThatWay() throws {
        var layout = WindowLayout()
        let id = layout.selectedWorkspace
        layout.updateWorkspace(id) {
            $0.color = .teal
            $0.symbol = "hammer.fill"
            $0.isCollapsed = true
            $0.title = ""
        }
        let workspace = try #require(layout.workspace(id))
        #expect(workspace.title == "Workspace 1")
        #expect(workspace.color == .teal && workspace.symbol == "hammer.fill" && workspace.isCollapsed == true)
        let decoded = try JSONDecoder().decode(WindowLayout.self, from: JSONEncoder().encode(layout))
        #expect(decoded == layout)
    }

    @Test func aWorkspaceSavedBeforeColorsDecodesWithoutThem() throws {
        let id = UUID().uuidString
        let json = #"{"id":{"rawValue":"\#(id)"},"title":"Old","tabs":[]}"#
        let workspace = try JSONDecoder().decode(Workspace.self, from: Data(json.utf8))
        #expect(workspace.title == "Old" && workspace.color == nil && workspace.symbol == nil)
    }

    @Test func panelStepsGoThroughListedTabsAcrossWorkspacesAndWrap() {
        var layout = WindowLayout()
        let home = layout.selectedWorkspace
        let a = Tab(pane: PaneID()), b = Tab(pane: PaneID())
        layout.insert(a)
        layout.insert(b)
        let folded = layout.addWorkspace()
        let c = Tab(pane: PaneID()), d = Tab(pane: PaneID())
        layout.insert(c)
        layout.insert(d)
        layout.updateWorkspace(folded) { $0.isCollapsed = true }
        // A folded workspace lists only the tab it shows.
        #expect(layout.listedTabs == [a.id, b.id, d.id])

        layout.select(a.id)
        layout.selectListedTab(offset: 1)
        #expect(layout.selectedTab == b.id)
        layout.selectListedTab(offset: 1)
        #expect(layout.selectedTab == d.id && layout.selectedWorkspace == folded)
        layout.selectListedTab(offset: 1)
        #expect(layout.selectedTab == a.id && layout.selectedWorkspace == home)
        layout.selectListedTab(offset: -1)
        #expect(layout.selectedTab == d.id)
    }
}
