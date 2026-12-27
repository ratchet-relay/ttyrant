import AppKit
import PluginKit
import Testing
import TTYrantKit
@testable import TTYrantUI

/// A file's diff in the viewer, and Back and Forward through diffs.
@MainActor
@Suite struct DiffPageTests {
    private typealias Window = TerminalWindowController

    /// A repository with these files committed and then changed.
    private func repository(_ files: [String] = ["a.txt", "b.txt", "c.txt"]) async throws -> URL {
        let repo = FileManager.default.temporaryDirectory
            .appendingPathComponent("ttyrant-diff-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try #require(await git(["init", "--quiet"], in: repo.path) != nil)
        for setting in [["user.name", "T"], ["user.email", "t@example.com"], ["commit.gpgsign", "false"]] {
            try #require(await git(["config"] + setting, in: repo.path) != nil)
        }
        for file in files { try Data("one\n".utf8).write(to: repo.appendingPathComponent(file)) }
        try #require(await git(["add", "."], in: repo.path) != nil)
        try #require(await git(["commit", "--quiet", "-m", "start"], in: repo.path) != nil)
        for file in files { try Data("one\n\(file)\n".utf8).write(to: repo.appendingPathComponent(file)) }
        return repo
    }

    /// A window with a tab for each pane, all in the repository, the last on show.
    private func open(_ repo: URL, tabs count: Int = 1, agents: Bool = false) async throws -> (AppDelegate, Window, [String]) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ttyrant-diffs-\(UUID().uuidString)")
        let store = AgentStore(archive: folder, cli: GitHubCLI(places: ["/nonexistent"]))
        let plugin = TicketPlugin(
            id: "made-up", matcher: .init([]), resolve: { _, _, _ in TicketAnswer() }, ticket: { _ in TicketAnswer() })
        store.tickets.plugins = { [plugin] }
        let app = AppDelegate(connections: ConnectionStore(fileURL: nil), panels: PanelStore(), agents: store)
        let controller = Window(app: app)
        var layout = WindowLayout()
        for _ in 0..<count { layout.insert(Tab(pane: PaneID())) }
        controller.restore(
            SavedState.Window(
                frame: .init(x: 0, y: 0, width: 900, height: 600), layout: layout,
                panes: layout.panes.map { SavedState.Pane(id: $0, directory: repo.path) }))
        for tab in controller.layout.allTabs { (controller.pane(tab.activePane) as? TerminalPane)?.onPromptStarted = {} }
        let panes = controller.layout.allTabs.map(\.activePane.rawValue.uuidString)
        if agents {
            for pane in panes { try send("SessionStart", to: pane, in: store) }
            controller.showAgentStatus()
        }
        try await wait { controller.gitModel.status?.files.count == 3 }
        return (app, controller, panes)
    }

