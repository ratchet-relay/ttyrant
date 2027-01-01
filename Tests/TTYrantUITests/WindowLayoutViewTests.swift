import AppKit
import SwiftUI
import Testing
import TTYrantKit
@testable import TTYrantUI

@MainActor
@Suite struct SplitTreeViewTests {
    @Test func aSplitIsDrawnAtItsRatio() {
        let a = PaneID(), b = PaneID()
        let views = [a: NSView(), b: NSView()]
        let tree = SplitTreeView(frame: NSRect(x: 0, y: 0, width: 1001, height: 600))
        tree.render(.split(axis: .horizontal, ratio: 0.3, first: .pane(a), second: .pane(b))) { views[$0] }

        #expect(abs(views[a]!.frame.width - 300) <= 1, "first pane \(views[a]!.frame)")
        #expect(abs(views[b]!.frame.width - 700) <= 1, "second pane \(views[b]!.frame)")
        #expect(views[a]!.frame.height == 600)
    }

    @Test func aPaneLeftAloneFillsTheTab() {
        let a = PaneID(), b = PaneID(), c = PaneID()
        let views = [a: NSView(), b: NSView(), c: NSView()]
        let tree = SplitTreeView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        var tab = Tab(pane: a)
        tab.splitActivePane(along: .horizontal, adding: b)
        tab.splitActivePane(along: .vertical, adding: c)
        tree.render(tab.root) { views[$0] }
        #expect(abs(views[c]!.frame.height - 300) <= 1, "third pane \(views[c]!.frame)")

        tab.close(c)
        tab.close(b)
        tree.render(tab.root) { views[$0] }
        #expect(views[a]!.superview === tree)
        #expect(views[a]!.frame == tree.bounds, "survivor \(views[a]!.frame)")
        #expect(views[b]!.superview == nil)
    }
}

@MainActor
@Suite struct TerminalWindowControllerTests {
    private let app = AppDelegate()

    /// A window with the docks closed, unless a left one is handed over.
    private func makeWindow(leftDock: Dock = Dock()) -> TerminalWindowController {
        let controller = TerminalWindowController(app: app, docks: [.left: leftDock])
        // A shell still running its startup files counts as busy.
        controller.confirm = { _, _, _ in true }
        controller.newTab(directory: nil)
        return controller
    }

    private func close(_ controllers: TerminalWindowController...) {
        controllers.forEach { $0.window?.close() }
    }

    @Test func closingATabReturnsToTheLastOneShownWhenSetTo() throws {
        let controller = makeWindow()
        defer { close(controller) }
        for _ in 0..<4 { controller.newTab(directory: nil) }
        let tabs = controller.layout.tabs.map(\.id)
        let bar = controller.tabBar
        var appearance = Appearance()
        for (isOn, expected) in [(false, tabs[4]), (true, tabs[1])] {
            appearance.closingReturnsToLastTab = isOn
            controller.apply(appearance)
            controller.tabBar(bar, select: tabs[1])
            controller.tabBar(bar, select: tabs[3])
            var copy = controller.layout
            copy.remove(tabs[3], toLastUsed: isOn)
            #expect(copy.selectedTab == expected)
            if isOn { controller.closeActivePane() }
        }
        #expect(controller.layout.selectedTab == tabs[1])

        // Reopening a tab selects its workspace's own on the way: that one was not used.
        let home = controller.layout.selectedWorkspace
        controller.newWorkspace(directory: nil)
        let away = try #require(controller.layout.selectedTab)
        controller.tabBar(bar, select: tabs[1])
        let closed = ClosedTab(tab: Tab(pane: PaneID()), panes: [], workspace: home, index: 0, transcripts: [:])
        controller.tabBar(bar, select: away)
        controller.reopen(closed)
        #expect(controller.layout.selectedTab == closed.tab.id)
        controller.closeActivePane()
        #expect(controller.layout.selectedTab == away)
    }

