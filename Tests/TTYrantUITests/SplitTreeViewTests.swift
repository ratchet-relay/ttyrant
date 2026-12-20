import AppKit
import Testing
@testable import TTYrantKit
@testable import TTYrantUI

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
