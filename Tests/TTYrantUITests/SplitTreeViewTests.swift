import AppKit
import Testing
@testable import TTYrantKit
@testable import TTYrantUI
@testable import SwiftTermEngine

@MainActor @Suite struct SplitTreeClosingTests {
    @Test func aPaneLeftAloneTakesTheWholeTab() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 400), styleMask: [.borderless], backing: .buffered,
            defer: false)
        let tree = SplitTreeView(frame: NSRect(x: 0, y: 0, width: 800, height: 400))
        window.contentView?.addSubview(tree)
        let first = PaneID(), second = PaneID()
        let views = [first: PaddedView(), second: PaddedView()]
        for view in views.values { view.content = NSView() }

        tree.render(.split(axis: .horizontal, ratio: 0.5, first: .pane(first), second: .pane(second))) { views[$0] }
        #expect(abs(views[first]!.frame.width - 400) < 2)

        // The second pane closes.
        tree.render(.pane(first)) { views[$0] }
        tree.layoutSubtreeIfNeeded()
        #expect(views[first]!.frame == tree.bounds)
        #expect(views[first]!.content?.frame == tree.bounds.insetBy(dx: PaddedView.padding, dy: PaddedView.padding))
        #expect(views[second]!.superview == nil)

        // And the window is resized afterwards.
        tree.setFrameSize(NSSize(width: 600, height: 300))
        tree.layoutSubtreeIfNeeded()
        #expect(views[first]!.frame.size == NSSize(width: 600, height: 300))
    }

    /// Terminals, as their scrollers have constraints, which plain views do
    /// not: in split views nested deep enough, those can move the dividers.
    @Test(arguments: [[1], [0], [4], [1, 2], [2, 1, 3], [3, 0, 4, 1]])
    func thePanesThatStayAreNotTakenOutOfTheWindow(_ order: [Int]) throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 901, height: 601), styleMask: [.borderless], backing: .buffered,
            defer: false)
        let ids = (0..<5).map { _ in PaneID() }, added = PaneID()
        func pane(_ place: Int) -> SplitNode { .pane(ids[place]) }
        func split(_ axis: SplitAxis, _ ratio: Double, _ first: SplitNode, _ second: SplitNode) -> SplitNode {
            .split(axis: axis, ratio: ratio, first: first, second: second)
        }
        func row(_ axis: SplitAxis) -> SplitNode {
            split(.horizontal, 0.5, pane(0), split(axis, 0.5, pane(1), split(.horizontal, 0.5, pane(2), split(axis, 0.5, pane(3), pane(4)))))
        }
        let grid = split(
            .horizontal, 0.25, split(.vertical, 0.25, pane(0), pane(1)),
            split(.vertical, 0.75, pane(2), split(.horizontal, 0.5, pane(3), pane(4))))
        for start in [row(.horizontal), row(.vertical), grid] {
            let shown = Drawn(ids + [added], in: window)
            var reported: [[Int]] = []
            shown.tree.onRatioChange = { path, _ in reported.append(path) }
            var node = start
            shown.render(node)
            shown.watchers.values.forEach { $0.departures = 0 }

            func check() {
                // As a tree drawn from nothing has them, and after a resize too.
                let fresh = Drawn(node.panes, in: window)
                fresh.render(node)
                #expect(shown.rects(node) == fresh.rects(node))
                for size in [NSSize(width: 601, height: 401), NSSize(width: 901, height: 601)] {
                    shown.tree.setFrameSize(size)
                    fresh.tree.setFrameSize(size)
                    #expect(shown.rects(node) == fresh.rects(node))
                }
                fresh.tree.removeFromSuperview()
            }
            for closed in order {
                node = try #require(node.removing(ids[closed]))
                shown.render(node)
                #expect(shown.views[ids[closed]]?.superview == nil)
                check()
            }
            let last = try #require(node.panes.last)
            let stayed = node.panes
            node = node.splitting(last, along: .horizontal, adding: added)
            shown.render(node)
            check()
            #expect(stayed.allSatisfy { shown.watchers[$0]?.departures == 0 })
            #expect(reported.isEmpty)
            shown.tree.removeFromSuperview()
        }
    }

    /// A tree of terminals, each with a view that counts how often it left the window.
    @MainActor private final class Drawn {
        let tree = SplitTreeView(frame: NSRect(x: 0, y: 0, width: 901, height: 601))
        private(set) var views: [PaneID: PaddedView] = [:]
        private(set) var watchers: [PaneID: StayingView] = [:]
        private var engines: [SwiftTermEngine] = []

        init(_ ids: [PaneID], in window: NSWindow) {
            window.contentView?.addSubview(tree)
            for id in ids {
                let engine = SwiftTermEngine(), view = PaddedView(), watcher = StayingView()
                view.content = engine.view
                view.addSubview(watcher)
                engines.append(engine)
                views[id] = view
                watchers[id] = watcher
            }
        }

        func render(_ node: SplitNode) { tree.render(node) { self.views[$0] } }

        func rects(_ node: SplitNode) -> [NSRect] {
            node.panes.compactMap { views[$0].map { $0.convert($0.bounds, to: tree) } }
        }
    }

    /// The divider that is left names its split as the layout has it now.
    @Test func aDividerDraggedAfterAPaneClosesIsReportedAtItsNewPlace() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 801, height: 401), styleMask: [.borderless], backing: .buffered,
            defer: false)
        let tree = SplitTreeView(frame: NSRect(x: 0, y: 0, width: 801, height: 401))
        window.contentView?.addSubview(tree)
        var reported: [(path: [Int], ratio: Double)] = []
        tree.onRatioChange = { reported.append(($0, $1)) }
        let ids = (0..<3).map { _ in PaneID() }
        let views = Dictionary(uniqueKeysWithValues: ids.map { ($0, NSView()) })
        let inner = SplitNode.split(axis: .vertical, ratio: 0.5, first: .pane(ids[1]), second: .pane(ids[2]))
        tree.render(.split(axis: .horizontal, ratio: 0.5, first: .pane(ids[0]), second: inner)) { views[$0] }
        tree.render(inner) { views[$0] }
        let split = try #require(views[ids[1]]?.superview as? NSSplitView)
        split.setPosition(100, ofDividerAt: 0)
        split.layoutSubtreeIfNeeded()
        let last = try #require(reported.last)
        #expect(last.path == [] && abs(last.ratio - 0.25) < 0.01)
    }

    private final class StayingView: NSView {
        var departures = 0
        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            if newWindow == nil { departures += 1 }
        }
    }
}