    /// Claude may work in another working tree than the shell it was
    /// started from: git follows Claude there, and the shell elsewhere.
    @Test func gitFollowsThePanesAgentIntoItsRepository() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("ttyrant-follow-\(UUID().uuidString)").resolvingSymlinksInPath()
        let tree = base.appendingPathComponent("repo-b7/src")
        let plain = base.appendingPathComponent("plain")
        try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
        // A linked worktree's .git is a file.
        try "gitdir: elsewhere\n".write(to: base.appendingPathComponent("repo-b7/.git"), atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: base) }
        #expect(TerminalWindowController.isInRepository(tree.path))
        #expect(!TerminalWindowController.isInRepository(plain.path))

        let controller = makeWindow()
        defer { close(controller) }
        controller.newTab(directory: base.path, startupCommand: sleepsForGood)
        let pane = try #require(controller.layout.selected?.activePane)
        #expect(await waitUntil { (controller.activePane as? TerminalPane)?.busyWith == "sleep" })
        let shell = controller.workingDirectory(of: pane)
        func claude(in directory: URL) throws {
            let json = #"{"hook_event_name":"UserPromptSubmit","cwd":"\#(directory.path)"}"#
            app.agents.apply(try #require(AgentEvent(message: Data("\(pane.rawValue.uuidString)\n\(json)".utf8))))
        }
        try claude(in: tree)
        #expect(controller.workingDirectory(of: pane) == tree.path)
        try claude(in: plain)
        #expect(controller.workingDirectory(of: pane) == shell)
    }

    /// Claude often works in a linked worktree by its path and stays in the
    /// main one: the Git panel follows the work from tab to tab.
    @Test func theGitPanelFollowsAnAgentThatWorksInAWorktreeByPath() async throws {
        let base = try realTemporaryDirectory().appendingPathComponent("ttyrant-by-path-\(UUID().uuidString)")
        let repo = base.appendingPathComponent("repo").path
        let linked = base.appendingPathComponent("repo-b7").path
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try #require(await git(["init", "--quiet", "--initial-branch=trunk"], in: repo) != nil)
        try #require(
            await git(
                ["-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false",
                 "commit", "--quiet", "--allow-empty", "-m", "First"], in: repo) != nil)
        try #require(await git(["worktree", "add", "--quiet", "-b", "side", linked], in: repo) != nil)

        let controller = makeWindow()
        defer { close(controller) }
        func startAgent() async throws -> PaneID {
            controller.newTab(directory: repo, startupCommand: sleepsForGood)
            let pane = try #require(controller.activePane as? TerminalPane)
            #expect(await waitUntil { pane.busyWith == "sleep" })
            let id = try #require(controller.layout.selected?.activePane)
            try hook(#""hook_event_name":"SessionStart""#, pane: id)
            return id
        }
        func hook(_ fields: String, pane: PaneID) throws {
            let name = pane.rawValue.uuidString
            let json = #"{\#(fields),"session_id":"\#(name)","cwd":"\#(repo)"}"#
            app.agents.apply(try #require(AgentEvent(message: Data("\(name)\n\(json)".utf8))))
            controller.showAgentStatus()
        }
        let first = try await startAgent()
        try hook(
            #""hook_event_name":"PreToolUse","tool_name":"Write","tool_input":{"file_path":"\#(linked)/a.txt"}"#,
            pane: first)
        #expect(await waitUntil { controller.workingDirectory(of: first) == linked })
        controller.showAgentStatus()
        #expect(await waitUntil { controller.gitModel.status?.branch == "side" })
        #expect(controller.statusBar.shownBranch == "side")
        #expect(controller.gitModel.paneCounts[linked] == 1)
        // It is not in the tree, so it does not keep the tree from being removed.
        #expect(controller.programDirectory(of: first) == repo)

        // Another tab's agent is in the main one, and coming back shows the first's again.
        _ = try await startAgent()
        #expect(await waitUntil { controller.gitModel.status?.branch == "trunk" })
        controller.selectTab(offset: -1)
        #expect(await waitUntil { controller.gitModel.status?.branch == "side" })

        // With the tree gone, the work is where Claude is. Nobody tells the
        // window: the Git panel finds out by itself.
        try #require(await git(["worktree", "remove", "--force", linked], in: repo) != nil)
        #expect(await waitUntil { controller.gitModel.status?.branch == "trunk" })
        #expect(controller.workingDirectory(of: first) == repo)
        #expect(controller.statusBar.shownPath == PathDisplay.abbreviated(repo, home: NSHomeDirectory()))
    }

    /// A working tree is not removed from under a pane, whichever window the
    /// pane is in and whatever repository that window shows.
    @Test func aPaneInAnotherWindowKeepsItsWorktree() async throws {
        let base = try realTemporaryDirectory().appendingPathComponent("ttyrant-in-use-\(UUID().uuidString)")
        let repo = base.appendingPathComponent("repo").path
        let linked = base.appendingPathComponent("repo-b7").path
        // A working tree inside the linked one is not the linked one.
        let inner = linked + "/trees/inner"
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try #require(await git(["init", "--quiet", "--initial-branch=trunk"], in: repo) != nil)
        try #require(
            await git(
                ["-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false",
                 "commit", "--quiet", "--allow-empty", "-m", "First"], in: repo) != nil)
        try #require(await git(["worktree", "add", "--quiet", "-b", "side", linked], in: repo) != nil)
        try #require(await git(["worktree", "add", "--quiet", "-b", "inner", inner], in: repo) != nil)

        // Only a window the app opened is one of its others.
        app.perform(.newWindow)
        let controller = makeWindow()
        let other = try #require(app.allWindows(first: controller).last)
        defer { close(controller, other) }
        try #require(other !== controller)
        controller.newTab(directory: repo)
        #expect(await waitUntil { controller.gitModel.status?.worktrees.count == 3 })
        #expect(controller.programs(inWorktree: linked) == (0, 0))

        other.newTab(directory: linked)
        #expect(await waitUntil { controller.programs(inWorktree: linked) == (0, 1) })
        #expect(controller.gitModel.paneCounts[linked] == nil)
        other.newTab(directory: inner)
        #expect(await waitUntil { controller.programs(inWorktree: inner) == (0, 1) })
        // The other window shows no repository now, and still counts by this one's.
        other.newTab(directory: base.path)
        #expect(await waitUntil { other.gitModel.status == nil })
        #expect(controller.programs(inWorktree: linked) == (0, 1))

        controller.newTab(directory: linked)
        #expect(await waitUntil { controller.programs(inWorktree: linked) == (1, 1) })
    }

    /// The folder and the branch in the status bar are of the same place: the
    /// agent's while it runs, the shell's before and after.
    @Test func theStatusBarShowsTheFolderAndBranchOfOnePlace() async throws {
        let base = try realTemporaryDirectory().appendingPathComponent("ttyrant-place-\(UUID().uuidString)")
        let repo = base.appendingPathComponent("repo").path
        // As Claude makes them: a working tree inside the main one.
        let inner = repo + "/.claude/worktrees/inner"
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try #require(await git(["init", "--quiet", "--initial-branch=trunk"], in: repo) != nil)
        try #require(
            await git(
                ["-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false",
                 "commit", "--quiet", "--allow-empty", "-m", "First"], in: repo) != nil)
        try #require(await git(["worktree", "add", "--quiet", "-b", "side", inner], in: repo) != nil)

        let controller = makeWindow()
        defer { close(controller) }
        // Its shell starts in the repository, and reports that at its first
        // prompt. The agent is one that a subshell started somewhere else.
        // With `exec` the job is named `sleep` in every shell: bash keeps the subshell in front.
        controller.newTab(directory: repo, startupCommand: "(cd '\(inner)' && exec \(sleepsForGood))")
        let bar = controller.statusBar
        let pane = try #require(controller.activePane as? TerminalPane)
        let name = try #require(controller.activePaneName)
        func shown(_ path: String) -> String { PathDisplay.abbreviated(path, home: NSHomeDirectory()) }
        func hook(_ event: String, in directory: String) throws {
            let json = #"{"hook_event_name":"\#(event)","cwd":"\#(directory)"}"#
            app.agents.apply(try #require(AgentEvent(message: Data("\(name)\n\(json)".utf8))))
            controller.showAgentStatus()
        }
        func shell(in directory: String) {
            pane.terminalEngine(pane.engine, didChangeDirectory: directory)
        }

        #expect(await waitUntil { bar.shownPath == shown(repo) })
        #expect(await waitUntil { bar.shownBranch == "trunk" })

        #expect(await waitUntil { pane.busyWith == "sleep" })
        // The agent starts elsewhere: the old branch goes at once, before git answers.
        try hook("SessionStart", in: inner)
        #expect(bar.shownPath == shown(inner))
        #expect(bar.shownBranch == nil)
        // The Git panel stays as it is meanwhile, with what is typed in it.
        #expect(controller.gitModel.status?.branch == "trunk")
        #expect(await waitUntil { bar.shownBranch == "side" })

        // It changes folder, and the shell's own report does not take the bar back.
        try hook("UserPromptSubmit", in: repo)
        #expect(bar.shownPath == shown(repo))
        #expect(bar.shownBranch == "trunk")
        try hook("UserPromptSubmit", in: inner)
        shell(in: repo)
        #expect(bar.shownPath == shown(inner))
        #expect(bar.shownBranch == "side")

        try hook("SessionEnd", in: inner)
        #expect(bar.shownPath == shown(repo))
        #expect(bar.shownBranch == "trunk")

        // One in the background does not take the bar from the shell in use.
        pane.send(text: "\u{3}")
        #expect(await waitUntil { !pane.hasForegroundJob })
        try hook("PreToolUse", in: inner)
        #expect(bar.shownPath == shown(repo))
        #expect(bar.shownBranch == "trunk")
    }

    /// A shortcut's command runs in the folder the status bar names, the
    /// agent's, while a plain split starts where the shell is.
    @Test(arguments: ShellCommand.Place.allCases)
    func aShortcutsCommandRunsInTheFolderOnShow(place: ShellCommand.Place) async throws {
        let base = try realTemporaryDirectory().appendingPathComponent("ttyrant-shortcut-\(UUID().uuidString)")
        let shell = base.appendingPathComponent("shell").path, tree = base.appendingPathComponent("tree").path
        for path in [shell, tree + "/.git"] {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: base) }
        let controller = makeWindow()
        defer { close(controller) }
        controller.newTab(directory: shell, startupCommand: sleepsForGood)
        let pane = try #require(controller.activePane as? TerminalPane)
        let name = try #require(controller.activePaneName)
        #expect(await waitUntil { pane.busyWith == "sleep" })
        let json = #"{"hook_event_name":"UserPromptSubmit","cwd":"\#(tree)"}"#
        app.agents.apply(try #require(AgentEvent(message: Data("\(name)\n\(json)".utf8))))
        #expect(controller.activeWorkingDirectory == tree)

        let result = base.appendingPathComponent("result")
        app.run(ShellCommand("pwd -P > '\(result.path)'", in: place), in: controller)
        #expect(await waitUntil { (try? String(contentsOf: result, encoding: .utf8)) == tree + "\n" })
    }

    @Test func switchingTabsShowsTheOtherTabAndLeavesPanesRunning() throws {
        let controller = makeWindow()
        let first = try #require(controller.activePane)
        controller.newTab(directory: nil)
        let second = try #require(controller.activePane)
        #expect(first !== second)
        #expect(second.view.window === controller.window)
        #expect(first.view.window == nil)

        controller.selectTab(offset: -1)
        #expect(controller.activePane === first)
        #expect(first.view.window === controller.window)
        #expect(second.view.window == nil)
        #expect(controller.layout.tabs.count == 2)
        close(controller)
    }

    @Test func aTabIsShownByItsPlaceAndTheLastOneByItsOwnAction() throws {
        let controller = makeWindow()
        defer { close(controller) }
        controller.newTab(directory: nil)
        controller.newTab(directory: nil)
        let tabs = controller.layout.tabs.map(\.id)

        controller.showTab(at: 1)
        #expect(controller.layout.selectedTab == tabs[1])
        #expect(controller.activePane?.view.window === controller.window)
        controller.showTab(at: 7)
        #expect(controller.layout.selectedTab == tabs[1])
        controller.showLastTab()
        #expect(controller.layout.selectedTab == tabs[2])
    }

    /// The center can change size while the tab with the bar is out of view, or as it comes back.
    @Test(arguments: [true, false]) func theBroadcastBarStaysAsWideAsThePanesOverIt(aDiffCloses: Bool) throws {
        let controller = makeWindow()
        defer { close(controller) }
        controller.split(.horizontal)
        let tree = try #require(controller.activePane?.view.enclosing(SplitTreeView.self))
        let center = try #require(tree.superview)
        controller.toggleBroadcastBar()
        let bar = try #require(center.subviews.first { $0 is BroadcastBar })
        func expectFilled(_ when: String) {
            let size = center.bounds.size
            #expect(bar.frame == NSRect(x: 0, y: 0, width: size.width, height: BroadcastBar.height), "\(when)")
            #expect(
                tree.frame == NSRect(
                    x: 0, y: BroadcastBar.height, width: size.width, height: size.height - BroadcastBar.height), "\(when)")
        }
        expectFilled("opened")

        controller.newTab(directory: nil)
        let width = center.bounds.width
        if aDiffCloses {
            // The page is the other tab's: it closes as this one comes back.
            let page = PanelPage(id: "page", title: { "Page" }) { EmptyView() } buttons: { EmptyView() } content: { EmptyView() }
            controller.viewer.show(page, over: try #require(controller.viewer.subject()))
        } else {
            controller.window?.setContentSize(NSSize(width: 1300, height: 700))
            controller.window?.contentView?.layoutSubtreeIfNeeded()
        }
        #expect(center.bounds.width != width)
        controller.selectTab(offset: -1)
        expectFilled("back")

        controller.togglePanel(TerminalWindowController.workspacesPanel)
        expectFilled("a panel toggled")
        controller.window?.setContentSize(NSSize(width: 1100, height: 650))
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        expectFilled("resized")
    }

    @Test func splittingAndClosingKeepsTheTabFilled() throws {
        let controller = makeWindow()
        let first = try #require(controller.activePane)
        controller.split(.horizontal)
        let second = try #require(controller.activePane)
        #expect(first.view.frame.width > 300 && first.view.frame.width < 600, "first pane \(first.view.frame)")
        #expect(second.view.frame.width > 300 && second.view.frame.width < 600, "second pane \(second.view.frame)")

        controller.closeActivePane()
        #expect(controller.activePane === first)
        #expect(first.view.frame.width == 900 - 2 * DockAreaView.stripWidth, "survivor \(first.view.frame)")
        close(controller)
    }

    @Test func aTabMovesToAnotherWindowWithItsPanes() throws {
        let source = makeWindow()
        source.newTab(directory: nil)
        source.split(.vertical)
        let tab = try #require(source.layout.selected)
        let moving = tab.panes.compactMap { source.pane($0) }
        let target = makeWindow()

        let (detached, panes, _, _) = try #require(source.detach(tab.id))
        target.adopt(detached, panes: panes, at: 0)

        #expect(source.layout.tabs.count == 1)
        #expect(target.layout.tabs.map(\.id) == [tab.id, target.layout.tabs[1].id])
        #expect(target.layout.selectedTab == tab.id)
        #expect(moving.count == 2)
        for pane in moving { #expect(pane.view.window === target.window) }
        close(source, target)
    }

    @Test func aWorkspaceShowsItsOwnTabsAndLeavesTheOthersRunning() throws {
        let controller = makeWindow()
        controller.newTab(directory: nil)
        let first = try #require(controller.activePane)
        let home = controller.layout.selectedWorkspace

        controller.newWorkspace(directory: nil)
        let second = try #require(controller.activePane)
        #expect(controller.layout.workspaces.count == 2)
        #expect(controller.layout.tabs.count == 1)
        #expect(second.view.window === controller.window)
        #expect(first.view.window == nil)
        #expect(controller.activeWork.isEmpty)

        controller.selectWorkspace(home)
        #expect(controller.activePane === first)
        #expect(controller.layout.tabs.count == 2)
        #expect(first.view.window === controller.window)
        #expect(second.view.window == nil)
        #expect(controller.layout.panes.count == 3)
        close(controller)
    }

    @Test func closingAWorkspaceEndsItsPanesAndShowsANeighbor() throws {
        let controller = makeWindow()
        let first = try #require(controller.activePane)
        controller.newWorkspace(directory: nil)
        let second = try #require(controller.layout.selected?.activePane)

        controller.closeSelectedWorkspace()
        #expect(controller.layout.workspaces.count == 1)
        #expect(controller.activePane === first)
        #expect(controller.pane(second) == nil)
        #expect(first.view.window === controller.window)
        close(controller)
    }

    @Test func aWorkspaceGoesWithItsLastTab() throws {
        let controller = makeWindow()
        let first = try #require(controller.activePane)
        controller.newWorkspace(directory: nil)
        let second = try #require(controller.layout.selected?.activePane)

        controller.remove(second)
        #expect(controller.layout.workspaces.count == 1)
        #expect(controller.activePane === first)
        close(controller)
    }

    @Test func closingAsksAboutARunningProgram() async throws {
        let controller = makeWindow()
        controller.newWorkspace(directory: nil)
        controller.newTab(directory: nil, startupCommand: sleepsForGood)
        let pane = try #require(controller.activePane)
        let tab = try #require(controller.layout.selected)
        let window = try #require(controller.window)
        defer { close(controller) }
        await waitUntil { pane.busyWith == "sleep" }
        // If the command is on the screen and the pane still names no program, the fault is the app's.
        try #require(pane.busyWith == "sleep", "On screen: \((pane as? TerminalPane)?.engine.transcript(maxLines: 40) ?? "nothing")")

        var asked: [String] = []
        var details: [String] = []
        controller.confirm = { question, detail, _ in
            asked.append(question)
            details.append(detail)
            return false
        }
        controller.closeActivePane()
        controller.tabBar(controller.tabBar, close: tab.id)
        controller.closeSelectedWorkspace()
        #expect(!controller.windowShouldClose(window))
        let workspace = try #require(controller.layout.workspace(controller.layout.selectedWorkspace))
        #expect(asked == ["Close this pane?", "Close this tab?", "Close \(workspace.title)?", "Close this window?"])
        #expect(details.allSatisfy { $0.contains("sleep") })
        #expect(controller.activePane === pane && controller.layout.workspaces.count == 2)

        controller.confirm = { _, _, _ in true }
        #expect(controller.windowShouldClose(window))
        controller.closeActivePane()
        #expect(controller.pane(tab.activePane) == nil)
    }

    @Test func theStatusBarEndsWhereThePaneAboveItDoes() throws {
        let controller = makeWindow()
        defer { close(controller) }
        let pane = try #require(controller.activePane)
        func paneEnd() -> CGFloat { 900 - pane.view.convert(pane.view.bounds, to: nil).maxX }
        #expect(controller.statusBar.trailingInset == DockAreaView.stripWidth && paneEnd() == DockAreaView.stripWidth)
        // With no panel there, the strip goes and the pane is wider.
        for id in controller.layout.docks[.right].map({ dock in DockSlot.allCases.flatMap { dock[$0].panels } }) ?? [] {
            controller.movePanel(id, to: DockPlace(.left), at: 0)
        }
        #expect(controller.statusBar.trailingInset == DockAreaView.gap && paneEnd() == DockAreaView.gap)
    }

    @Test func theLeftDockTakesItsWidthFromTheCenter() throws {
        var dock = try #require(TerminalWindowController.defaultDocks[.left])
        dock.length = 240
        let controller = makeWindow(leftDock: dock)
        let pane = try #require(controller.activePane)
        let open = 900 - 2 * DockAreaView.stripWidth - 240 - DockAreaView.gap
        #expect(pane.view.frame.width == open, "pane beside the dock \(pane.view.frame)")

        controller.togglePanel(TerminalWindowController.workspacesPanel, byClick: true)
        #expect(controller.layout.docks[.left]?.isVisible == false)
        #expect(pane.view.frame.width == 900 - 2 * DockAreaView.stripWidth, "pane alone \(pane.view.frame)")

        controller.togglePanel(TerminalWindowController.workspacesPanel, byClick: true)
        #expect(pane.view.frame.width == open)
        #expect(controller.layout.docks[.left]?.length == 240)
        close(controller)
    }

    @Test func draggingTheGapBesideTheDockResizesIt() throws {
        var dock = try #require(TerminalWindowController.defaultDocks[.left])
        dock.length = 240
        let controller = makeWindow(leftDock: dock)
        let window = try #require(controller.window)
        let pane = try #require(controller.activePane)
        window.layoutIfNeeded()

        // In the gap between the dock and the panes, off its middle: the
        // edge moves as far as the pointer does, wherever it was grabbed.
        let start = NSPoint(x: DockAreaView.stripWidth + 240 + DockAreaView.gap - 1, y: 300)
        let hit = try #require(window.contentView?.hitTest(start))
        func event(_ type: NSEvent.EventType, x: CGFloat) throws -> NSEvent {
            try #require(
                NSEvent.mouseEvent(
                    with: type, location: NSPoint(x: x, y: 300), modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        hit.mouseDown(with: try event(.leftMouseDown, x: start.x))
        hit.mouseDragged(with: try event(.leftMouseDragged, x: start.x + 60))
        hit.mouseUp(with: try event(.leftMouseUp, x: start.x + 60))

        #expect(controller.layout.docks[.left]?.length == 300, "hit \(hit)")
        #expect(pane.view.frame.width == 900 - 2 * DockAreaView.stripWidth - 300 - DockAreaView.gap, "pane \(pane.view.frame)")
        close(controller)
    }

    /// The session was refused, or Claude is not there: the pane is a shell.
    /// The test never waits, so nothing is typed before the shells are ended.
    @Test func aSessionThatDoesNotComeBackIsNotForgotten() throws {
        let id = "00000000-0000-4000-8000-0000000000aa"
        let session = ClaudeSession(id: id, directory: "/tmp", transcript: "/made/up.jsonl")
        let pane = SavedState.Pane(id: PaneID(), directory: nil, claudeSession: session)
        var layout = WindowLayout()
        layout.insert(Tab(pane: pane.id))
        let first = TerminalWindowController(app: app)
        first.confirm = { _, _, _ in true }
        #expect(first.restore(.init(frame: .init(x: 0, y: 0, width: 900, height: 600), layout: layout, panes: [pane])))
        first.newTab(resuming: session)
        #expect(first.resumingSessions.keys.contains(id))
        first.resumeDeadline = .distantPast

        #expect(first.snapshot(logging: false)?.panes.map(\.claudeSession) == [id, id])
        // The shell is used for something else meanwhile, in another folder.
        let shell = try #require(first.panes[pane.id] as? TerminalPane)
        shell.terminalEngine(shell.engine, didChangeDirectory: "/usr")
        var moved = pane
        moved.shellMoved(to: "/usr")
        #expect(moved.directory == "/usr")
        #expect(first.snapshot(logging: false)?.panes.first == moved)
        // No link leads to a pane that has only a shell.
        #expect(first.resumingSessions.isEmpty)

        // It goes with its tab to another window.
        let second = TerminalWindowController(app: app)
        let (tab, panes, pages, held) = try #require(first.detach(first.layout.allTabs[0].id))
        second.adopt(tab, panes: panes, pages: pages, held: held)
        #expect(second.snapshot(logging: false)?.panes.first == moved)
        close(first, second)
    }

    /// Another pane can have the same session, and would not hear of it while
    /// the file of the closed one is there.
    @Test func aPaneThatClosesLeavesNoSessionFile() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tt-\(UUID().uuidString)")
        let before = TerminalPane.integration
        defer {
            TerminalPane.integration = before
            try? FileManager.default.removeItem(at: root)
        }
        TerminalPane.integration = ShellIntegration(root: root)
        let sessions = root.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        func files() throws -> Set<String> { Set(try FileManager.default.contentsOfDirectory(atPath: sessions.path)) }

        // One pane of a split, a tab, a workspace and the window.
        let controller = makeWindow()
        controller.split(.horizontal)
        controller.newTab(directory: nil)
        controller.newWorkspace(directory: nil)
        controller.newWorkspace(directory: nil)
        let panes = controller.layout.panes
        #expect(panes.count == 5)
        for id in panes {
            try #"{"session_id":"s"}"#.write(
                to: sessions.appendingPathComponent("\(id.rawValue.uuidString).json"), atomically: true, encoding: .utf8)
        }
        func left() throws -> Int {
            #expect(try files() == Set(controller.layout.panes.map { "\($0.rawValue.uuidString).json" }))
            return try files().count
        }
        controller.remove(panes[0])
        #expect(try left() == 4)
        controller.remove(panes[1], remember: true)
        #expect(try left() == 3)
        controller.closeWorkspace(controller.layout.workspaces[1].id)
        #expect(try left() == 2)
        close(controller)
        #expect(try files().isEmpty)
    }

    @Test func aSavedWindowComesBackWithItsLayoutAndDirectories() throws {
        var dock = try #require(TerminalWindowController.defaultDocks[.left])
        dock.length = 312
        let source = makeWindow(leftDock: dock)
        source.split(.horizontal)
        source.newTab(directory: "/tmp")
        source.newWorkspace(directory: "/usr")
        source.renameWorkspace(source.layout.selectedWorkspace, to: "api")
        source.selectWorkspace(offset: -1)
        source.selectTab(offset: -1)
        source.window?.setFrame(NSRect(x: 120, y: 140, width: 1000, height: 700), display: false)
        source.movePanel(TerminalWindowController.gitPanel, to: DockPlace(.bottom), at: 0)
        source.movePanel(TerminalWindowController.agentsPanel, to: DockPlace(.right, .lower), at: 0)

        let saved = try #require(source.snapshot())
        #expect(saved.frame == .init(x: 120, y: 140, width: 1000, height: 700))
        #expect(saved.panes.count == 4)
        #expect(saved.panes.allSatisfy { $0.claudeSession == nil && $0.resumeCommand == nil })
        // What a file would hold.
        let reread = try JSONDecoder().decode(SavedState.Window.self, from: JSONEncoder().encode(saved))

        let copy = TerminalWindowController(app: app)
        #expect(copy.restore(reread))
        // All of the layout but the tabs used before, which are not saved.
        #expect(copy.layout.workspaces == source.layout.workspaces)
        #expect(copy.layout.selectedWorkspace == source.layout.selectedWorkspace)
        #expect(copy.layout.docks == source.layout.docks)
        #expect(copy.layout.docks[.left]?.length == 312)
        #expect(copy.layout.place(of: TerminalWindowController.gitPanel) == DockPlace(.bottom))
        #expect(copy.layout.place(of: TerminalWindowController.agentsPanel) == DockPlace(.right, .lower))
        #expect(copy.layout.workspaces.map(\.title) == ["Workspace 1", "api"])
        #expect(copy.layout.tabs.count == 2)
        let active = try #require(copy.activePane)
        #expect(active.view.window === copy.window)
        #expect(active !== source.activePane)
        // The panes start where the old ones were.
        let directories = Set(copy.layout.panes.compactMap { copy.pane($0)?.currentDirectory })
        #expect(directories.contains { $0.hasSuffix("/tmp") })
        #expect(directories.contains("/usr"))

        // An empty window has nothing to save, and nothing is restored twice.
        #expect(!copy.restore(reread))
        #expect(TerminalWindowController(app: app).snapshot() == nil)
        close(source, copy)
    }

    @Test func aPanelAtTheBottomTakesItsHeightFromTheCenter() throws {
        let controller = makeWindow()
        let pane = try #require(controller.activePane)
        let window = try #require(controller.window)
        window.layoutIfNeeded()
        let full = pane.view.convert(pane.view.bounds, to: nil)

        controller.movePanel(TerminalWindowController.agentsPanel, to: DockPlace(.bottom), at: 0)
        controller.togglePanel(TerminalWindowController.agentsPanel)
        #expect(controller.layout.isShowing(TerminalWindowController.agentsPanel))
        let above = pane.view.convert(pane.view.bounds, to: nil)
        #expect(above.minY == full.minY + 220 + DockAreaView.gap, "pane over the bottom dock \(above)")
        #expect(above.width == full.width)

        controller.togglePanel(TerminalWindowController.agentsPanel)
        #expect(pane.view.convert(pane.view.bounds, to: nil) == full)
        close(controller)
    }

    @Test func bothSlotsOfASideShowAtOnceBesideTheCenter() throws {
        let controller = makeWindow()
        controller.movePanel(TerminalWindowController.gitPanel, to: DockPlace(.left, .lower), at: 0)
        controller.togglePanel(TerminalWindowController.workspacesPanel)
        controller.togglePanel(TerminalWindowController.gitPanel)
        #expect(controller.layout.shownPanels == [
            DockPlace(.left): TerminalWindowController.workspacesPanel,
            DockPlace(.left, .lower): TerminalWindowController.gitPanel,
        ])
        let pane = try #require(controller.activePane)
        // One column for both, as wide as the dock.
        #expect(pane.view.frame.width == 900 - 2 * DockAreaView.stripWidth - 260 - DockAreaView.gap)
        close(controller)
    }

    @Test func draggingAStripButtonToTheOtherStripMovesItsPanel() throws {
        let controller = makeWindow()
        let window = try #require(controller.window)
        window.layoutIfNeeded()
        let content = try #require(window.contentView)
        // The left strip's first button, Workspaces, just under the strip's top.
        let top = content.bounds.height - TabBarView.height - max(0, DockAreaView.gap - TabBarView.stripHeight)
        let start = NSPoint(x: DockAreaView.stripWidth / 2, y: top - 4 - DockAreaView.buttonSize / 2)
        let hit = try #require(content.hitTest(start))
        #expect(hit.accessibilityLabel() == "Workspaces", "the press went to \(hit)")
        func event(_ type: NSEvent.EventType, _ point: NSPoint) throws -> NSEvent {
            try #require(
                NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        // Over the right strip, above its first button.
        let end = NSPoint(x: 900 - DockAreaView.stripWidth / 2, y: top - 2)
        hit.mouseDown(with: try event(.leftMouseDown, start))
        hit.mouseDragged(with: try event(.leftMouseDragged, NSPoint(x: start.x + 20, y: start.y)))
        hit.mouseDragged(with: try event(.leftMouseDragged, end))
        hit.mouseUp(with: try event(.leftMouseUp, end))

        #expect(controller.layout.docks[.right]?.panels.first == TerminalWindowController.workspacesPanel)
        #expect(controller.layout.docks[.left]?.panels.contains(TerminalWindowController.workspacesPanel) == false)
        // A drag is not a click: nothing opened.
        #expect(!controller.layout.isShowing(TerminalWindowController.workspacesPanel))
        close(controller)
    }

    @Test func draggingAStripButtonAlongTheWindowsFootPutsItInTheBottomDock() throws {
        let controller = makeWindow()
        let window = try #require(controller.window)
        window.layoutIfNeeded()
        let content = try #require(window.contentView)
        let top = content.bounds.height - TabBarView.height - max(0, DockAreaView.gap - TabBarView.stripHeight)
        // Git, the left strip's second button.
        let start = NSPoint(
            x: DockAreaView.stripWidth / 2,
            y: top - 4 - DockAreaView.buttonSize - DockAreaView.buttonSpacing - DockAreaView.buttonSize / 2)
        let hit = try #require(content.hitTest(start))
        #expect(hit.accessibilityLabel() == "Git", "the press went to \(hit)")
        func event(_ type: NSEvent.EventType, _ point: NSPoint) throws -> NSEvent {
            try #require(
                NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        // The middle of the window, just above the status bar.
        let end = NSPoint(x: 450, y: StatusBarView.height + 30)
        hit.mouseDown(with: try event(.leftMouseDown, start))
        hit.mouseDragged(with: try event(.leftMouseDragged, NSPoint(x: start.x + 20, y: start.y)))
        hit.mouseDragged(with: try event(.leftMouseDragged, end))
        hit.mouseUp(with: try event(.leftMouseUp, end))

        #expect(controller.layout.place(of: TerminalWindowController.gitPanel) == DockPlace(.bottom))
        close(controller)
    }

    @Test func aPressInTheTitleBarStripReachesTheTab() throws {
        let controller = makeWindow()
        controller.newTab(directory: nil)
        let window = try #require(controller.window)
        window.layoutIfNeeded()

        // The middle of the first tab, where the bar overlaps the title bar.
        // Ask the window's own frame view, so the title bar gets its say.
        let point = NSPoint(x: 78 + 60, y: window.frame.height - TabBarView.height / 2)
        let hit = try #require(window.contentView?.superview?.hitTest(point))
        #expect(hit.isDescendant(of: controller.tabBar) && hit !== controller.tabBar, "the press went to \(hit)")
        close(controller)
    }

    /// A new title lays the title bar out again, which put the window
    /// buttons back where it keeps them, well above the tabs.
    @Test func theWindowButtonsStayLevelWithTheTabsWhenTheTitleChanges() async throws {
        let controller = makeWindow()
        let window = try #require(controller.window)
        window.orderFrontRegardless()
        defer { close(controller) }
        func centers() -> [CGFloat] {
            [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].compactMap { kind in
                guard let button = window.standardWindowButton(kind) else { return nil }
                return window.frame.height - button.convert(button.bounds, to: nil).midY
            }
        }
        let level = Array(repeating: TabBarView.tabCenterFromTop, count: 3)
        // They are moved back once the title bar's layout is done.
        func settled() async -> Bool {
            await waitUntil { centers() == level }
        }
        #expect(await settled(), "on screen: \(centers())")

        for title in ["one", "two", "three"] {
            window.title = title
            window.displayIfNeeded()
            #expect(await settled(), "after the title became \(title): \(centers())")
        }
    }

    /// Moved back only on a later turn of the main queue, the buttons could
    /// be drawn out of place first: they bounced on the way to another tab.
    @Test func theWindowButtonsAreNeverOutOfPlaceWhenAnotherTabIsSelected() throws {
        let controller = makeWindow()
        defer { close(controller) }
        controller.newTab(directory: nil)
        let window = try #require(controller.window)
        let tabs = controller.layout.tabs
        for (tab, title) in zip(tabs, ["one", "two"]) {
            let pane = try #require(controller.panes[tab.activePane] as? TerminalPane)
            pane.terminalEngine(pane.engine, didChangeTitle: title)
        }
        for (tab, title) in [(tabs[0], "one"), (tabs[1], "two"), (tabs[0], "one")] {
            controller.tabBar(controller.tabBar, select: tab.id)
            // Nothing here waits, so the title is the one just given.
            #expect(window.title == title)
            for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                let button = try #require(window.standardWindowButton(kind))
                let center = window.frame.height - button.convert(button.bounds, to: nil).midY
                #expect(center == TabBarView.tabCenterFromTop, "with the title \(title)")
            }
        }
    }
}

