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

    /// Panes close one after the other in a tree of four, each a different
    /// way, and a pane is added to what is left.
    @Test func thePanesThatStayAreNotTakenOutOfTheWindow() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 801, height: 401), styleMask: [.borderless], backing: .buffered,
            defer: false)
        let tree = SplitTreeView(frame: NSRect(x: 0, y: 0, width: 801, height: 401))
        window.contentView?.addSubview(tree)
        var reported: [[Int]] = []
        tree.onRatioChange = { path, _ in reported.append(path) }
        let ids = (0..<4).map { _ in PaneID() }
        for order in [[0, 1, 2], [3, 2, 1], [1, 2, 0], [0, 2, 3]] {
            let views = Dictionary(uniqueKeysWithValues: ids.map { ($0, StayingView()) })
            var node = SplitNode.split(
                axis: .horizontal, ratio: 0.25,
                first: .split(axis: .vertical, ratio: 0.25, first: .pane(ids[0]), second: .pane(ids[1])),
                second: .split(axis: .vertical, ratio: 0.75, first: .pane(ids[2]), second: .pane(ids[3])))
            tree.render(node) { views[$0] }
            func rect(_ id: PaneID) throws -> NSRect {
                let view = try #require(views[id])
                return view.convert(view.bounds, to: tree)
            }
            views.values.forEach { $0.departures = 0 }
            reported = []
            for closed in order {
                node = try #require(node.removing(ids[closed]))
                tree.render(node) { views[$0] }
                #expect(views[ids[closed]]?.window == nil)
                let kept = try node.panes.map(rect)
                #expect(node.panes.allSatisfy { views[$0]?.departures == 0 })

                // As a tree drawn from nothing has them, and after a resize too.
                let fresh = SplitTreeView(frame: tree.frame)
                let others = Dictionary(uniqueKeysWithValues: node.panes.map { ($0, NSView()) })
                window.contentView?.addSubview(fresh)
                fresh.render(node) { others[$0] }
                func freshRects() throws -> [NSRect] {
                    try node.panes.map {
                        let view = try #require(others[$0])
                        return view.convert(view.bounds, to: fresh)
                    }
                }
                #expect(try freshRects() == kept)
                for size in [NSSize(width: 601, height: 301), NSSize(width: 801, height: 401)] {
                    tree.setFrameSize(size)
                    fresh.setFrameSize(size)
                    #expect(try node.panes.map(rect) == freshRects())
                }
                fresh.removeFromSuperview()
            }
            #expect(reported.isEmpty)

            let last = try #require(node.panes.first), added = PaneID(), new = NSView()
            tree.render(node.splitting(last, along: .horizontal, adding: added)) { $0 == added ? new : views[$0] }
            #expect(try rect(last).width == 400 && new.frame.width == 400)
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