@MainActor @Suite struct SplitTreeRestoreTests {
    /// A restored tab is drawn before the window has laid out its center,
    /// so the tree is built at no size and grows afterwards.
    @Test func aTreeDrawnAtNoSizeTakesItsRatiosWhenItGrows() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1400, height: 1000), styleMask: [.borderless],
            backing: .buffered, defer: false)
        let tree = SplitTreeView(frame: .zero)
        window.contentView?.addSubview(tree)
        var reported: [Double] = []
        tree.onRatioChange = { _, ratio in reported.append(ratio) }
        let (grid, views, engines) = Self.grid()
        defer { withExtendedLifetime(engines) {} }

        tree.render(grid) { views[$0] }
        tree.setFrameSize(NSSize(width: 1400, height: 1000))
        tree.layoutSubtreeIfNeeded()

        Self.expectQuarters(grid.panes.map { views[$0]! })
        #expect(reported.allSatisfy { abs($0 - 0.5) < 0.01 }, "reported \(reported)")
    }

    /// The window controller draws a restored tab before it puts the tree
    /// in the window, and a split view out of a window does not keep the
    /// divider it is given.
    @Test func aTreeDrawnOutOfTheWindowTakesItsRatiosInIt() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1400, height: 1000), styleMask: [.borderless],
            backing: .buffered, defer: false)
        let tree = SplitTreeView(frame: NSRect(x: 0, y: 0, width: 1400, height: 1000))
        var reported: [Double] = []
        tree.onRatioChange = { _, ratio in reported.append(ratio) }
        let (grid, views, engines) = Self.grid()

        tree.render(grid) { views[$0] }
        window.contentView?.addSubview(tree)
        tree.layoutSubtreeIfNeeded()

        Self.expectQuarters(grid.panes.map { views[$0]! })
        #expect(reported.allSatisfy { abs($0 - 0.5) < 0.01 }, "reported \(reported)")
        withExtendedLifetime(engines) {}
    }

    /// Four terminals in two columns of two, every ratio a half.
    private static func grid() -> (SplitNode, [PaneID: PaddedView], [SwiftTermEngine]) {
        let ids = (0..<4).map { _ in PaneID() }
        var engines: [SwiftTermEngine] = []
        var views: [PaneID: PaddedView] = [:]
        for id in ids {
            let engine = SwiftTermEngine()
            engines.append(engine)
            let view = PaddedView()
            view.content = engine.view
            views[id] = view
        }
        let column = { (top: PaneID, bottom: PaneID) in
            SplitNode.split(axis: .vertical, ratio: 0.5, first: .pane(top), second: .pane(bottom))
        }
        let grid = SplitNode.split(
            axis: .horizontal, ratio: 0.5, first: column(ids[0], ids[1]), second: column(ids[2], ids[3]))
        return (grid, views, engines)
    }

    private static func expectQuarters(_ panes: [NSView]) {
        for pane in panes {
            let size = pane.frame.size
            #expect(abs(size.width - 700) < 2 && abs(size.height - 500) < 2, "pane is \(size)")
        }
    }
}
