import Foundation

/// The layout of one window, as data: a list of workspaces, each a titled
/// group of tabs, each tab a tree of split panes, and docks around the
/// center, which shows the selected workspace. Views are drawn from this; nothing here
/// knows about AppKit, and a pane is only an id.

public struct PaneID: Hashable, Codable, Sendable {
    public let rawValue: UUID
    public init() { rawValue = UUID() }
}

public struct TabID: Hashable, Codable, Sendable {
    public let rawValue: UUID
    public init() { rawValue = UUID() }
}

public struct WorkspaceID: Hashable, Codable, Sendable {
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

    /// Shows `panel`, or hides the dock when that panel is the one on show.
    /// What a panel's shortcut does to a panel that can hold the keyboard:
    /// show it with the keyboard, give it the keyboard where it is, or, when
    /// it already has the keyboard, hide it.
    public enum ShortcutStep: Equatable, Sendable {
        case showWithKeyboard, takeKeyboard, hide
    }

    public func shortcutStep(for panel: String, panelHasKeyboard: Bool) -> ShortcutStep {
        guard isVisible, selectedPanel == panel else { return .showWithKeyboard }
        return panelHasKeyboard ? .hide : .takeKeyboard
    }

    public mutating func toggle(_ panel: String) {
        guard panels.contains(panel) else { return }
        if isVisible && selectedPanel == panel {
            isVisible = false
        } else {
            selectedPanel = panel
            isVisible = true
        }
    }
}

/// The colors a workspace can be marked with, by name so that the file
/// says what the user picked and the app decides the shade.
public enum WorkspaceColor: String, Codable, Sendable, CaseIterable {
    case red, orange, yellow, green, teal, blue, indigo, purple, pink, gray

    public var title: String { rawValue.capitalized }
}

/// A titled group of tabs. The tab bar shows one workspace at a time.
public struct Workspace: Equatable, Codable, Sendable, Identifiable {
    public let id: WorkspaceID
    public var title: String
    /// Unset until the user picks one; files written before these existed
    /// have none.
    public var color: WorkspaceColor?
    /// The name of an SF Symbol shown beside the title.
    public var symbol: String?
    /// Whether the Workspaces panel hides this workspace's tabs.
    public var isCollapsed: Bool?
    public fileprivate(set) var tabs: [Tab] = []
    public fileprivate(set) var selectedTab: TabID?

    public init(title: String) {
        id = WorkspaceID()
        self.title = title
    }

    public var panes: [PaneID] { tabs.flatMap(\.panes) }
    var selectedIndex: Int? { tabs.firstIndex { $0.id == selectedTab } }

    fileprivate mutating func insert(_ tab: Tab, at index: Int?) {
        let position = index ?? selectedIndex.map { $0 + 1 } ?? tabs.count
        tabs.insert(tab, at: min(max(position, 0), tabs.count))
        selectedTab = tab.id
    }

    fileprivate mutating func remove(_ id: TabID) -> Tab? {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return nil }
        let tab = tabs.remove(at: index)
        if selectedTab == id {
            selectedTab = tabs.isEmpty ? nil : tabs[min(index, tabs.count - 1)].id
        }
        return tab
    }
}

public struct WindowLayout: Equatable, Codable, Sendable {
    /// Never empty.
    public private(set) var workspaces: [Workspace]
    public private(set) var selectedWorkspace: WorkspaceID
    public var docks: [DockEdge: Dock] = [:]

    public init() {
        let first = Workspace(title: "Workspace 1")
        workspaces = [first]
        selectedWorkspace = first.id
    }

    private var current: Int { workspaces.firstIndex { $0.id == selectedWorkspace } ?? 0 }
    private func index(of id: WorkspaceID) -> Int? { workspaces.firstIndex { $0.id == id } }
    private func index(holding tab: TabID) -> Int? {
        workspaces.firstIndex { $0.tabs.contains { $0.id == tab } }
    }

    // MARK: Tabs

    /// The tabs of the selected workspace, the ones the tab bar shows.
    public var tabs: [Tab] { workspaces[current].tabs }
    public var selectedTab: TabID? { workspaces[current].selectedTab }
    public var selected: Tab? { tabs.first { $0.id == selectedTab } }
    public var selectedIndex: Int? { workspaces[current].selectedIndex }
    /// The tabs of every workspace.
    public var allTabs: [Tab] { workspaces.flatMap(\.tabs) }
    /// The panes of every workspace.
    public var panes: [PaneID] { workspaces.flatMap(\.panes) }

    public func tab(_ id: TabID) -> Tab? { allTabs.first { $0.id == id } }
    public func tab(containing pane: PaneID) -> Tab? { allTabs.first { $0.root.contains(pane) } }

    /// Adds a tab to the selected workspace at `index`, or after its selected
    /// tab, and selects it.
    public mutating func insert(_ tab: Tab, at index: Int? = nil) {
        workspaces[current].insert(tab, at: index)
    }

    /// Removes a tab from whichever workspace has it and returns it. A
    /// neighbor becomes selected. A workspace goes with its last tab, unless
    /// it is the only workspace.
    @discardableResult
    public mutating func remove(_ id: TabID) -> Tab? {
        guard let holder = index(holding: id), let tab = workspaces[holder].remove(id) else { return nil }
        if workspaces[holder].tabs.isEmpty { removeWorkspace(workspaces[holder].id) }
        return tab
    }

    /// Selects a tab, and the workspace it is in.
    public mutating func select(_ id: TabID) {
        guard let holder = index(holding: id) else { return }
        workspaces[holder].selectedTab = id
        selectedWorkspace = workspaces[holder].id
    }

