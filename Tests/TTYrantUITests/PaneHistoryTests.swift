import AppKit
import PluginKit
import Testing
import TTYrantKit
@testable import TTYrantUI

private final class NoSecrets: SecretStore {
    func secret(_ account: String) -> String? { nil }
    func setSecret(_ value: String?, for account: String) {}
}

/// Back and Forward through panes, with the panels that were on show beside them.
@MainActor
@Suite struct PaneHistoryTests {
    private typealias Window = TerminalWindowController

    /// A window with this many tabs in one workspace, the last on show, and
    /// the Agents panel stacked over Connections.
    private func open(tabs count: Int) -> (AppDelegate, Window, [PaneID]) {
        let archive = FileManager.default.temporaryDirectory.appendingPathComponent("ttyrant-panes-\(UUID().uuidString)")
        let connections = ConnectionStore(secrets: NoSecrets(), fileURL: nil)
        for id in ["a", "b"] { connections.save(SavedConnection(id: id, name: id, driver: "none", values: [:])) }
        let agents = AgentStore(archive: archive, cli: GitHubCLI(places: ["/nonexistent"]))
        let app = AppDelegate(connections: connections, panels: PanelStore(), agents: agents)
        var left = Dock()
        left[.upper] = DockGroup(
            panels: [Window.workspacesPanel, Window.agentsPanel], selectedPanel: Window.agentsPanel, isVisible: true)
        left[.lower] = DockGroup(
            panels: [Window.connectionsPanel, Window.gitPanel], selectedPanel: Window.connectionsPanel, isVisible: true)
        left.length = 411
        left.upperShare = 0.3
        let controller = Window(app: app, docks: [.left: left])
        // As after a launch: opening the tabs one by one would be moves.
        var layout = WindowLayout()
        for _ in 0..<count { layout.insert(Tab(pane: PaneID())) }
        controller.restore(
            SavedState.Window(
                frame: .init(x: 0, y: 0, width: 900, height: 600), layout: layout,
                panes: layout.panes.map { SavedState.Pane(id: $0, directory: "/tmp") }))
        return (app, controller, controller.layout.allTabs.map(\.activePane))
    }

    private func active(_ controller: Window) -> PaneID? { controller.layout.selected?.activePane }
    private func shown(_ controller: Window) -> Set<String> { Set(controller.layout.shownPanels.values) }

    @Test func backGoesThroughWorkspacesTabsAndAgents() throws {
        let (app, controller, panes) = open(tabs: 3)
        defer { controller.window?.close() }
        _ = app
        let first = controller.layout.selectedWorkspace
        controller.newWorkspace(directory: "/tmp")
        let other = try #require(active(controller))
        controller.workspacesModel.onSelect(first)
        controller.workspacesModel.onSelectTab(controller.layout.tabs[0].id)
        #expect(controller.reveal(pane: panes[1].rawValue.uuidString))
        controller.showTab(at: 2)
        #expect(active(controller) == panes[2])
        var seen: [PaneID?] = []
        while controller.history.canGoBack {
            controller.goBack()
            seen.append(active(controller))
            #expect(controller.window?.firstResponder === controller.activePane?.keyView)
        }
        #expect(seen == [panes[1], panes[0], panes[2], other, panes[2]])
        #expect(!controller.tabBar.backButton.isEnabled && controller.tabBar.forwardButton.isEnabled)
        seen = []
        while controller.history.canGoForward {
            controller.goForward()
            seen.append(active(controller))
        }
        #expect(seen == [other, panes[2], panes[0], panes[1], panes[2]])
    }

    @Test func steppingIsNoMoveButIsGoneBackTo() {
        let (app, controller, panes) = open(tabs: 4)
        defer { controller.window?.close() }
        _ = app
        controller.selectTab(offset: 1)
        #expect(active(controller) == panes[0] && !controller.history.canGoBack)
        controller.showTab(at: 1)
        controller.selectTab(offset: 1)
        controller.selectTab(offset: 1)
        #expect(controller.history.moves.count == 1)
        controller.showTab(at: 0)
        var seen: [PaneID?] = []
        for _ in 0..<3 {
            controller.goBack()
            seen.append(active(controller))
        }
        #expect(seen == [panes[3], panes[1], panes[0]])
    }

