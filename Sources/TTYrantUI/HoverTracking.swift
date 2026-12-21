import AppKit

extension NSView {
    /// Has this view told of the pointer entering and leaving it. For
    /// `updateTrackingAreas`: it replaces only the area it made before, as
    /// AppKit keeps the one that shows a tooltip in the same list.
    func trackHover(_ options: NSTrackingArea.Options = .activeInActiveApp) {
        for area in trackingAreas where area.owner === self { removeTrackingArea(area) }
        addTrackingArea(
            NSTrackingArea(rect: .zero, options: options.union([.mouseEnteredAndExited, .inVisibleRect]), owner: self))
    }
}