@MainActor
@Suite struct StatusBarViewTests {
    @Test func showsTheDirectoryAndOpensItOnAClick() {
        let bar = StatusBarView(frame: NSRect(x: 0, y: 0, width: 600, height: StatusBarView.height))
        #expect(bar.shownPath == nil)

        bar.show(directory: NSHomeDirectory() + "/projects")
        #expect(bar.shownPath == "~/projects")

        var opened = 0
        bar.onOpenDirectory = { opened += 1 }
        bar.layoutSubtreeIfNeeded()
        let button = bar.subviews.compactMap { $0 as? NSButton }.first
        button?.performClick(nil)
        #expect(opened == 1)
        #expect((button?.frame.maxX ?? 0) <= 600)

        bar.show(directory: nil)
        #expect(bar.shownPath == nil)
    }

    @Test func thePathStartsLevelWithTheDockPanelAndTheBranchFollowsIt() {
        let bar = StatusBarView(frame: NSRect(x: 0, y: 0, width: 600, height: StatusBarView.height))
        bar.show(directory: NSHomeDirectory() + "/projects")
        #expect(bar.shownBranch == nil)
        bar.show(branch: "main")
        bar.layoutSubtreeIfNeeded()
        #expect(bar.pathFrame.minX == DockAreaView.stripWidth)
        #expect(bar.shownBranch == "main")
        let branch = bar.subviews.compactMap { $0 as? NSButton }.last
        #expect((branch?.frame.minX ?? 0) > bar.pathFrame.maxX)

        var shown = 0
        bar.onShowGit = { shown += 1 }
        branch?.performClick(nil)
        #expect(shown == 1)

        bar.show(branch: nil)
        #expect(bar.shownBranch == nil)
    }

