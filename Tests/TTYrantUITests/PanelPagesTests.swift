import AppKit
import PluginKit
import SwiftUI
import Testing
import TTYrantKit
@testable import TTYrantUI

/// Pages that cover a panel, by themselves and with tickets over agents.
@MainActor
@Suite struct PanelPagesTests {
    // MARK: By themselves

    @MainActor private final class Log { var opened: [String] = [] }

    private func page(_ name: String, _ log: Log? = nil) -> PanelPage {
        PanelPage(id: name, title: { name }, onOpen: { log?.opened.append(name) }) {
            IconView(.globe, size: 16)
        } buttons: {
            EmptyView()
        } content: {
            Text(name)
        }
    }

    @Test func eachSubjectHasItsOwnPage() {
        let pages = PanelPages()
        let log = Log()
        var subject: String? = "a"
        var moves: [[String?]] = []
        pages.subject = { subject }
        pages.onMove = { moves.append([$0.subject, $0.page?.title(), $1.page?.title()]) }
        pages.show(page("One", log), over: "a")
        #expect(pages.shown?.title() == "One")
        subject = "b"
        #expect(pages.shown == nil)
        // Nothing would be seen of a page of the other one.
        #expect(pages.go(to: PanelPages.Place(subject: "a", page: nil)) == .notOnShow)
        #expect(!pages.isAt(PanelPages.Place(subject: "a", page: page("One"))))
        pages.close()
        subject = "a"
        #expect(pages.isAt(PanelPages.Place(subject: "a", page: page("One"))))
        pages.close()
        #expect(pages.shown == nil)
        let step = pages.go(to: PanelPages.Place(subject: "a", page: page("One", log)))
        #expect(step == .went && pages.shown?.title() == "One")
        #expect(log.opened == ["One", "One"])
        // Going back or forward is no move of its own, nor is closing nothing.
        #expect(moves == [["a", nil, "One"], ["a", "One", nil]])
        pages.keep { $0 != "a" }
        #expect(pages.shown == nil && moves.count == 2)
    }

    private struct Tall: View {
        var body: some View {
            ScrollView { VStack(spacing: 0) { ForEach(0..<100, id: \.self) { Text("Row \($0)").frame(height: 30) } } }
        }
    }

