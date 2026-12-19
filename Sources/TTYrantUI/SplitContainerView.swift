import AppKit
import QuartzCore

/// The panes of one tab. The view tree is the layout: a pane's view sits
/// either directly in this view or inside nested `NSSplitView`s.
@MainActor
final class SplitContainerView: NSView {
    enum Direction {
        case right, down
    }

    private var panes: [TerminalPane] = []
    private weak var lastActive: TerminalPane?

    init(pane: TerminalPane) {
        super.init(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        panes = [pane]
        installRoot(pane.view)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    private func installRoot(_ view: NSView) {
        // A view that has been inside a split view comes back with this
        // turned off, and would then be laid out with no size at all.
        view.translatesAutoresizingMaskIntoConstraints = true
        view.frame = bounds
        view.autoresizingMask = [.width, .height]
        addSubview(view)
    }

    /// Panes in reading order.
    var orderedPanes: [TerminalPane] { collect(subviews.first) }

    private func collect(_ view: NSView?) -> [TerminalPane] {
        guard let view else { return [] }
        if let pane = panes.first(where: { $0.view === view }) { return [pane] }
        if let split = view as? NSSplitView { return split.arrangedSubviews.flatMap { collect($0) } }
        return []
    }

    /// The pane that has the keyboard, or the last one that had it.
    var activePane: TerminalPane? {
        if let responder = window?.firstResponder as? NSView,
            let pane = panes.first(where: { responder.isDescendant(of: $0.view) })
        {
            lastActive = pane
            return pane
        }
        return lastActive ?? orderedPanes.first
    }

    func focus(_ pane: TerminalPane) {
        lastActive = pane
        window?.makeFirstResponder(pane.view)
    }

    /// Runs a change to the view tree with no implicit animation, and lays
    /// the tree out before the screen is next drawn.
    private func restructure(_ change: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        change()
        layoutSubtreeIfNeeded()
        CATransaction.commit()
    }

    func split(_ direction: Direction, adding newPane: TerminalPane) {
        guard let active = activePane else { return }
        restructure { insert(newPane, beside: active, direction) }
        focus(newPane)
    }

    private func insert(_ newPane: TerminalPane, beside active: TerminalPane, _ direction: Direction) {
        let target = active.view
        let split = PaneSplitView(frame: target.frame)
        split.isVertical = direction == .right
        split.dividerStyle = .thin

        replace(target, with: split)
        split.addArrangedSubview(target)
        split.addArrangedSubview(newPane.view)
        panes.append(newPane)

        split.layoutSubtreeIfNeeded()
        let length = direction == .right ? split.bounds.width : split.bounds.height
        split.setPosition((length - split.dividerThickness) / 2, ofDividerAt: 0)

        active.engine.viewDidAttach()
        newPane.engine.viewDidAttach()
    }

    /// Removes a pane. Returns false when it was the last one.
    @discardableResult
    func close(_ pane: TerminalPane) -> Bool {
        let order = orderedPanes
        guard let position = order.firstIndex(where: { $0 === pane }) else { return !panes.isEmpty }
        let wasActive = activePane === pane

        panes.removeAll { $0 === pane }
        pane.terminate()
        restructure {
            let parent = pane.view.superview
            pane.view.removeFromSuperview()

            // A split left with one child is replaced by that child.
            if let split = parent as? NSSplitView, split.arrangedSubviews.count == 1,
                let survivor = split.arrangedSubviews.first
            {
                survivor.removeFromSuperview()
                replace(split, with: survivor)
                collect(survivor).forEach { $0.engine.viewDidAttach() }
            }
        }

        guard !panes.isEmpty else { return false }
        if wasActive {
            let remaining = orderedPanes
            focus(remaining[min(position, remaining.count - 1)])
        }
        return true
    }

    func focusNeighbor(offset: Int) {
        let order = orderedPanes
        guard order.count > 1, let active = activePane, let index = order.firstIndex(where: { $0 === active }) else {
            return
        }
        focus(order[(index + offset + order.count) % order.count])
    }

    private func replace(_ old: NSView, with new: NSView) {
        if let parent = old.superview as? NSSplitView {
            let index = parent.arrangedSubviews.firstIndex(of: old) ?? 0
            new.frame = old.frame
            old.removeFromSuperview()
            parent.insertArrangedSubview(new, at: index)
        } else {
            old.removeFromSuperview()
            installRoot(new)
        }
    }
}

/// A split view whose divider can be seen against a terminal's background.
private final class PaneSplitView: NSSplitView {
    override var dividerColor: NSColor { NSColor(calibratedWhite: 0.5, alpha: 1) }
}