    @Test func theRightEndStopsAtItsInset() {
        let bar = StatusBarView(frame: NSRect(x: 0, y: 0, width: 600, height: StatusBarView.height))
        bar.show(command: .init(kind: .running, text: "Running · 5s"))
        for inset in [DockAreaView.stripWidth, DockAreaView.gap] {
            bar.trailingInset = inset
            bar.show(agent: nil)
            bar.layoutSubtreeIfNeeded()
            #expect(bar.endFrames.command.maxX == 600 - inset)
            bar.show(agent: "Opus · 12%")
            bar.layoutSubtreeIfNeeded()
            #expect(bar.endFrames.agent.maxX == 600 - inset && bar.endFrames.command.maxX < bar.endFrames.agent.minX)
        }
    }

    @Test func anOpenTransactionKeepsItsRoomInANarrowBar() {
        let bar = StatusBarView(frame: NSRect(x: 0, y: 0, width: 320, height: StatusBarView.height))
        bar.show(query: QueryStatus(place: "warehouse · someone@db.example.com:5432 · PostgreSQL 18.1", isConnected: true))
        bar.layoutSubtreeIfNeeded()
        #expect(bar.queryFrames.place.minX == DockAreaView.stripWidth && bar.queryFrames.place.maxX <= 310)
        bar.show(query: QueryStatus(
            place: "warehouse · someone@db.example.com:5432 · PostgreSQL 18.1", isConnected: true, isInTransaction: true))
        bar.layoutSubtreeIfNeeded()
        let (place, transaction) = bar.queryFrames
        #expect(place.width > 0 && place.maxX < transaction.minX && transaction.maxX <= 310 && transaction.width > 100)
        bar.show(query: nil)
        #expect(bar.shownQuery == nil)
    }

