import AppKit
import SwiftUI
import TTYrantKit

/// Every tab of a window, in a popover under the tab bar's count button:
/// type to filter, arrows to move, Return to jump.
enum TabList {
    /// A title as the list shows it: without the `user@host:` a shell puts
    /// before its directory, which is the same on every row.
    static func title(_ title: String) -> String {
        guard let colon = title.firstIndex(of: ":") else { return title }
        let prefix = title[..<colon]
        guard let at = prefix.firstIndex(of: "@"), at != prefix.startIndex,
            prefix.index(after: at) != colon, !prefix.contains(where: \.isWhitespace)
        else { return title }
        let rest = title[title.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        return rest.isEmpty ? title : rest
    }

    /// The tabs whose list title holds every word of the query, in order.
    static func filter(_ items: [TabBarItem], query: String) -> [TabBarItem] {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return items }
        return items.filter { item in
            let title = Self.title(item.title).lowercased()
            return words.allSatisfy { title.contains($0) }
        }
    }

    static let rowHeight: CGFloat = 28
    static let width: CGFloat = 380
    static let visibleRows = 12
    static let searchHeight: CGFloat = 44

    /// Opens the list under `button`; `pick` is called with the chosen tab.
    @MainActor
    static func show(
        items: [TabBarItem], selected: TabID?, under button: NSView, pick: @escaping (TabID) -> Void
    ) {
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = false
        popover.appearance = NSAppearance(named: ChromeColors.shared.isLight ? .aqua : .darkAqua)
        let model = TabListModel(items: items, selected: selected)
        model.onPick = { [weak popover] id in
            popover?.performClose(nil)
            pick(id)
        }
        model.onCancel = { [weak popover] in popover?.performClose(nil) }
        let rows = CGFloat(min(max(items.count, 1), visibleRows))
        let controller = NSHostingController(rootView: TabListView(model: model))
        controller.preferredContentSize = NSSize(width: width, height: searchHeight + rows * rowHeight + 8)
        popover.contentViewController = controller
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }
}

@MainActor
@Observable
final class TabListModel {
    let items: [TabBarItem]
    let selected: TabID?
    var query = "" {
        didSet { highlighted = shown.first?.id }
    }
    /// The row Return picks: moved by the arrows and the pointer.
    var highlighted: TabID?
    @ObservationIgnored var onPick: (TabID) -> Void = { _ in }
    @ObservationIgnored var onCancel: () -> Void = {}

    init(items: [TabBarItem], selected: TabID?) {
        self.items = items
        self.selected = selected
        highlighted = selected ?? items.first?.id
    }

    var shown: [TabBarItem] { TabList.filter(items, query: query) }

    func move(_ step: Int) {
        let shown = shown
        guard !shown.isEmpty else { return }
        let index = shown.firstIndex { $0.id == highlighted } ?? (step > 0 ? -1 : shown.count)
        highlighted = shown[min(max(index + step, 0), shown.count - 1)].id
    }

    func pickHighlighted() {
        if let id = highlighted, shown.contains(where: { $0.id == id }) { onPick(id) }
    }
}