    @Test func aStepInTheAgentsPanelIsNoMove() {
        let (app, controller, panes) = open(tabs: 2)
        defer { controller.window?.close() }
        _ = app
        #expect(controller.reveal(pane: panes[0].rawValue.uuidString, isStep: true))
        #expect(active(controller) == panes[0] && !controller.history.canGoBack)
    }

    @Test func goingBetweenSplitsIsNoMove() throws {
        let (app, controller, panes) = open(tabs: 2)
        defer { controller.window?.close() }
        _ = app
        controller.showTab(at: 0)
        controller.split(.horizontal)
        let split = try #require(active(controller))
        #expect(split != panes[0])
        controller.showTab(at: 1)
        #expect(controller.history.moves.count == 2)
        controller.goBack()
        #expect(active(controller) == split)
        controller.goBack()
        #expect(active(controller) == panes[1])
    }

    /// Each way to open a tab: what was ahead goes, and Back leaves the tab.
    @Test(arguments: ["tab", "workspace", "query", "review", "reopened"]) func openingATabIsAMove(_ kind: String) throws {
        let (app, controller, panes) = open(tabs: 3)
        defer { controller.window?.close() }
        for tab in controller.layout.allTabs { (controller.pane(tab.activePane) as? TerminalPane)?.onPromptStarted = {} }
        let agent = panes[0].rawValue.uuidString
        for (event, more) in [("SessionStart", ""), ("UserPromptSubmit", #","prompt":"Do it""#), ("Stop", "")] {
            let json = #"{"hook_event_name":"\#(event)","session_id":"s"\#(more)}"#
            app.agents.apply(try #require(AgentEvent(paneID: agent, payload: Data(json.utf8))))
        }
        controller.showAgentStatus()
        controller.showTab(at: 0)
        controller.showTab(at: 1)
        controller.goBack()
        #expect(active(controller) == panes[0] && controller.history.canGoForward)
        func openTab() throws {
            switch kind {
            case "tab": controller.newTab(directory: "/tmp")
            case "workspace": controller.newWorkspace(directory: "/tmp")
            case "query": _ = controller.newQueryTabHere()
            case "review":
                let turn = try #require(app.agents.roster[agent]?.turns.last)
                controller.agentsModel.onReview(agent, turn.id, nil)
            default:
                let tab = Tab(pane: PaneID())
                controller.reopen(
                    ClosedTab(
                        tab: tab, panes: [SavedState.Pane(id: tab.activePane, directory: "/tmp")],
                        workspace: controller.layout.selectedWorkspace, index: 0, transcripts: [:]))
            }
        }
        try openTab()
        let opened = try #require(active(controller))
        #expect(!panes.contains(opened) && !controller.history.canGoForward)
        controller.hidePanel(Window.agentsPanel)
        controller.goBack()
        #expect(active(controller) == panes[0] && shown(controller) == [Window.agentsPanel, Window.connectionsPanel])
        controller.goForward()
        #expect(active(controller) == opened && shown(controller) == [Window.connectionsPanel])
        guard kind == "review" else { return }
        // Open already, it comes forward, which is a move too.
        controller.goBack()
        controller.goBack()
        controller.goForward()
        try openTab()
        #expect(active(controller) == opened && !controller.history.canGoForward)
        controller.goBack()
        #expect(active(controller) == panes[0])
    }

    @Test func aClosedPaneIsPassedOver() {
        let (app, controller, panes) = open(tabs: 3)
        defer { controller.window?.close() }
        _ = app
        controller.showTab(at: 0)
        controller.showTab(at: 1)
        controller.remove(panes[0])
        controller.goBack()
        #expect(active(controller) == panes[2])
        controller.goForward()
        #expect(active(controller) == panes[1])
    }

    @Test func thePanelsComeBackAsTheyWereWhenThePaneWasLeft() {
        let (app, controller, _) = open(tabs: 2)
        defer { controller.window?.close() }
        _ = app
        let stacked = shown(controller)
        #expect(stacked == [Window.agentsPanel, Window.connectionsPanel])
        controller.showTab(at: 0)
        controller.togglePanel(Window.workspacesPanel)
        controller.hidePanel(Window.connectionsPanel)
        let moves = controller.history.moves.count
        controller.showTab(at: 1)
        #expect(controller.history.moves.count == moves + 1)
        controller.togglePanel(Window.gitPanel)
        controller.goBack()
        #expect(shown(controller) == [Window.workspacesPanel])
        controller.goBack()
        #expect(shown(controller) == stacked)
        controller.goForward()
        #expect(shown(controller) == [Window.workspacesPanel])
        controller.goForward()
        #expect(shown(controller) == [Window.workspacesPanel, Window.gitPanel])
        #expect(controller.layout.docks[.left]?.length == 411 && controller.layout.docks[.left]?.upperShare == 0.3)
    }

    /// A row and a ticket come in the order they were gone to, between the panes.
    @Test func rowsTicketsAndPanesShareOneHistory() throws {
        let (app, controller, panes) = open(tabs: 2)
        defer { controller.window?.close() }
        let plugin = TicketPlugin(
            id: "made-up", matcher: .init([]), resolve: { _, _, _ in TicketAnswer() }, ticket: { _ in TicketAnswer() })
        app.agents.tickets.plugins = { [plugin] }
        for tab in controller.layout.allTabs { (controller.pane(tab.activePane) as? TerminalPane)?.onPromptStarted = {} }
        for pane in panes.map(\.rawValue.uuidString) {
            let json = #"{"hook_event_name":"SessionStart","session_id":"s-\#(pane)"}"#
            app.agents.apply(try #require(AgentEvent(paneID: pane, payload: Data(json.utf8))))
        }
        controller.showAgentStatus()
        let pages = controller.agentsModel.pages
        let ticket = AgentTicket(
            plugin: "made-up", ticket: "1", key: "A-1", title: "One", url: "https://example.com/1", status: "Open",
            progress: .toDo, reason: .branch)
        controller.showTab(at: 0)
        controller.agentsModel.onShowTicket(panes[0].rawValue.uuidString, ticket)
        #expect(pages.shown != nil && shown(controller).contains(Window.agentDetailPanel))
        // Stepped to, and then gone on from in the tree.
        controller.selectTab(offset: 1)
        let tree = controller.connectionsModel
        ["a", "b"].forEach(tree.visit)
        controller.goBack()
        #expect(tree.selected == "a" && active(controller) == panes[1])
        controller.goBack()
        #expect(active(controller) == panes[0] && pages.shown != nil)
        controller.goBack()
        // The detail was opened by the ticket, and goes with it.
        #expect(pages.shown == nil && !shown(controller).contains(Window.agentDetailPanel))
        #expect(active(controller) == panes[0])
        controller.goBack()
        #expect(active(controller) == panes[1] && !controller.history.canGoBack)
        controller.goForward()
        controller.goForward()
        #expect(active(controller) == panes[0] && pages.shown != nil)
        #expect(shown(controller).contains(Window.agentDetailPanel))
        controller.goForward()
        controller.goForward()
        #expect(tree.selected == "b" && active(controller) == panes[1] && !controller.history.canGoForward)
    }

    /// The panels changed after stepping away belong to the pane stepped to.
    @Test func aPaneSteppedAwayFromKeepsItsPanels() {
        let (app, controller, panes) = open(tabs: 3)
        defer { controller.window?.close() }
        _ = app
        controller.showTab(at: 0)
        controller.selectTab(offset: 1)
        controller.hidePanel(Window.agentsPanel)
        controller.showTab(at: 2)
        controller.goBack()
        #expect(active(controller) == panes[1] && shown(controller) == [Window.connectionsPanel])
        controller.goBack()
        #expect(active(controller) == panes[0] && shown(controller) == [Window.agentsPanel, Window.connectionsPanel])
    }

    @Test func aSplitSteppedAwayFromKeepsThePanelsItWasLeftWith() throws {
        let (app, controller, _) = open(tabs: 3)
        defer { controller.window?.close() }
        _ = app
        controller.showTab(at: 0)
        controller.split(.horizontal)
        controller.hidePanel(Window.agentsPanel)
        controller.selectTab(offset: 1)
        controller.togglePanel(Window.agentsPanel)
        controller.showTab(at: 2)
        controller.goBack()
        #expect(shown(controller) == [Window.agentsPanel, Window.connectionsPanel])
        controller.goBack()
        #expect(controller.layout.selected?.panes.count == 2 && shown(controller) == [Window.connectionsPanel])
    }

    @Test func backRightAfterAStepReturnsToWhereItWasFrom() {
        let (app, controller, panes) = open(tabs: 3)
        defer { controller.window?.close() }
        _ = app
        let both = shown(controller)
        controller.showTab(at: 0)
        controller.selectTab(offset: 1)
        controller.hidePanel(Window.agentsPanel)
        controller.goBack()
        #expect(active(controller) == panes[0] && shown(controller) == both)
        controller.goForward()
        #expect(active(controller) == panes[1] && shown(controller) == [Window.connectionsPanel])
        controller.goBack()
        controller.goBack()
        #expect(active(controller) == panes[2] && !controller.history.canGoBack)
        // Stepped to where the last move was from.
        controller.showTab(at: 0)
        controller.selectTab(offset: -1)
        #expect(active(controller) == panes[2])
        controller.goBack()
        #expect(active(controller) == panes[0])
    }

    @Test func forwardAfterAStepStillGoesOn() {
        let (app, controller, panes) = open(tabs: 4)
        defer { controller.window?.close() }
        _ = app
        controller.showTab(at: 0)
        controller.showTab(at: 2)
        controller.goBack()
        controller.selectTab(offset: 1)
        controller.goForward()
        #expect(active(controller) == panes[2])
        controller.goBack()
        #expect(active(controller) == panes[1])
        controller.goBack()
        #expect(active(controller) == panes[0])
    }

    @Test func closingTheTabJustOpenedLeavesNothingBehind() throws {
        let (app, controller, panes) = open(tabs: 1)
        defer { controller.window?.close() }
        _ = app
        controller.newTab(directory: "/tmp")
        #expect(controller.tabBar.backButton.isEnabled)
        controller.remove(try #require(active(controller)))
        #expect(active(controller) == panes[0])
        #expect(!controller.tabBar.backButton.isEnabled && AppDelegate.isAtAnEnd(.goBack, of: controller))
        // Moved to another window is the same.
        controller.newTab(directory: "/tmp")
        let tab = try #require(controller.layout.selectedTab)
        let moved = try #require(controller.detach(tab))
        moved.panes.values.forEach { $0.terminate() }
        #expect(active(controller) == panes[0] && !controller.history.canGoBack)
    }

    @Test func aTabClosedAfterGoingBackKeepsWhatIsAhead() {
        let (app, controller, panes) = open(tabs: 3)
        defer { controller.window?.close() }
        _ = app
        controller.showTab(at: 0)
        controller.showTab(at: 1)
        controller.goBack()
        controller.remove(panes[0])
        #expect(!controller.layout.panes.contains(panes[0]))
        // One of the two others is on show now, and the other is one press away.
        let now = active(controller)
        if controller.history.canGoForward { controller.goForward() } else { controller.goBack() }
        #expect(active(controller) != now)
    }

    @Test func aPanelMovedOrTurnedOffSince() {
        let (app, controller, _) = open(tabs: 2)
        defer { controller.window?.close() }
        controller.showTab(at: 0)
        controller.hidePanel(Window.agentsPanel)
        controller.hidePanel(Window.connectionsPanel)
        controller.movePanel(Window.agentsPanel, to: DockPlace(.right), at: 0)
        app.panels.set(Window.connectionsPanel, on: false)
        controller.goBack()
        #expect(controller.layout.shownPanels == [DockPlace(.right): Window.agentsPanel])
        #expect(!app.panels.isOn(Window.connectionsPanel))
    }
}