    @Test func aCallOrACommandComesBeforeATransactionOnATab() {
        var item = TabBarItem(id: TabID(), title: "Query")
        #expect(item.dot == nil && item.dotMeaning == nil)
        item.hasTransaction = true
        #expect(item.dot == .warning && item.dotMeaning == "A transaction is open")
        item.command = .failed
        #expect(item.dot == .failure && item.dotMeaning == "A command failed")
        item.attention = .blocked
        #expect(item.dot == .blocked)
    }

    @Test func aLongPathStaysInsideANarrowBar() {
        let bar = StatusBarView(frame: NSRect(x: 0, y: 0, width: 120, height: StatusBarView.height))
        bar.show(directory: "/a/very/long/path/that/does/not/fit/in/a/narrow/window")
        bar.layoutSubtreeIfNeeded()
        let button = bar.subviews.compactMap { $0 as? NSButton }.first
        #expect((button?.frame.maxX ?? 999) <= 110)
    }
}

@MainActor
@Suite struct TabBarOverflowTests {
    private func bar(width: CGFloat, tabs: Int, selected: Int) -> (TabBarView, [TabBarItem]) {
        let bar = TabBarView(frame: NSRect(x: 0, y: 0, width: width, height: TabBarView.height))
        let items = (0..<tabs).map { TabBarItem(id: TabID(), title: "Tab \($0)") }
        bar.update(items: items, selected: items[selected].id)
        return (bar, items)
    }