private struct TabListView: View {
    @Bindable var model: TabListModel
    @FocusState private var searching: Bool
    private var colors: ChromeColors { .shared }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search Tabs", text: $model.query)
                    .textFieldStyle(.plain)
                    .focused($searching)
                    .onSubmit { model.pickHighlighted() }
                    .onKeyPress(.upArrow) {
                        model.move(-1)
                        return .handled
                    }
                    .onKeyPress(.downArrow) {
                        model.move(1)
                        return .handled
                    }
                    .onKeyPress(.escape) {
                        model.onCancel()
                        return .handled
                    }
            }
            .font(.system(size: 13))
            .padding(.horizontal, 12)
            .frame(height: TabList.searchHeight - 8)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.ink(1).opacity(0.07)))
            .padding(.horizontal, 6)
            .padding(.top, 6)
            .padding(.bottom, 2)

            ScrollViewReader { scroller in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(model.shown, id: \.id) { item in
                            row(item).id(item.id)
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                }
                .onAppear { if let id = model.highlighted { scroller.scrollTo(id, anchor: .center) } }
                .onChange(of: model.highlighted) { _, id in
                    if let id { scroller.scrollTo(id) }
                }
            }
            if model.shown.isEmpty {
                Text("No tabs match").foregroundStyle(.secondary).font(.system(size: 13))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Color(nsColor: colors.bar))
        .onAppear { searching = true }
    }

    private func row(_ item: TabBarItem) -> some View {
        let isSelected = item.id == model.selected
        let isHighlighted = item.id == model.highlighted
        return HStack(spacing: 8) {
            if let image = item.kind.image(size: 14) {
                Image(nsImage: image).renderingMode(.template)
            }
            Text(TabList.title(item.title))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
            if let attention = item.attention {
                Circle().fill(Color(nsColor: attention.color)).frame(width: 7, height: 7)
            }
        }
        .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
        .foregroundStyle(Color.ink(isSelected || isHighlighted ? 0.93 : 0.72))
        .padding(.horizontal, 10)
        .frame(height: TabList.rowHeight)
        // The pointer and the arrows fill the row; the tab in view now is
        // marked by a bar of the accent color at its start.
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.ink(1).opacity(isHighlighted ? 0.09 : 0)))
        .overlay(alignment: .leading) {
            if isSelected {
                Capsule().fill(Color.accentColor).frame(width: 3, height: 14).padding(.leading, 2)
            }
        }
        .contentShape(Rectangle())
        .onHover { if $0 { model.highlighted = item.id } }
        .onTapGesture { model.onPick(item.id) }
    }
}

/// The tab bar's count of tabs, shown when they do not all fit: a pill
/// that opens the list of every tab.
@MainActor
final class TabCountButton: NSView {
    var count = 0 {
        didSet {
            guard count != oldValue else { return }
            setAccessibilityLabel("All \(count) Tabs")
            toolTip = "All Tabs"
            needsDisplay = true
        }
    }
    var onClick: () -> Void = {}
    private var isHovered = false { didSet { needsDisplay = true } }
    private var isPressed = false { didSet { needsDisplay = true } }

    static let pillHeight: CGFloat = 24

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private var label: NSAttributedString {
        let color = NSColor.ink(0.9, alpha: 1)
        let text = NSMutableAttributedString(
            string: "\(count)",
            attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold), .foregroundColor: color,
            ])
        let chevron = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)?
            .withSymbolConfiguration(
                NSImage.SymbolConfiguration(pointSize: 9, weight: .bold)
                    .applying(NSImage.SymbolConfiguration(hierarchicalColor: color)))
        if let chevron {
            let attachment = NSTextAttachment()
            attachment.image = chevron
            attachment.bounds = NSRect(x: 0, y: 1, width: chevron.size.width, height: chevron.size.height)
            text.append(NSAttributedString(string: " "))
            text.append(NSAttributedString(attachment: attachment))
        }
        return text
    }

    /// How wide the pill is for the count it shows.
    var pillWidth: CGFloat { (label.size().width + 18).rounded(.up) }

    override func draw(_ dirtyRect: NSRect) {
        let width = min(pillWidth, bounds.width)
        let pill = NSRect(
            x: (bounds.width - width) / 2, y: (bounds.height - Self.pillHeight) / 2, width: width,
            height: Self.pillHeight)
        NSColor.ink(1, alpha: isPressed ? 0.22 : isHovered ? 0.17 : 0.11).setFill()
        NSBezierPath(roundedRect: pill, xRadius: Self.pillHeight / 2, yRadius: Self.pillHeight / 2).fill()
        let label = label
        let size = label.size()
        label.draw(at: NSPoint(x: pill.midX - size.width / 2, y: pill.midY - size.height / 2))
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(
            NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    override func mouseDown(with event: NSEvent) { isPressed = true }
    override func mouseUp(with event: NSEvent) {
        isPressed = false
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick() }
    }
    override func accessibilityPerformPress() -> Bool {
        onClick()
        return true
    }
}
