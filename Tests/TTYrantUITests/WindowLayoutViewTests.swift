import AppKit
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

    private func makeWindow() -> TerminalWindowController {
        let controller = TerminalWindowController(app: app)
        controller.newTab(directory: nil)
        return controller
    }

    private func close(_ controllers: TerminalWindowController...) {
        controllers.forEach { $0.window?.close() }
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

    @Test func splittingAndClosingKeepsTheTabFilled() throws {
        let controller = makeWindow()
        let first = try #require(controller.activePane)
        controller.split(.horizontal)
        let second = try #require(controller.activePane)
        #expect(first.view.frame.width > 300 && first.view.frame.width < 600, "first pane \(first.view.frame)")
        #expect(second.view.frame.width > 300 && second.view.frame.width < 600, "second pane \(second.view.frame)")

        controller.closeActivePane()
        #expect(controller.activePane === first)
        #expect(first.view.frame.width == 900, "survivor \(first.view.frame)")
        close(controller)
    }

    @Test func aTabMovesToAnotherWindowWithItsPanes() throws {
        let source = makeWindow()
        source.newTab(directory: nil)
        source.split(.vertical)
        let tab = try #require(source.layout.selected)
        let moving = tab.panes.compactMap { source.pane($0) }
        let target = makeWindow()

        let (detached, panes) = try #require(source.detach(tab.id))
        target.adopt(detached, panes: panes, at: 0)

        #expect(source.layout.tabs.count == 1)
        #expect(target.layout.tabs.map(\.id) == [tab.id, target.layout.tabs[1].id])
        #expect(target.layout.selectedTab == tab.id)
        #expect(moving.count == 2)
        for pane in moving { #expect(pane.view.window === target.window) }
        close(source, target)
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

    @Test func aLongPathStaysInsideANarrowBar() {
        let bar = StatusBarView(frame: NSRect(x: 0, y: 0, width: 120, height: StatusBarView.height))
        bar.show(directory: "/a/very/long/path/that/does/not/fit/in/a/narrow/window")
        bar.layoutSubtreeIfNeeded()
        let button = bar.subviews.compactMap { $0 as? NSButton }.first
        #expect((button?.frame.maxX ?? 999) <= 110)
    }
}