    @Test func backAndForwardAreBetweenTheWindowsButtonsAndTheTabs() {
        let (bar, _) = bar(width: 900, tabs: 2, selected: 0)
        bar.layoutSubtreeIfNeeded()
        #expect(bar.backButton.frame.minX >= 78)
        #expect(bar.backButton.frame.maxX <= bar.forwardButton.frame.minX)
        #expect(bar.forwardButton.frame.maxX <= TabBarView.leadingInset)
        #expect(!bar.backButton.isEnabled && !bar.forwardButton.isEnabled)
    }

    /// The system gives Control with a bracket as a control character: the
    /// menu has to know the chord all the same.
    @Test(arguments: [("[", "\u{1b}", UInt16(33)), ("]", "\u{1d}", UInt16(30))])
    func aMenuTakesControlCommandBrackets(key: String, typed: String, code: UInt16) throws {
        final class Target: NSObject {
            var count = 0
            @objc func chosen() { count += 1 }
        }
        let chord = try #require(KeyChord("ctrl+cmd+" + key))
        let target = Target()
        let menu = NSMenu()
        let item = NSMenuItem(title: "", action: #selector(Target.chosen), keyEquivalent: chord.menuKeyEquivalent)
        item.keyEquivalentModifierMask = chord.menuModifierMask
        item.target = target
        menu.addItem(item)
        let event = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.control, .command], timestamp: 0, windowNumber: 0,
            context: nil, characters: typed, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code))
        #expect(menu.performKeyEquivalent(with: event))
        #expect(target.count == 1)
    }

    @Test func fewTabsDoNotScroll() {
        let (bar, _) = bar(width: 1200, tabs: 4, selected: 3)
        #expect(!bar.overflows)
        #expect(bar.scrollOffset == 0)
    }

    @Test func manyTabsKeepTheirWidthAndScrollToTheSelectedOne() {
        let (bar, items) = bar(width: 900, tabs: 20, selected: 19)
        #expect(bar.overflows)
        // The last tab is selected, so the row is scrolled to its end.
        #expect(bar.scrollOffset > 0)
        let first = bar.scrollOffset
        bar.update(items: items, selected: items[0].id)
        #expect(bar.scrollOffset == 0)
        bar.update(items: items, selected: items[19].id)
        #expect(bar.scrollOffset == first)
    }

    @Test func revealingScrollsAsLittleAsItCan() {
        // Already in view: nothing moves.
        #expect(TabBarView.offset(revealing: 3, width: 140, visible: 700, current: 280, maximum: 2000) == 280)
        // Past the right edge: just far enough to clear the fade.
        let right = TabBarView.offset(revealing: 10, width: 140, visible: 700, current: 0, maximum: 2000)
        #expect(right == 864, "\(right)")
        // Before the left edge, and never past the ends.
        #expect(TabBarView.offset(revealing: 2, width: 140, visible: 700, current: 1000, maximum: 2000) == 256)
        #expect(TabBarView.offset(revealing: 0, width: 140, visible: 700, current: 500, maximum: 2000) == 0)
        #expect(TabBarView.offset(revealing: 19, width: 140, visible: 700, current: 0, maximum: 2100) == 2100)
    }

    @Test func everyKindHasAnIcon() {
        for kind in [TabBarItem.Kind.terminal, .agent, .query, .review] {
            #expect(!kind.image(size: 14).representations.isEmpty, "\(kind)")
        }
    }
}

extension NSView {
    /// The nearest view of a kind that this one is in.
    fileprivate func enclosing<Kind: NSView>(_ kind: Kind.Type) -> Kind? {
        superview.flatMap { $0 as? Kind ?? $0.enclosing(kind) }
    }
}