    @Test func theCoveredPanelStaysWhereItWasScrolled() async throws {
        let pages = PanelPages()
        pages.subject = { "a" }
        let view = NSHostingView(rootView: PagedPanel(pages: pages, font: .body, onHide: {}) { Tall() })
        view.sizingOptions = []
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 300), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }
        func scroll() -> NSScrollView? {
            func find(_ view: NSView) -> NSScrollView? { (view as? NSScrollView) ?? view.subviews.lazy.compactMap(find).first }
            view.layoutSubtreeIfNeeded()
            return find(view)
        }
        await waitUntil { (scroll()?.documentView?.frame.height ?? 0) > 1000 }
        let before = try #require(scroll())
        before.contentView.scroll(to: NSPoint(x: 0, y: 600))
        before.reflectScrolledClipView(before.contentView)
        try await Task.sleep(for: .milliseconds(50))
        let place = before.contentView.bounds.origin.y
        #expect(place > 0)
        pages.show(page("One"), over: "a")
        view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        pages.close()
        try await Task.sleep(for: .milliseconds(100))
        #expect(scroll() === before)
        #expect(abs(before.contentView.bounds.origin.y - place) < 1)
    }

    // MARK: Tickets over agents

    private static let detail = TerminalWindowController.agentDetailPanel

    private static func ticket(_ key: String) -> AgentTicket {
        AgentTicket(
            plugin: "made-up", ticket: key, key: key, title: "Title", url: "https://example.com/\(key)", status: "Open",
            progress: .toDo, reason: .branch)
    }

    private func start(_ pane: String, in store: AgentStore, _ event: String = "SessionStart") throws {
        let json = #"{"hook_event_name":"\#(event)","session_id":"s-\#(pane)"}"#
        store.apply(try #require(AgentEvent(paneID: pane, payload: Data(json.utf8))))
    }

    /// A window with a tab for each agent, the last one on show.
    private func open(agents count: Int = 1, hasPlugin: Bool = true) throws -> (AppDelegate, TerminalWindowController, [String]) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ttyrant-pages-\(UUID().uuidString)")
        let store = AgentStore(archive: folder, cli: GitHubCLI(places: ["/nonexistent"]))
        let plugin = TicketPlugin(
            id: "made-up", matcher: .init([]), resolve: { _, _, _ in TicketAnswer() }, ticket: { _ in TicketAnswer() })
        store.tickets.plugins = { hasPlugin ? [plugin] : [] }
        let app = AppDelegate(connections: ConnectionStore(fileURL: nil), panels: PanelStore(), agents: store)
        app.tickets.openInBrowser = { _ in Issue.record("The browser was asked to open a ticket.") }
        let controller = TerminalWindowController(app: app)
        for _ in 0..<count { controller.newTab(directory: "/tmp") }
        // A shell at its prompt runs no agent, which would end those made up here.
        for tab in controller.layout.allTabs { (controller.pane(tab.activePane) as? TerminalPane)?.onPromptStarted = {} }
        let panes = controller.layout.allTabs.map(\.activePane.rawValue.uuidString)
        for pane in panes { try start(pane, in: store) }
        controller.showAgentStatus()
        return (app, controller, panes)
    }

    private func key(_ controller: TerminalWindowController) -> String? { controller.agentsModel.pages.shown?.title() }

    @Test func aTicketCoversTheDetailAndTheTerminalKeepsTheKeyboard() throws {
        let (app, controller, panes) = try open()
        defer { controller.window?.close() }
        let responder = controller.window?.firstResponder
        #expect(responder === controller.activePane?.keyView)
        controller.agentsModel.onShowTicket(panes[0], Self.ticket("A-1"))
        #expect(key(controller) == "A-1")
        #expect(controller.layout.isShowing(Self.detail))
        #expect(app.tickets.model(Self.ticket("A-1"), for: panes[0]).shown?.listed.key == "A-1")
        #expect(controller.window?.firstResponder === responder)
        controller.goBack()
        #expect(key(controller) == nil && controller.layout.isShowing(Self.detail))
        controller.goForward()
        #expect(key(controller) == "A-1")
        // Its own button is the same as Back when it was the last move.
        controller.agentsModel.pages.close()
        #expect(key(controller) == nil && !controller.history.canGoBack)
        controller.goForward()
        #expect(key(controller) == "A-1")
        // Hidden with the ticket open, Back shows the detail.
        controller.hidePanel(Self.detail)
        controller.goBack()
        #expect(key(controller) == nil && controller.layout.isShowing(Self.detail))
    }

    @Test func withoutAPluginATicketOpensInTheBrowser() throws {
        let (app, controller, panes) = try open(hasPlugin: false)
        defer { controller.window?.close() }
        var opened: [String] = []
        app.tickets.openInBrowser = { opened.append($0.key) }
        controller.agentsModel.onShowTicket(panes[0], Self.ticket("A-1"))
        #expect(opened == ["A-1"] && key(controller) == nil)
        #expect(!controller.layout.isShowing(Self.detail) && !controller.history.canGoBack)
    }

    @Test func thePagesOwnBackLeavesTheOtherPanelsAlone() throws {
        let (app, controller, panes) = try open()
        defer { controller.window?.close() }
        _ = app
        controller.agentsModel.onShowTicket(panes[0], Self.ticket("A-1"))
        let tree = controller.connectionsModel
        for row in ["A", "B", "C"] { tree.visit(row) }
        controller.agentsModel.pages.close()
        #expect(key(controller) == nil && tree.selected == "C")
        controller.goBack()
        #expect(key(controller) == "A-1" && tree.selected == "C")
    }

    @Test func eachAgentHasItsOwnTicketAndBackSwitchesNoTabs() throws {
        let (app, controller, panes) = try open(agents: 2)
        defer { controller.window?.close() }
        _ = app
        let tabs = controller.layout.allTabs.map(\.id)
        controller.agentsModel.onShowTicket(panes[1], Self.ticket("B-1"))
        controller.showTab(at: 0)
        #expect(controller.agentsModel.detailed?.paneID == panes[0] && key(controller) == nil)
        controller.agentsModel.onShowTicket(panes[0], Self.ticket("A-1"))
        controller.goBack()
        #expect(key(controller) == nil)
        controller.goBack()
        #expect(controller.layout.selectedTab == tabs[0] && key(controller) == nil)
        controller.showTab(at: 1)
        #expect(key(controller) == "B-1")
        controller.goBack()
        #expect(key(controller) == nil)
    }

    @Test func aDraftStaysAndTheKeyboardLeavesIt() async throws {
        let (app, controller, panes) = try open()
        defer { controller.window?.close() }
        let model = app.tickets.model(Self.ticket("A-1"), for: panes[0])
        controller.agentsModel.onShowTicket(panes[0], Self.ticket("A-1"))
        model.draft = "Half a comment"
        // A field where the page's comment is.
        try type(in: controller)
        controller.goBack()
        #expect(controller.window?.firstResponder === controller.activePane?.keyView)
        controller.goForward()
        #expect(model.draft == "Half a comment")
        // Kept too when the ticket is clicked again, and when the agent is gone.
        controller.agentsModel.pages.close()
        controller.agentsModel.onShowTicket(panes[0], Self.ticket("A-1"))
        app.tickets.keep { _ in false }
        #expect(app.tickets.model(Self.ticket("A-1"), for: panes[0]).draft == "Half a comment")
        model.draft = ""
        app.tickets.keep { _ in false }
        #expect(app.tickets.count == 0)
    }

    /// Gives the keyboard to a field in the detail, as a page's comment has it.
    @discardableResult
    private func type(in controller: TerminalWindowController) throws -> NSTextView {
        func find(_ view: NSView) -> NSView? {
            view is NSHostingView<AgentDetailView> ? view : view.subviews.lazy.compactMap(find).first
        }
        let field = NSTextView(frame: NSRect(x: 0, y: 0, width: 50, height: 20))
        try #require(controller.window?.contentView.flatMap(find)).addSubview(field)
        controller.window?.makeFirstResponder(field)
        #expect(controller.window?.firstResponder === field)
        return field
    }

    @Test func onlyTheEndOfTheAgentOnShowTakesTheKeyboardFromItsTicket() async throws {
        let (app, controller, panes) = try open(agents: 2)
        defer { controller.window?.close() }
        controller.agentsModel.onShowTicket(panes[0], Self.ticket("A-1"))
        controller.agentsModel.onShowTicket(panes[1], Self.ticket("B-1"))
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        let field = try type(in: controller)
        try start(panes[0], in: app.agents, "SessionEnd")
        controller.showAgentStatus()
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        #expect(key(controller) == "B-1" && controller.window?.firstResponder === field)
        try start(panes[1], in: app.agents, "SessionEnd")
        controller.showAgentStatus()
        #expect(await waitUntil {
            controller.window?.contentView?.layoutSubtreeIfNeeded()
            return controller.window?.firstResponder === controller.activePane?.keyView
        })
        // Nor do their moves keep Back lit.
        #expect(key(controller) == nil && !controller.history.canGoBack)
    }

    /// In the order they were opened, and in the other.
    @Test(arguments: [0, 1]) func backClosesTheTicketOfEachAgentOnceItIsOnShow(_ first: Int) throws {
        let (app, controller, panes) = try open(agents: 2)
        defer { controller.window?.close() }
        _ = app
        for index in 0...1 {
            controller.showTab(at: index)
            controller.agentsModel.onShowTicket(panes[index], Self.ticket("T-\(index)"))
        }
        for index in [first, 1 - first] {
            controller.showTab(at: index)
            #expect(key(controller) == "T-\(index)" && !AppDelegate.isAtAnEnd(.goBack, of: controller))
            controller.goBack()
            #expect(key(controller) == nil)
        }
        #expect(!controller.history.canGoBack)
    }

    /// An agent pinned in one window, with its tab in another.
    @Test func twoWindowsReadTwoTicketsOfOneAgent() throws {
        let (app, controller, panes) = try open(agents: 2)
        let target = TerminalWindowController(app: app)
        target.newTab(directory: "/tmp")
        defer { [controller, target].forEach { $0.window?.close() } }
        controller.agentsModel.togglePin()
        controller.agentsModel.onShowTicket(panes[1], Self.ticket("A-1"))
        let (tab, moved, pages) = try #require(controller.detach(controller.layout.allTabs[1].id))
        target.adopt(tab, panes: moved, pages: pages)
        #expect(controller.agentsModel.detailed?.paneID == panes[1])
        controller.agentsModel.onShowTicket(panes[1], Self.ticket("B-1"))
        #expect(key(controller) == "B-1" && key(target) == "A-1")
        #expect(app.tickets.model(Self.ticket("A-1"), for: panes[1]).shown?.listed.key == "A-1")
        #expect(app.tickets.model(Self.ticket("B-1"), for: panes[1]).shown?.listed.key == "B-1")
    }

    @Test func aTurnThatWasFoundIsNotBehindATicket() throws {
        let (app, controller, panes) = try open()
        defer { controller.window?.close() }
        _ = app
        controller.agentsModel.onShowTicket(panes[0], Self.ticket("A-1"))
        controller.show(FoundTurn(pane: panes[0], turn: 1, query: SearchQuery("word")))
        #expect(key(controller) == nil && controller.agentsModel.found != nil)
    }

    @Test func aTicketGoesWithItsAgent() throws {
        let (app, controller, panes) = try open(agents: 2)
        let target = TerminalWindowController(app: app)
        target.newTab(directory: "/tmp")
        defer { [controller, target].forEach { $0.window?.close() } }
        controller.agentsModel.onShowTicket(panes[1], Self.ticket("B-1"))
        let (tab, moved, pages) = try #require(controller.detach(controller.layout.allTabs[1].id))
        target.adopt(tab, panes: moved, pages: pages)
        #expect(key(target) == "B-1" && key(controller) == nil)
        // It was opened in the other window.
        #expect(!target.history.canGoBack)
        // Another agent in the same pane starts with its own detail.
        try start(panes[1], in: app.agents, "SessionEnd")
        target.showAgentStatus()
        try start(panes[1], in: app.agents)
        #expect(target.agentsModel.detailed?.paneID == panes[1] && key(target) == nil)
    }

    /// A layout saved with the Tickets panel on show still opens.
    @Test func aSavedLayoutWithTheTicketsPanelOpens() {
        let app = AppDelegate(connections: ConnectionStore(fileURL: nil), panels: PanelStore())
        var right = Dock(length: 320)
        right.panels = ["agentDetail", "tickets"]
        right.selectedPanel = "tickets"
        right.isVisible = true
        let controller = TerminalWindowController(app: app, docks: [.right: right])
        defer { controller.window?.close() }
        #expect(!controller.layout.docks.values.contains { $0.panels.contains("tickets") })
        #expect(!controller.layout.shownPanels.values.contains("tickets"))
    }
}
