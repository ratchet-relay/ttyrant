import Foundation
import Testing
@testable import TTYrantKit

@Suite struct PaneGroupTests {
    private func group(_ title: String, window: Int = 0, _ tabs: [[String]]) -> PaneGroup {
        PaneGroup(
            id: WorkspaceID(), window: window, title: title, tabs: tabs.map { PaneGroup.Tab(id: TabID(), panes: $0) })
    }

    private func roster(_ panes: [String], in groups: [PaneGroup]) throws -> AgentRoster {
        var roster = AgentRoster()
        for pane in panes {
            let event = try #require(AgentEvent(paneID: pane, payload: Data(
                #"{"hook_event_name":"SessionStart","source":"startup","cwd":"/x"}"#.utf8)))
            roster.apply(event)
        }
        roster.paneOrder = groups.flatMap(\.panes)
        return roster
    }

    @Test func aLayoutsWorkspacesBecomeGroups() {
        var layout = WindowLayout()
        let first = Tab(pane: PaneID())
        layout.insert(first)
        let second = layout.addWorkspace(title: "Ops")
        layout.selectWorkspace(second)
        var split = Tab(pane: PaneID())
        split.splitActivePane(along: .horizontal, adding: PaneID())
        layout.insert(split)

        let groups = layout.paneGroups(window: 2)
        #expect(groups.map(\.title) == ["Workspace 1", "Ops"])
        #expect(groups.map(\.window) == [2, 2])
        #expect(groups[0].tabs.map(\.id) == [first.id])
        #expect(groups[1].tabs == [PaneGroup.Tab(id: split.id, panes: split.panes.map(\.rawValue.uuidString))])
        #expect(groups.flatMap(\.panes) == layout.panes.map(\.rawValue.uuidString))
    }

    @Test func agentsAreSectionedByWorkspace() throws {
        let groups = [group("One", [["a"], ["b", "c"]]), group("Empty", [["x"]]), group("Two", [["d"]])]
        let roster = try roster(["d", "stray", "c", "a"], in: groups)
        let sections = roster.sections(in: groups)
        #expect(sections.map { $0.group?.title } == ["One", "Two", nil])
        #expect(sections.map { $0.agents.map(\.paneID) } == [["a", "c"], ["d"], ["stray"]])
    }

    @Test func aDropBesideAnotherTabMovesTheTab() {
        let one = group("One", [["a"], ["quiet"], ["b", "c"], ["d"]])
        let two = group("Two", [["e"], ["f"]])
        let groups = [one, two]

        // Down the workspace: the index counts the tabs without the moved one.
        #expect(groups.move(ofTabHolding: "a", beside: "d", after: true)
            == TabMove(tab: one.tabs[0].id, workspace: one.id, index: 3))
        #expect(groups.move(ofTabHolding: "d", beside: "a", after: false)
            == TabMove(tab: one.tabs[3].id, workspace: one.id, index: 0))
        // Any pane of a split tab moves the tab, and stands for it as the anchor.
        #expect(groups.move(ofTabHolding: "c", beside: "a", after: false)
            == TabMove(tab: one.tabs[2].id, workspace: one.id, index: 0))
        #expect(groups.move(ofTabHolding: "a", beside: "c", after: true)
            == TabMove(tab: one.tabs[0].id, workspace: one.id, index: 2))
        // Into another workspace.
        #expect(groups.move(ofTabHolding: "a", beside: "f", after: false)
            == TabMove(tab: one.tabs[0].id, workspace: two.id, index: 1))
        #expect(groups.move(ofTabHolding: "a", beside: "f", after: true)
            == TabMove(tab: one.tabs[0].id, workspace: two.id, index: 2))
    }

    @Test func aDropThatChangesNothingIsNoMove() {
        let one = group("One", [["a"], ["b", "c"], ["d"]])
        let other = group("Other window", window: 1, [["z"]])
        let groups = [one, other]
        #expect(groups.move(ofTabHolding: "a", beside: "b", after: false) == nil)
        #expect(groups.move(ofTabHolding: "d", beside: "c", after: true) == nil)
        #expect(groups.move(ofTabHolding: "b", beside: "c", after: true) == nil)
        #expect(groups.move(ofTabHolding: "a", beside: "z", after: true) == nil)
        #expect(groups.move(ofTabHolding: "a", beside: "gone", after: true) == nil)
        #expect(groups.tabmates(of: "c") == ["b", "c"])
    }

    @Test func theMoveIsTheOneTheLayoutMakes() throws {
        var layout = WindowLayout()
        let tabs = (0..<3).map { _ in Tab(pane: PaneID()) }
        for tab in tabs { layout.insert(tab) }
        let names = tabs.map { $0.panes[0].rawValue.uuidString }
        let move = try #require(layout.paneGroups().move(ofTabHolding: names[0], beside: names[2], after: true))
        layout.move(move.tab, toWorkspace: move.workspace, at: move.index)
        #expect(layout.tabs.map(\.id) == [tabs[1].id, tabs[2].id, tabs[0].id])
    }
}