    /// Selects the tab `offset` places from the selected one, wrapping.
    public mutating func selectNeighbor(offset: Int) {
        guard let index = selectedIndex else { return }
        let count = tabs.count
        workspaces[current].selectedTab = tabs[((index + offset) % count + count) % count].id
    }

    /// Moves a tab inside its workspace so that it ends up at `index`.
    public mutating func move(_ id: TabID, to index: Int) {
        guard let holder = self.index(holding: id),
            let from = workspaces[holder].tabs.firstIndex(where: { $0.id == id })
        else { return }
        let tab = workspaces[holder].tabs.remove(at: from)
        workspaces[holder].tabs.insert(tab, at: min(max(index, 0), workspaces[holder].tabs.count))
    }

    /// Moves a tab into another workspace, at `index` or at its end, and
    /// selects it there. The workspace in view stays in view, unless the
    /// move empties it: then it goes and the one the tab went to is shown.
    public mutating func move(_ id: TabID, toWorkspace target: WorkspaceID, at index: Int? = nil) {
        guard let holder = self.index(holding: id), let destination = self.index(of: target) else { return }
        if holder == destination {
            if let index { move(id, to: index) }
            return
        }
        guard let tab = workspaces[holder].remove(id) else { return }
        workspaces[destination].insert(tab, at: index ?? workspaces[destination].tabs.count)
        if workspaces[holder].tabs.isEmpty {
            let emptied = workspaces[holder].id
            selectedWorkspace = target
            removeWorkspace(emptied)
        }
    }

    /// Changes one tab in place. Does nothing when there is no such tab.
    public mutating func update(_ id: TabID, _ change: (inout Tab) -> Void) {
        guard let holder = index(holding: id),
            let index = workspaces[holder].tabs.firstIndex(where: { $0.id == id })
        else { return }
        change(&workspaces[holder].tabs[index])
    }

    // MARK: Workspaces

    public func workspace(_ id: WorkspaceID) -> Workspace? { workspaces.first { $0.id == id } }

    /// Adds an empty workspace after the selected one and selects it. With no
    /// title it gets the first free "Workspace N".
    @discardableResult
    public mutating func addWorkspace(title: String? = nil) -> WorkspaceID {
        let workspace = Workspace(title: title ?? unusedWorkspaceTitle)
        workspaces.insert(workspace, at: current + 1)
        selectedWorkspace = workspace.id
        return workspace.id
    }

    private var unusedWorkspaceTitle: String {
        let taken = Set(workspaces.map(\.title))
        var number = workspaces.count + 1
        while taken.contains("Workspace \(number)") { number += 1 }
        return "Workspace \(number)"
    }

    public mutating func selectWorkspace(_ id: WorkspaceID) {
        if index(of: id) != nil { selectedWorkspace = id }
    }

    /// Selects the workspace `offset` places from the selected one, wrapping.
    public mutating func selectWorkspaceNeighbor(offset: Int) {
        let count = workspaces.count
        selectedWorkspace = workspaces[((current + offset) % count + count) % count].id
    }

    /// Gives a workspace a new title. A blank title changes nothing.
    public mutating func renameWorkspace(_ id: WorkspaceID, to title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let index = index(of: id), !trimmed.isEmpty else { return }
        workspaces[index].title = trimmed
    }

    /// Moves a workspace so that it ends up at `index`.
    public mutating func moveWorkspace(_ id: WorkspaceID, to index: Int) {
        guard let from = self.index(of: id) else { return }
        let workspace = workspaces.remove(at: from)
        workspaces.insert(workspace, at: min(max(index, 0), workspaces.count))
    }

    /// Changes a workspace's color, symbol or folding. The title goes
    /// through `renameWorkspace`, which refuses a blank one.
    public mutating func updateWorkspace(_ id: WorkspaceID, _ change: (inout Workspace) -> Void) {
        guard let index = index(of: id) else { return }
        let title = workspaces[index].title
        change(&workspaces[index])
        workspaces[index].title = title
    }

    /// The tabs the Workspaces panel lists, top to bottom: every tab of an
    /// open workspace, and only the one a folded workspace shows.
    public var listedTabs: [TabID] {
        workspaces.flatMap { workspace -> [TabID] in
            guard workspace.isCollapsed == true else { return workspace.tabs.map(\.id) }
            return (workspace.selectedTab ?? workspace.tabs.first?.id).map { [$0] } ?? []
        }
    }

    /// Selects the listed tab `offset` places from the one in view, and its
    /// workspace, wrapping at either end.
    public mutating func selectListedTab(offset: Int) {
        let listed = listedTabs
        guard !listed.isEmpty else { return }
        let here = selectedTab.flatMap(listed.firstIndex(of:)) ?? (offset > 0 ? -1 : 0)
        select(listed[((here + offset) % listed.count + listed.count) % listed.count])
    }

    /// Selects the workspace at a position in the list, if there is one.
    public mutating func selectWorkspace(at position: Int) {
        guard workspaces.indices.contains(position) else { return }
        selectedWorkspace = workspaces[position].id
    }

    /// Removes a workspace with its tabs and returns it. A neighbor becomes
    /// selected. Returns nil, changing nothing, when it is the only one.
    @discardableResult
    public mutating func removeWorkspace(_ id: WorkspaceID) -> Workspace? {
        guard workspaces.count > 1, let index = index(of: id) else { return nil }
        let workspace = workspaces.remove(at: index)
        if selectedWorkspace == id {
            selectedWorkspace = workspaces[min(index, workspaces.count - 1)].id
        }
        return workspace
    }
}