    private func send(_ event: String, to pane: String, in store: AgentStore) throws {
        let json = #"{"hook_event_name":"\#(event)","session_id":"s-\#(pane)"}"#
        store.apply(try #require(AgentEvent(paneID: pane, payload: Data(json.utf8))))
    }

    private func wait(_ location: SourceLocation = #_sourceLocation, for condition: () -> Bool) async throws {
        for _ in 0..<1000 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        try #require(condition(), sourceLocation: location)
    }

    private func click(_ name: String, staged: Bool = false, isStep: Bool = false, in controller: Window) throws {
        let file = try #require(controller.gitModel.status?.files.first { $0.path == name })
        controller.gitModel.onShowDiff(file, staged, isStep)
    }

    private func model(_ controller: Window) throws -> DiffPageModel {
        controller.diffs.model(for: try #require(controller.viewer.subject()))
    }
    private func title(_ controller: Window) -> String? { controller.viewer.shown?.title() }

    @Test func aDiffIsInTheViewerInATabWithNoAgentToo() async throws {
        let repo = try await repository()
        defer { try? FileManager.default.removeItem(at: repo) }
        let (app, controller, panes) = try await open(repo)
        defer { controller.window?.close() }
        #expect(!controller.isViewing)
        try click("a.txt", in: controller)
        #expect(title(controller) == "a.txt" && controller.isViewing)
        #expect(controller.gitModel.shown()?.path == "a.txt")
        let model = try model(controller)
        try await wait { model.diff?.added == 1 }
        // An agent elsewhere coming or going leaves it alone.
        controller.showAgentStatus()
        #expect(title(controller) == "a.txt")
        try click("b.txt", in: controller)
        controller.goBack()
        #expect(title(controller) == "a.txt" && model.subject?.file.path == "a.txt")
        controller.goBack()
        #expect(title(controller) == nil && !controller.isViewing && controller.gitModel.shown() == nil)
        controller.goForward()
        controller.goForward()
        #expect(title(controller) == "b.txt" && controller.isViewing)
        // The page's own button closes it.
        controller.viewer.close()
        #expect(title(controller) == nil && !controller.isViewing)
        controller.goBack()
        #expect(title(controller) != nil && controller.isViewing)
        _ = app
    }

    @Test func aDiffAndATicketTakeEachOthersPlaceAndEachTabHasItsOwn() async throws {
        let repo = try await repository()
        defer { try? FileManager.default.removeItem(at: repo) }
        let (app, controller, panes) = try await open(repo, tabs: 2, agents: true)
        defer { controller.window?.close() }
        _ = app
        let ticket = AgentTicket(
            plugin: "made-up", ticket: "1", key: "A-1", title: "One", url: "https://example.com/1", status: "Open",
            progress: .toDo, reason: .branch)
        controller.agentsModel.onShowTicket(panes[1], ticket)
        try click("a.txt", in: controller)
        #expect(title(controller) == "a.txt")
        controller.showTab(at: 0)
        #expect(title(controller) == nil && !controller.isViewing && controller.gitModel.shown() == nil)
        try await wait { controller.gitModel.status?.files.count == 3 }
        try click("b.txt", in: controller)
        controller.viewer.close()
        #expect(title(controller) == nil && !controller.isViewing)
        controller.goBack()
        #expect(title(controller) == "a.txt" && controller.gitModel.shown()?.path == "a.txt")
        controller.goBack()
        #expect(title(controller) == "A-1")
        controller.goBack()
        #expect(title(controller) == nil && !controller.isViewing)
    }

    @Test func aStepWithTheKeyboardIsNoMove() async throws {
        let repo = try await repository()
        defer { try? FileManager.default.removeItem(at: repo) }
        let (app, controller, _) = try await open(repo)
        defer { controller.window?.close() }
        _ = app
        for _ in 0..<3 { _ = controller.gitModel.press(.down) }
        #expect(title(controller) == "c.txt" && controller.history.moves.count == 1)
        try click("a.txt", in: controller)
        controller.goBack()
        #expect(title(controller) == "c.txt")
        controller.goBack()
        #expect(title(controller) == nil && !controller.history.canGoBack)
    }

    @Test func aStagedFileKeepsItsPlaceAndACommittedOneIsPassedOver() async throws {
        let repo = try await repository()
        defer { try? FileManager.default.removeItem(at: repo) }
        let (app, controller, panes) = try await open(repo)
        defer { controller.window?.close() }
        _ = app
        for file in ["a.txt", "b.txt", "c.txt"] { try click(file, in: controller) }
        let model = try model(controller)
        controller.diffs.onToggleStaged(try #require(model.subject))
        try await wait { model.subject?.staged == true && model.diff?.added == 1 }
        #expect(controller.gitModel.shown()?.staged == true && controller.history.moves.count == 3)
        // Its other change is no other place.
        try click("c.txt", staged: true, in: controller)
        #expect(controller.history.moves.count == 3)

        try #require(await git(["commit", "--quiet", "-m", "b", "b.txt"], in: repo.path) != nil)
        try await wait { controller.gitModel.status?.files.count == 2 }
        controller.goBack()
        #expect(title(controller) == "a.txt")
        controller.goForward()
        // Opened again by the history, it is the change it has now.
        #expect(title(controller) == "c.txt" && model.subject?.staged == true)
    }

    @Test func aDiffOutlivesItsAgentAndGoesWithItsPane() async throws {
        let repo = try await repository()
        defer { try? FileManager.default.removeItem(at: repo) }
        let (app, controller, panes) = try await open(repo, tabs: 2, agents: true)
        defer { controller.window?.close() }
        try click("a.txt", in: controller)
        try send("SessionEnd", to: panes[1], in: app.agents)
        controller.showAgentStatus()
        #expect(controller.agentsModel.detailed == nil && title(controller) == "a.txt")
        let target = Window(app: app)
        target.newTab(directory: "/tmp")
        defer { target.window?.close() }
        let (tab, moved, pages, _) = try #require(controller.detach(controller.layout.allTabs[1].id))
        #expect(controller.diffs.count == 0 && !controller.isViewing)
        target.adopt(tab, panes: moved, pages: pages)
        #expect(try title(target) == "a.txt" && model(target).subject?.file.path == "a.txt")
        target.showTab(at: 0)
        _ = target.detach(tab.id)
        #expect(target.diffs.count == 0 && !target.isViewing)
    }

    /// The second pane of a split has the diff of its tab, and a diff out of
    /// sight is read again once it is seen.
    @Test func theDiffIsTheTabsAndIsReadAgainWhenSeen() async throws {
        let repo = try await repository()
        defer { try? FileManager.default.removeItem(at: repo) }
        let (app, controller, panes) = try await open(repo)
        defer { controller.window?.close() }
        _ = app
        try click("a.txt", in: controller)
        controller.split(.horizontal)
        #expect(title(controller) == "a.txt")
        let model = try model(controller)
        try await wait { model.diff?.added == 1 }
        controller.newTab(directory: "/tmp")
        #expect(!controller.isViewing)
        try await Task.sleep(for: .milliseconds(200))
        try Data("one\ntwo\nthree\n".utf8).write(to: repo.appendingPathComponent("a.txt"))
        controller.goBack()
        #expect(controller.isViewing)
        try await wait { model.diff?.added == 2 }
    }

    /// The buttons in the window's strips and elsewhere, by name.
    private func buttons(_ controller: Window) -> Set<String> {
        func all(_ view: NSView) -> [NSView] { view.isHidden ? [] : [view] + view.subviews.flatMap(all) }
        return Set(all(controller.window!.contentView!).filter { $0.accessibilityRole() == .button }.compactMap { $0.accessibilityLabel() })
    }

    /// Whether the Macros panel itself is on screen.
    private func seesMacros(_ controller: Window) -> Bool {
        (controller.keyboardPanels[Window.macrosPanel] as? NSView)?.superview != nil
    }

    /// What is under the viewer is there again once it is closed.
    @Test func theViewerCoversAPanelAndHasNoButton() async throws {
        let repo = try await repository()
        defer { try? FileManager.default.removeItem(at: repo) }
        let (app, controller, _) = try await open(repo)
        defer { controller.window?.close() }
        _ = app
        controller.movePanel(Window.macrosPanel, to: Window.viewerPlace, at: 0)
        controller.togglePanel(Window.macrosPanel)
        let docks = controller.layout.docks
        let center = controller.activePane?.view.frame.width
        let names = buttons(controller)
        #expect(seesMacros(controller) && names.contains("Macros"))
        try click("a.txt", in: controller)
        #expect(controller.isViewing && controller.layout.docks == docks)
        #expect(!seesMacros(controller) && buttons(controller) == names && !names.contains("Viewer"))
        #expect(controller.activePane?.view.frame.width == center)
        controller.viewer.close()
        #expect(!controller.isViewing && controller.layout.docks == docks && seesMacros(controller))
        // The button of what is under it closes it, which undoes the click on the file.
        controller.goForward()
        controller.togglePanel(Window.macrosPanel, byClick: true)
        #expect(!controller.isViewing && controller.layout.isShowing(Window.macrosPanel))
        controller.goForward()
        #expect(controller.isViewing && controller.layout.isShowing(Window.macrosPanel))
        // As does that of another panel there, which shows instead.
        controller.togglePanel(Window.agentDetailPanel, byClick: true)
        #expect(!controller.isViewing && controller.layout.isShowing(Window.agentDetailPanel))
        controller.goForward()
        #expect(controller.isViewing && controller.layout.isShowing(Window.macrosPanel))
        // A panel elsewhere leaves it alone.
        controller.togglePanel(Window.connectionsPanel, byClick: true)
        #expect(controller.isViewing)
    }

    @Test func withNothingUnderItTheDockIsThereOnlyForTheViewer() async throws {
        let repo = try await repository()
        defer { try? FileManager.default.removeItem(at: repo) }
        let (app, controller, _) = try await open(repo)
        defer { controller.window?.close() }
        _ = app
        let width = try #require(controller.activePane?.view.frame.width)
        try click("a.txt", in: controller)
        #expect(try #require(controller.activePane?.view.frame.width) < width)
        controller.viewer.close()
        #expect(controller.activePane?.view.frame.width == width)
    }

    @Test func theViewerStaysWhileADockIsResized() async throws {
        let repo = try await repository()
        defer { try? FileManager.default.removeItem(at: repo) }
        let (app, controller, _) = try await open(repo)
        defer { controller.window?.close() }
        _ = app
        func find(_ view: NSView) -> DockAreaView? { (view as? DockAreaView) ?? view.subviews.lazy.compactMap(find).first }
        let area = try #require(controller.window?.contentView.flatMap(find))
        // Room to widen the right dock.
        controller.hidePanel(Window.workspacesPanel)
        try click("a.txt", in: controller)
        let width = try #require(controller.activePane?.view.frame.width)
        area.onResize?(.right, 360)
        #expect(controller.activePane?.view.frame.width == width - 40)
        area.onResizeShare?(.right, 0.4)
        #expect(controller.activePane?.view.frame.width == width - 40)
    }

    /// Whichever pane of the tab is active, and whatever runs or ends in them.
    @Test func aDiffStaysWithItsTabWhenAgentsAndPanesComeAndGo() async throws {
        let repo = try await repository()
        defer { try? FileManager.default.removeItem(at: repo) }
        let (app, controller, panes) = try await open(repo)
        defer { controller.window?.close() }
        try click("a.txt", in: controller)
        controller.split(.horizontal)
        let second = try #require(controller.activePaneName)
        (controller.activePane as? TerminalPane)?.onPromptStarted = {}
        for pane in [second, panes[0]] {
            try send("SessionStart", to: pane, in: app.agents)
            controller.showAgentStatus()
            #expect(title(controller) == "a.txt" && controller.isViewing)
        }
        for pane in panes {
            #expect(controller.reveal(pane: pane))
            #expect(title(controller) == "a.txt")
        }
        for pane in [second, panes[0]] {
            try send("SessionEnd", to: pane, in: app.agents)
            controller.showAgentStatus()
            #expect(title(controller) == "a.txt")
        }
        #expect(controller.reveal(pane: panes[0]))
        controller.closePanes([controller.layout.panes[0]])
        #expect(controller.layout.panes.map(\.rawValue.uuidString) == [second])
        #expect(title(controller) == "a.txt" && controller.isViewing)
        controller.goBack()
        #expect(title(controller) == nil)
    }

    @Test func aTurnFoundInAnotherTabLeavesThatTabsDiff() async throws {
        let repo = try await repository()
        defer { try? FileManager.default.removeItem(at: repo) }
        let (app, controller, panes) = try await open(repo, tabs: 2, agents: true)
        defer { controller.window?.close() }
        _ = app
        try click("a.txt", in: controller)
        controller.selectTab(offset: -1)
        let moves = controller.history.moves.count
        controller.show(FoundTurn(pane: panes[1], turn: 1, query: SearchQuery("word")))
        #expect(controller.layout.isShowing(Window.agentDetailPanel) && !controller.isViewing)
        #expect(controller.history.moves.count == moves)
        controller.selectTab(offset: 1)
        #expect(title(controller) == "a.txt")
    }

    /// A panel moved under the viewer while on show, or gone back to there, is seen.
    @Test func aPanelGoneToIsNotLeftUnderTheViewer() async throws {
        let repo = try await repository()
        defer { try? FileManager.default.removeItem(at: repo) }
        let (app, controller, _) = try await open(repo)
        defer { controller.window?.close() }
        _ = app
        let tree = controller.connectionsModel
        for id in ["one", "two"] {
            app.connections.save(SavedConnection(id: id, name: id, driver: "none", values: [:]))
        }
        controller.togglePanel(Window.connectionsPanel)
        try click("a.txt", in: controller)
        controller.movePanel(Window.connectionsPanel, to: Window.viewerPlace, at: 0)
        #expect(!controller.isViewing && controller.layout.isShowing(Window.connectionsPanel))
        controller.movePanel(Window.connectionsPanel, to: DockPlace(.left), at: 0)
        // Rows gone to while the diff is open, and the panel moved while hidden.
        try click("a.txt", in: controller)
        ["one", "two"].forEach(tree.visit)
        controller.hidePanel(Window.connectionsPanel)
        controller.movePanel(Window.connectionsPanel, to: Window.viewerPlace, at: 0)
        #expect(controller.isViewing)
        controller.goBack()
        #expect(tree.selected == "one" && controller.layout.isShowing(Window.connectionsPanel) && !controller.isViewing)
        // The diff is not lost for it.
        controller.goBack()
        #expect(title(controller) == "a.txt")
        controller.goForward()
        controller.goForward()
        #expect(tree.selected == "two" && !controller.isViewing)
    }

    /// A file with both changes comes back on the one that was read.
    @Test func backShowsTheChangeThatWasRead() async throws {
        let repo = try await repository()
        defer { try? FileManager.default.removeItem(at: repo) }
        let (app, controller, _) = try await open(repo, tabs: 2)
        try #require(await git(["add", "a.txt"], in: repo.path) != nil)
        try Data("one\ntwo\nthree\nfour\n".utf8).write(to: repo.appendingPathComponent("a.txt"))
        try await wait {
            controller.gitModel.status?.files.first { $0.path == "a.txt" }.map { $0.staged != nil && $0.unstaged != nil } == true
        }
        try click("a.txt", in: controller)
        try click("a.txt", staged: true, in: controller)
        try click("b.txt", in: controller)
        controller.goBack()
        #expect(try title(controller) == "a.txt" && model(controller).subject?.staged == true)
        // Forward opens the page of the first click on it.
        controller.goBack()
        #expect(title(controller) == nil)
        controller.goForward()
        #expect(try model(controller).subject?.staged == true)
        // A click still says which.
        try click("a.txt", in: controller)
        #expect(try model(controller).subject?.staged == false)
        try click("a.txt", staged: true, in: controller)
        let target = Window(app: app)
        target.newTab(directory: "/tmp")
        defer { [controller, target].forEach { $0.window?.close() } }
        let (tab, moved, pages, _) = try #require(controller.detach(controller.layout.allTabs[1].id))
        target.adopt(tab, panes: moved, pages: pages)
        #expect(try title(target) == "a.txt" && model(target).subject?.staged == true)
    }

    @Test func savedDocksWithTheOldDiffPanelOpen() {
        let app = AppDelegate(connections: ConnectionStore(fileURL: nil), panels: PanelStore())
        var right = Dock(length: 320)
        right[.upper] = DockGroup(panels: ["diff"], selectedPanel: "diff", isVisible: true)
        let controller = Window(app: app, docks: [.right: right])
        defer { controller.window?.close() }
        #expect(controller.layout.docks.values.allSatisfy { !$0.panels.contains("diff") })
    }
}
