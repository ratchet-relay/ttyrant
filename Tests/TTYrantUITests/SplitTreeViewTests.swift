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
