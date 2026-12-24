import AppKit

extension NSTextView {
    /// Lines of code do not wrap: `scroll` goes sideways to the end of a long
    /// one. The view's `setFrameSize` is to pass its size through `filling(_:)`.
    func scrollSideways(in scroll: NSScrollView) {
        let most = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        minSize = .zero
        maxSize = most
        isVerticallyResizable = true
        isHorizontallyResizable = true
        autoresizingMask = [.width]
        textContainer?.widthTracksTextView = false
        textContainer?.size = most
        scroll.hasHorizontalScroller = true
    }

    /// Keeps `list` by its word, after a key that may have scrolled.
    func keepByItsWord(_ list: CompletionPopup) {
        guard let window, let range = list.completion?.range else { return }
        list.follow(firstRect(forCharacterRange: NSRange(location: range.location, length: 0), actualRange: nil), of: window)
    }

    /// No smaller than what it scrolls in, for a click beside or under the
    /// text to land in it, nor than its longest line when that shrinks.
    func filling(_ size: NSSize) -> NSSize {
        guard let scroll = enclosingScrollView else { return size }
        var room = scroll.contentSize
        // Line numbers lie over it.
        room.width -= scroll.contentView.contentInsets.left
        var least = room
        if isHorizontallyResizable, let textContainer {
            // Asking for the layout manager where there is the newer kind
            // would put the view back on the old one.
            let used = textLayoutManager?.usageBoundsForTextContainer ?? layoutManager?.usedRect(for: textContainer) ?? .zero
            least.width = max(room.width, used.maxX.rounded(.up) + 2 * textContainerInset.width)
        }
        return NSSize(width: isHorizontallyResizable ? least.width : size.width, height: max(size.height, least.height))
    }
}
