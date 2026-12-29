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
        pages.keep { subject, _ in subject != "a" }
        #expect(pages.shown == nil && moves.count == 2)
    }

    private struct Tall: View {
        var body: some View {
            ScrollView { VStack(spacing: 0) { ForEach(0..<100, id: \.self) { Text("Row \($0)").frame(height: 30) } } }
        }
    }

    @Test func theCoveredPanelStaysWhereItWasScrolled() async throws {
        let (tall, cover) = (NSHostingView(rootView: Tall()), NSView())
        tall.sizingOptions = []
        func panel(_ id: String, _ view: NSView) -> DockPanel {
            DockPanel(info: PanelInfo(id: id, title: id, icon: .globe, home: DockPlace(.right)), view: view)
        }
        let area = DockAreaView(
            frame: NSRect(x: 0, y: 0, width: 900, height: 400), panels: [panel("tall", tall), panel("cover", cover)])
        let window = NSWindow(contentRect: area.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = area
        defer { window.close() }
        var dock = Dock(length: 300)
        dock[.upper] = DockGroup(panels: ["tall"], selectedPanel: "tall", isVisible: true)
        var covered = dock
        covered.selectedPanel = "cover"
        area.show([.right: dock])
        func scroll() -> NSScrollView? {
            func find(_ view: NSView) -> NSScrollView? { (view as? NSScrollView) ?? view.subviews.lazy.compactMap(find).first }
            area.layoutSubtreeIfNeeded()
            return find(tall)
        }
        await waitUntil { (scroll()?.documentView?.frame.height ?? 0) > 1000 }
        let before = try #require(scroll())
        before.contentView.scroll(to: NSPoint(x: 0, y: 600))
        before.reflectScrolledClipView(before.contentView)
        try await Task.sleep(for: .milliseconds(50))
        let place = before.contentView.bounds.origin.y
        #expect(place > 0)
        area.show([.right: covered])
        #expect(cover.superview != nil && tall.superview == nil)
        try await Task.sleep(for: .milliseconds(100))
        area.show([.right: dock])
        try await Task.sleep(for: .milliseconds(100))
        #expect(tall.superview != nil && scroll() === before)
        #expect(abs(before.contentView.bounds.origin.y - place) < 1)
    }

    // MARK: Tickets of agents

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
        let store = AgentStore(archive: folder)
        let plugin = TicketPlugin(
            id: "made-up", matcher: .init([]), resolve: { _, _, _ in TicketAnswer() }, ticket: { _ in TicketAnswer() })
        store.tickets.plugins = { hasPlugin ? [plugin] : [] }
        let app = AppDelegate(connections: ConnectionStore(fileURL: nil), panels: PanelStore(), agents: store)
        app.tickets.openInBrowser = { _ in Issue.record("The browser was asked to open a ticket.") }
        let controller = TerminalWindowController(app: app)
        // As after a launch: opening the tabs one by one would be moves.
        var layout = WindowLayout()
        for _ in 0..<count { layout.insert(Tab(pane: PaneID())) }
        controller.restore(
            SavedState.Window(
                frame: .init(x: 0, y: 0, width: 900, height: 600), layout: layout,
                panes: layout.panes.map { SavedState.Pane(id: $0, directory: "/tmp") }))
        // A shell at its prompt runs no agent, which would end those made up here.
        for tab in controller.layout.allTabs { (controller.pane(tab.activePane) as? TerminalPane)?.onPromptStarted = {} }
        let panes = controller.layout.allTabs.map(\.activePane.rawValue.uuidString)
        for pane in panes { try start(pane, in: store) }
        controller.showAgentStatus()
        return (app, controller, panes)
    }

    private func key(_ controller: TerminalWindowController) -> String? { controller.viewer.shown?.title() }

    @Test func aTicketCoversTheDetailAndTheTerminalKeepsTheKeyboard() throws {
        let (app, controller, panes) = try open()
        defer { controller.window?.close() }
        controller.togglePanel(Self.detail)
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
        controller.viewer.close()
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
        controller.viewer.close()
        #expect(key(controller) == nil && tree.selected == "C")
        controller.goBack()
        #expect(key(controller) == "A-1" && tree.selected == "C")
    }

    @Test func eachAgentHasItsOwnTicketAndBackGoesThroughTheirTabs() throws {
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
        #expect(controller.layout.selectedTab == tabs[1] && key(controller) == "B-1")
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
        controller.viewer.close()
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
            view is NSHostingView<ViewerView> ? view : view.subviews.lazy.compactMap(find).first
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

    @Test func backGoesToTheAgentSteppedFromBeforeItClosesItsTicket() throws {
        let (app, controller, panes) = try open(agents: 2)
        defer { controller.window?.close() }
        _ = app
        func step(to index: Int) {
            if controller.layout.tabs[index].id != controller.layout.selectedTab { controller.selectTab(offset: 1) }
        }
        for index in 0...1 {
            step(to: index)
            controller.agentsModel.onShowTicket(panes[index], Self.ticket("T-\(index)"))
        }
        step(to: 0)
        var seen: [String?] = []
        while controller.history.canGoBack {
            controller.goBack()
            seen.append(key(controller))
        }
        #expect(seen == ["T-1", nil, "T-0", nil])
    }

    /// An agent pinned in one window, with its tab in another.
    @Test func twoWindowsReadTwoTicketsOfOneAgent() throws {
        let (app, controller, panes) = try open(agents: 2)
        let target = TerminalWindowController(app: app)
        target.newTab(directory: "/tmp")
        defer { [controller, target].forEach { $0.window?.close() } }
        controller.agentsModel.togglePin()
        controller.agentsModel.onShowTicket(panes[1], Self.ticket("A-1"))
        let (tab, moved, pages, _) = try #require(controller.detach(controller.layout.allTabs[1].id))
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
        let (tab, moved, pages, _) = try #require(controller.detach(controller.layout.allTabs[1].id))
        target.adopt(tab, panes: moved, pages: pages)
        #expect(key(target) == "B-1" && key(controller) == nil)
        // It was opened in the other window: here Back only leaves the tab.
        #expect(target.history.moves.count == 1)
        target.goBack()
        #expect(target.viewer.page(over: tab.id.rawValue.uuidString)?.title() == "B-1" && !target.history.canGoBack)
        target.goForward()
        #expect(key(target) == "B-1")
        // Another agent in the same pane starts with its own detail.
        try start(panes[1], in: app.agents, "SessionEnd")
        target.showAgentStatus()
        try start(panes[1], in: app.agents)
        #expect(target.agentsModel.detailed?.paneID == panes[1] && key(target) == nil)
    }

    // MARK: After a relaunch

    /// A plugin that counts how often it is asked for a ticket.
    @MainActor private final class Asked {
        var count = 0
        var plugin: TicketPlugin { PanelPagesTests.madeUp { [weak self] in self?.count += 1 } }
    }

    private static func madeUp(_ asked: @escaping @MainActor @Sendable () -> Void = {}) -> TicketPlugin {
        TicketPlugin(
            id: "made-up", matcher: .init([]), resolve: { _, _, _ in TicketAnswer() },
            ticket: { _ in
                await asked()
                return TicketAnswer()
            })
    }

    /// The app as it is after a launch, before Claude is back in any pane.
    private func relaunched(with plugins: [TicketPlugin]) -> AppDelegate {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ttyrant-pages-\(UUID().uuidString)")
        let store = AgentStore(archive: folder)
        store.tickets.plugins = { plugins }
        let app = AppDelegate(connections: ConnectionStore(fileURL: nil), panels: PanelStore(), agents: store)
        app.tickets.openInBrowser = { _ in Issue.record("The browser was asked to open a ticket.") }
        return app
    }

    /// The window as a quit writes it and a launch reads it.
    private func saved(_ controller: TerminalWindowController) throws -> SavedState.Window {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ttyrant-pages-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("state.json")
        try SavedState(windows: [try #require(controller.snapshot(logging: false))]).save(to: file)
        return try #require(SavedState.load(from: file)?.windows.first)
    }

    @Test func eachAgentHasItsOwnTicketAgainAfterARelaunch() throws {
        let (first, source, panes) = try open(agents: 3)
        defer { source.window?.close() }
        _ = first
        source.agentsModel.onShowTicket(panes[0], Self.ticket("A-1"))
        source.agentsModel.onShowTicket(panes[1], Self.ticket("B-1"))
        let window = try saved(source)
        #expect(window.panes.map(\.ticket?.key) == ["A-1", "B-1", nil])
        #expect(window.panes.map(\.ticketSession) == ["s-\(panes[0])", "s-\(panes[1])", nil])

        let app = relaunched(with: [Self.madeUp()])
        let copy = TerminalWindowController(app: app)
        defer { copy.window?.close() }
        #expect(copy.restore(window))
        for tab in copy.layout.allTabs { (copy.pane(tab.activePane) as? TerminalPane)?.onPromptStarted = {} }
        // Claude is not back yet, and the tickets wait for it. A quit now does not lose them.
        copy.showAgentStatus()
        #expect(key(copy) == nil && app.tickets.count == 0)
        #expect(try saved(copy).panes == window.panes)
        for pane in panes { try start(pane, in: app.agents) }
        copy.showAgentStatus()

        // The last tab is on show, whose agent had no ticket.
        #expect(copy.agentsModel.detailed?.paneID == panes[2] && key(copy) == nil)
        // Stepping is no move, so Back closes the ticket before it switches tabs.
        copy.selectTab(offset: -1)
        #expect(key(copy) == "B-1")
        copy.selectTab(offset: -1)
        #expect(key(copy) == "A-1")
        #expect(app.tickets.model(Self.ticket("A-1"), for: panes[0]).shown?.listed == Self.ticket("A-1"))
        // Back closes it, and only it.
        copy.goBack()
        #expect(key(copy) == nil)
        copy.selectTab(offset: 1)
        #expect(key(copy) == "B-1")
        copy.viewer.close()
        #expect(key(copy) == nil)
        #expect(try saved(copy).panes.map(\.ticket?.key) == [nil, nil, nil])
    }

    @Test func aTicketPutBackIsReadOnlyOnceItIsOnScreen() async throws {
        let (first, source, panes) = try open(agents: 2)
        defer { source.window?.close() }
        _ = first
        for (pane, key) in zip(panes, ["A-1", "B-1"]) { source.agentsModel.onShowTicket(pane, Self.ticket(key)) }
        let window = try saved(source)

        let asked = Asked()
        let app = relaunched(with: [asked.plugin])
        let copy = TerminalWindowController(app: app)
        defer { copy.window?.close() }
        #expect(copy.restore(window))
        for tab in copy.layout.allTabs { (copy.pane(tab.activePane) as? TerminalPane)?.onPromptStarted = {} }
        for pane in panes { try start(pane, in: app.agents) }
        copy.showAgentStatus()
        #expect(key(copy) == "B-1")
        // The one on show is asked for, the other is not.
        await waitUntil { asked.count > 0 }
        try await Task.sleep(for: .milliseconds(100))
        #expect(asked.count == 1)
        #expect(app.tickets.model(Self.ticket("A-1"), for: panes[0]).shown?.problem == nil)
    }

    @Test func aTicketWhosePluginIsOffComesBackWithWhatWasSaved() async throws {
        let (first, source, panes) = try open()
        defer { source.window?.close() }
        _ = first
        source.agentsModel.onShowTicket(panes[0], Self.ticket("A-1"))
        let window = try saved(source)

        let app = relaunched(with: [])
        let copy = TerminalWindowController(app: app)
        defer { copy.window?.close() }
        #expect(copy.restore(window))
        (copy.activePane as? TerminalPane)?.onPromptStarted = {}
        try start(panes[0], in: app.agents)
        copy.showAgentStatus()
        #expect(key(copy) == "A-1")
        let model = app.tickets.model(Self.ticket("A-1"), for: panes[0])
        await waitUntil { model.shown?.problem != nil }
        #expect(model.shown?.listed == Self.ticket("A-1"))
        #expect(model.shown?.problem?.message == "The plugin this ticket is from is off.")
        // It is still the one saved.
        #expect(try saved(copy).panes.map(\.ticket) == [Self.ticket("A-1")])
    }

    /// Its tab is in another window by the time Claude is back.
    @Test func aHeldTicketGoesWithItsTab() throws {
        let (first, source, panes) = try open(agents: 2)
        defer { source.window?.close() }
        _ = first
        source.agentsModel.onShowTicket(panes[1], Self.ticket("B-1"))
        let window = try saved(source)

        let app = relaunched(with: [Self.madeUp()])
        let copy = TerminalWindowController(app: app)
        let target = TerminalWindowController(app: app)
        target.newTab(directory: "/tmp")
        defer { [copy, target].forEach { $0.window?.close() } }
        #expect(copy.restore(window))
        let (tab, moved, pages, held) = try #require(copy.detach(copy.layout.allTabs[1].id))
        target.adopt(tab, panes: moved, pages: pages, held: held)
        for tab in copy.layout.allTabs + target.layout.allTabs {
            ((copy.pane(tab.activePane) ?? target.pane(tab.activePane)) as? TerminalPane)?.onPromptStarted = {}
        }
        #expect(try saved(target).panes.map(\.ticket?.key).contains("B-1"))
        #expect(try saved(copy).panes.map(\.ticket?.key) == [nil])
        for pane in panes { try start(pane, in: app.agents) }
        [copy, target].forEach { $0.showAgentStatus() }
        #expect(key(target) == "B-1" && target.history.canGoBack)
        #expect(copy.viewer.page(over: tab.id.rawValue.uuidString) == nil && !copy.history.canGoBack)
    }

    /// The user went back while Claude was on its way: what they left is still ahead.
    @Test func aTicketPutBackLeavesWhatIsAhead() throws {
        let (first, source, panes) = try open(agents: 2)
        defer { source.window?.close() }
        _ = first
        source.showTab(at: 0)
        source.agentsModel.onShowTicket(panes[0], Self.ticket("A-1"))
        source.showTab(at: 1)
        let window = try saved(source)

        let app = relaunched(with: [Self.madeUp()])
        let copy = TerminalWindowController(app: app)
        defer { copy.window?.close() }
        #expect(copy.restore(window))
        for tab in copy.layout.allTabs { (copy.pane(tab.activePane) as? TerminalPane)?.onPromptStarted = {} }
        // The agent on show is back first; the user opens a ticket over it and goes back.
        try start(panes[1], in: app.agents)
        copy.showAgentStatus()
        copy.agentsModel.onShowTicket(panes[1], Self.ticket("B-1"))
        copy.goBack()
        #expect(key(copy) == nil && copy.history.canGoForward)
        try start(panes[0], in: app.agents)
        copy.showAgentStatus()
        #expect(copy.history.canGoForward)
        copy.goForward()
        #expect(key(copy) == "B-1")
        copy.selectTab(offset: 1)
        #expect(key(copy) == "A-1")
        copy.goBack()
        #expect(key(copy) == "B-1")
    }

    /// Claude could not be resumed and was started afresh, or was late.
    @Test(arguments: [true, false]) func aTicketComesBackOnlyOverItsOwnSessionAndInTime(_ isLate: Bool) async throws {
        let (first, source, panes) = try open()
        defer { source.window?.close() }
        _ = first
        source.agentsModel.onShowTicket(panes[0], Self.ticket("A-1"))
        let window = try saved(source)

        let asked = Asked()
        let app = relaunched(with: [asked.plugin])
        let copy = TerminalWindowController(app: app)
        defer { copy.window?.close() }
        #expect(copy.restore(window))
        (copy.activePane as? TerminalPane)?.onPromptStarted = {}
        if isLate {
            copy.putBackTickets(at: Date() + 61)
            try start(panes[0], in: app.agents)
        } else {
            let json = #"{"hook_event_name":"SessionStart","session_id":"another"}"#
            app.agents.apply(try #require(AgentEvent(paneID: panes[0], payload: Data(json.utf8))))
        }
        copy.showAgentStatus()
        #expect(copy.agentsModel.detailed?.paneID == panes[0] && key(copy) == nil)
        #expect(!copy.history.canGoBack && app.tickets.count == 0)
        #expect(try saved(copy).panes.map(\.ticket) == [nil])
        // Its own session, coming later, does not get it either.
        try start(panes[0], in: app.agents)
        copy.showAgentStatus()
        #expect(key(copy) == nil)
        try await Task.sleep(for: .milliseconds(100))
        #expect(asked.count == 0)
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
