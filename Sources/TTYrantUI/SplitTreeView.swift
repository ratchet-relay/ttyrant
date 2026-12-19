import AppKit
import QuartzCore
import TTYrantKit

/// Draws one tab's tree of panes as nested split views. The tree comes from
/// the layout model; a dragged divider is reported back as a new ratio.
@MainActor
final class SplitTreeView: NSView, NSSplitViewDelegate {
    /// Called when the user drags a divider. The path names the split: each
    /// step is 0 for its first child and 1 for its second.
    var onRatioChange: ((_ path: [Int], _ ratio: Double) -> Void)?

    private var rendered: SplitNode?
    private var paths: [ObjectIdentifier: [Int]] = [:]
    private var applying = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        autoresizingMask = [.width, .height]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    /// Shows `node`, asking `view` for each pane's view. Does nothing when
    /// that tree is already on screen.
    func render(_ node: SplitNode, view: (PaneID) -> NSView?) {
        guard node != rendered else { return }
        rendered = node
        applying = true
        defer { applying = false }

        // No implicit animation, and laid out before the screen is next drawn.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        for old in subviews {
            dismantle(old)
            old.removeFromSuperview()
        }
        paths = [:]
        var splits: [(NSSplitView, Double)] = []
        let root = build(node, path: [], view: view, splits: &splits)

        // A view that has been inside a split view comes back with this
        // turned off, and would then be laid out with no size at all.
        root.translatesAutoresizingMaskIntoConstraints = true
        root.frame = bounds
        root.autoresizingMask = [.width, .height]
        addSubview(root)
        layoutSubtreeIfNeeded()

        // Outer splits first, so each inner one knows its size.
        for (split, ratio) in splits {
            split.layoutSubtreeIfNeeded()
            split.setPosition((Self.length(of: split) * ratio).rounded(), ofDividerAt: 0)
        }
        layoutSubtreeIfNeeded()
    }

    private func build(
        _ node: SplitNode, path: [Int], view: (PaneID) -> NSView?, splits: inout [(NSSplitView, Double)]
    ) -> NSView {
        switch node {
        case .pane(let id):
            let paneView = view(id) ?? NSView()
            paneView.removeFromSuperview()
            return paneView
        case .split(let axis, let ratio, let first, let second):
            let split = PaneSplitView(frame: bounds)
            // NSSplitView calls side-by-side panes "vertical", after the divider.
            split.isVertical = axis == .horizontal
            split.dividerStyle = .thin
            split.delegate = self
            paths[ObjectIdentifier(split)] = path
            splits.append((split, ratio))
            split.addArrangedSubview(build(first, path: path + [0], view: view, splits: &splits))
            split.addArrangedSubview(build(second, path: path + [1], view: view, splits: &splits))
            return split
        }
    }

    /// Empties the split views of a tree that is being replaced, so a pane
    /// that is gone from the layout is not left inside one.
    private func dismantle(_ view: NSView) {
        guard let split = view as? NSSplitView else { return }
        for child in split.arrangedSubviews {
            dismantle(child)
            child.removeFromSuperview()
        }
    }

    /// The length the two children share.
    private static func length(of split: NSSplitView) -> CGFloat {
        (split.isVertical ? split.bounds.width : split.bounds.height) - split.dividerThickness
    }

    func splitViewDidResizeSubviews(_ notification: Notification) {
        guard !applying, let split = notification.object as? NSSplitView,
            let path = paths[ObjectIdentifier(split)], let first = split.arrangedSubviews.first
        else { return }
        let total = Self.length(of: split)
        guard total > 0 else { return }
        let ratio = Double((split.isVertical ? first.frame.width : first.frame.height) / total)
        guard let updated = rendered?.settingRatio(ratio, at: path), updated != rendered else { return }
        rendered = updated
        onRatioChange?(path, ratio)
    }
}

/// A split view whose divider can be seen against a terminal's background.
private final class PaneSplitView: NSSplitView {
    override var dividerColor: NSColor { NSColor(calibratedWhite: 0.5, alpha: 1) }
}
