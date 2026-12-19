import Foundation

/// The layout of one window, as data: a center area of tabs, each a tree of
/// split panes, and docks around it. Views are drawn from this; nothing here
/// knows about AppKit, and a pane is only an id.

public struct PaneID: Hashable, Codable, Sendable {
    public let rawValue: UUID
    public init() { rawValue = UUID() }
}

public struct TabID: Hashable, Codable, Sendable {
    public let rawValue: UUID
    public init() { rawValue = UUID() }
}

public enum SplitAxis: String, Codable, Sendable {
    /// Panes side by side.
    case horizontal
    /// Panes one above the other.
    case vertical
}

/// A tree of panes. A split gives `ratio` of its length to `first`.
public indirect enum SplitNode: Equatable, Codable, Sendable {
    case pane(PaneID)
    case split(axis: SplitAxis, ratio: Double, first: SplitNode, second: SplitNode)

    /// Panes in reading order.
    public var panes: [PaneID] {
        switch self {
        case .pane(let id): [id]
        case .split(_, _, let first, let second): first.panes + second.panes
        }
    }

    public func contains(_ pane: PaneID) -> Bool { panes.contains(pane) }

    /// The tree with `new` placed after `target`, sharing its space equally.
    public func splitting(_ target: PaneID, along axis: SplitAxis, adding new: PaneID) -> SplitNode {
        switch self {
        case .pane(let id):
            id == target ? .split(axis: axis, ratio: 0.5, first: self, second: .pane(new)) : self
        case .split(let ownAxis, let ratio, let first, let second):
            .split(
                axis: ownAxis, ratio: ratio,
                first: first.splitting(target, along: axis, adding: new),
                second: second.splitting(target, along: axis, adding: new))
        }
    }

    /// The tree without `target`; its sibling takes the space. Nil when the
    /// tree was only that pane.
    public func removing(_ target: PaneID) -> SplitNode? {
        switch self {
        case .pane(let id):
            return id == target ? nil : self
        case .split(let axis, let ratio, let first, let second):
            guard let first = first.removing(target) else { return second }
            guard let second = second.removing(target) else { return first }
            return .split(axis: axis, ratio: ratio, first: first, second: second)
        }
    }

    /// The tree with a new ratio for the split at `path`, where each step is
    /// 0 for `first` and 1 for `second`. The empty path is this node.
    public func settingRatio(_ newRatio: Double, at path: [Int]) -> SplitNode {
        guard case .split(let axis, let ratio, let first, let second) = self else { return self }
        guard let step = path.first else {
            return .split(axis: axis, ratio: min(max(newRatio, 0.05), 0.95), first: first, second: second)
        }
        let rest = Array(path.dropFirst())
        return .split(
            axis: axis, ratio: ratio,
            first: step == 0 ? first.settingRatio(newRatio, at: rest) : first,
            second: step == 1 ? second.settingRatio(newRatio, at: rest) : second)
    }
}

public struct Tab: Equatable, Codable, Sendable, Identifiable {
    public let id: TabID
    public private(set) var root: SplitNode
    /// The pane that has, or last had, the keyboard.
    public private(set) var activePane: PaneID

    public init(pane: PaneID) {
        id = TabID()
        root = .pane(pane)
        activePane = pane
    }

    public var panes: [PaneID] { root.panes }

    public mutating func activate(_ pane: PaneID) {
        if root.contains(pane) { activePane = pane }
    }

    /// Splits the active pane and makes the new one active.
    public mutating func splitActivePane(along axis: SplitAxis, adding new: PaneID) {
        root = root.splitting(activePane, along: axis, adding: new)
        activePane = new
    }

    /// Removes a pane. Returns false, changing nothing, when it is the last one.
    @discardableResult
    public mutating func close(_ pane: PaneID) -> Bool {
        let order = panes
        guard let position = order.firstIndex(of: pane), let remaining = root.removing(pane) else { return false }
        root = remaining
        if activePane == pane {
            let left = remaining.panes
            activePane = left[min(position, left.count - 1)]
        }
        return true
    }

    public mutating func setRatio(_ ratio: Double, at path: [Int]) {
        root = root.settingRatio(ratio, at: path)
    }

    /// The pane `offset` places from the active one in reading order, wrapping.
    public func neighbor(offset: Int) -> PaneID {
        let order = panes
        guard let index = order.firstIndex(of: activePane) else { return activePane }
        return order[((index + offset) % order.count + order.count) % order.count]
    }
}

public enum DockEdge: String, Codable, Sendable, CaseIterable {
    case left, right, bottom
}

/// A strip of panels on one edge of the window. Panels are named; what a
/// name shows is the presentation layer's business.
public struct Dock: Equatable, Codable, Sendable {
    public var panels: [String] = []
    public var selectedPanel: String?
    public var isVisible = false
    /// Width, or height for the bottom dock, in points.
    public var length: Double = 260

    public init() {}
}

public struct WindowLayout: Equatable, Codable, Sendable {
    public private(set) var tabs: [Tab] = []
    public private(set) var selectedTab: TabID?
    public var docks: [DockEdge: Dock] = [:]

    public init() {}

    public var selected: Tab? { tabs.first { $0.id == selectedTab } }
    public var selectedIndex: Int? { tabs.firstIndex { $0.id == selectedTab } }
    public var panes: [PaneID] { tabs.flatMap(\.panes) }

    public func tab(_ id: TabID) -> Tab? { tabs.first { $0.id == id } }
    public func tab(containing pane: PaneID) -> Tab? { tabs.first { $0.root.contains(pane) } }

    /// Adds a tab at `index`, or after the selected tab, and selects it.
    public mutating func insert(_ tab: Tab, at index: Int? = nil) {
        let position = index ?? selectedIndex.map { $0 + 1 } ?? tabs.count
        tabs.insert(tab, at: min(max(position, 0), tabs.count))
        selectedTab = tab.id
    }

    /// Removes a tab and returns it. A neighbor becomes selected.
    @discardableResult
    public mutating func remove(_ id: TabID) -> Tab? {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return nil }
        let tab = tabs.remove(at: index)
        if selectedTab == id {
            selectedTab = tabs.isEmpty ? nil : tabs[min(index, tabs.count - 1)].id
        }
        return tab
    }

    public mutating func select(_ id: TabID) {
        if tabs.contains(where: { $0.id == id }) { selectedTab = id }
    }

    /// Selects the tab `offset` places from the selected one, wrapping.
    public mutating func selectNeighbor(offset: Int) {
        guard let index = selectedIndex else { return }
        selectedTab = tabs[((index + offset) % tabs.count + tabs.count) % tabs.count].id
    }

    /// Moves a tab so that it ends up at `index`.
    public mutating func move(_ id: TabID, to index: Int) {
        guard let from = tabs.firstIndex(where: { $0.id == id }) else { return }
        let tab = tabs.remove(at: from)
        tabs.insert(tab, at: min(max(index, 0), tabs.count))
    }

    /// Changes one tab in place. Does nothing when there is no such tab.
    public mutating func update(_ id: TabID, _ change: (inout Tab) -> Void) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        change(&tabs[index])
    }
}
