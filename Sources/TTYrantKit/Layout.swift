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

/// One of a dock's two places for panels. A side dock shows its upper slot
/// above its lower one; the bottom dock has only the upper slot, its tabs.
public enum DockSlot: String, Codable, Sendable, CaseIterable {
    case upper, lower
}

/// Where a panel lives: an edge, and a slot on it.
public struct DockPlace: Hashable, Sendable, CustomStringConvertible {
    public let edge: DockEdge
    public let slot: DockSlot

    /// The bottom dock has one slot: any other there is its upper one.
    public init(_ edge: DockEdge, _ slot: DockSlot = .upper) {
        self.edge = edge
        self.slot = edge == .bottom ? .upper : slot
    }

    public var description: String { "\(edge.rawValue).\(slot.rawValue)" }
}

/// The panels of one slot, and which of them shows. One shows at a time.
public struct DockGroup: Equatable, Codable, Sendable {
    public var panels: [String] = []
    public var selectedPanel: String?
    public var isVisible = false

    public init(panels: [String] = [], selectedPanel: String? = nil, isVisible: Bool = false) {
        self.panels = panels
        self.selectedPanel = selectedPanel
        self.isVisible = isVisible
    }

    /// The panel on show, if any.
    public var shown: String? { isVisible ? selectedPanel : nil }

    /// Shows `panel`, or hides the slot when that panel is the one on show.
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

/// The panels on one edge of the window. Panels are named; what a name
/// shows is the presentation layer's business.
///
/// The upper slot's fields are the dock's own, as they were before docks
/// had two slots, so that files written then still read.
public struct Dock: Equatable, Codable, Sendable {
    public var panels: [String] = []
    public var selectedPanel: String?
    public var isVisible = false
    /// Width, or height for the bottom dock, in points.
    public var length: Double = 260
    /// A side dock's lower slot. Nil reads as an empty one.
    public var lower: DockGroup?
    /// The upper slot's share of a side dock's height while both slots show.
    public var upperShare: Double?

    public init(length: Double = 260) {
        self.length = length
    }

    public subscript(slot: DockSlot) -> DockGroup {
        get {
            switch slot {
            case .upper: DockGroup(panels: panels, selectedPanel: selectedPanel, isVisible: isVisible)
            case .lower: lower ?? DockGroup()
            }
        }
        set {
            switch slot {
            case .upper:
                panels = newValue.panels
                selectedPanel = newValue.selectedPanel
                isVisible = newValue.isVisible
            case .lower:
                lower = newValue == DockGroup() ? nil : newValue
            }
        }
    }

    /// The slot that holds `panel`.
    public func slot(of panel: String) -> DockSlot? {
        DockSlot.allCases.first { self[$0].panels.contains(panel) }
    }

    /// True while either slot shows a panel.
    public var isOpen: Bool { DockSlot.allCases.contains { self[$0].isVisible } }

    /// What a panel's shortcut does to a panel that can hold the keyboard:
    /// show it with the keyboard, give it the keyboard where it is, or, when
    /// it already has the keyboard, hide it.
    public enum ShortcutStep: Equatable, Sendable {
        case showWithKeyboard, takeKeyboard, hide
    }

    public func shortcutStep(for panel: String, panelHasKeyboard: Bool) -> ShortcutStep {
        guard let slot = slot(of: panel), self[slot].shown == panel else { return .showWithKeyboard }
        return panelHasKeyboard ? .hide : .takeKeyboard
    }

    /// Shows `panel` in its slot, or hides the slot when that panel is the
    /// one on show there.
    public mutating func toggle(_ panel: String) {
        guard let slot = slot(of: panel) else { return }
        self[slot].toggle(panel)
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
    /// The name of the icon shown beside the title, one of
    /// `WorkspacesPanelModel.symbols`: an SF Symbol's, from when the app drew those.
    public var symbol: String?
    /// Whether the Workspaces panel hides this workspace's tabs.
    public var isCollapsed: Bool?
    public fileprivate(set) var tabs: [Tab] = []
    public fileprivate(set) var selectedTab: TabID?
    /// The tabs that the one selected was opened from, the nearest last:
    /// closing it goes back there. Forgotten once the user switches tabs, and
    /// not saved.
    private var openers: [TabID] = []

    private enum CodingKeys: String, CodingKey {
        case id, title, color, symbol, isCollapsed, tabs, selectedTab
    }

    public init(title: String) {
        id = WorkspaceID()
        self.title = title
    }

    public var panes: [PaneID] { tabs.flatMap(\.panes) }
    var selectedIndex: Int? { tabs.firstIndex { $0.id == selectedTab } }

    fileprivate mutating func insert(_ tab: Tab, at index: Int?) {
        let position = index ?? selectedIndex.map { $0 + 1 } ?? tabs.count
        tabs.insert(tab, at: min(max(position, 0), tabs.count))
        if let selectedTab { openers.append(selectedTab) }
        selectedTab = tab.id
    }

    fileprivate mutating func select(_ id: TabID) {
        guard id != selectedTab else { return }
        openers = []
        selectedTab = id
    }

    fileprivate mutating func remove(_ id: TabID) -> Tab? {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return nil }
        let tab = tabs.remove(at: index)
        openers.removeAll { $0 == id }
        if selectedTab == id {
            selectedTab = openers.popLast() ?? (tabs.isEmpty ? nil : tabs[min(index, tabs.count - 1)].id)
        }
        return tab
    }
}

public struct WindowLayout: Equatable, Codable, Sendable {
    /// Never empty.
    public private(set) var workspaces: [Workspace]
    public private(set) var selectedWorkspace: WorkspaceID
    public var docks: [DockEdge: Dock] = [:]
    /// The tabs that were on show, in any workspace, the latest last. Not saved.
    private var shownTabs: [TabID] = []

    private enum CodingKeys: String, CodingKey {
        case workspaces, selectedWorkspace, docks
    }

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

    /// Removes a tab from whichever workspace has it and returns it. The tab
    /// it was opened from becomes selected, or a neighbor when the user has
    /// switched tabs since. With `toLastUsed`, removing the tab on show
    /// selects the one that was on show before it, in whichever workspace, if
    /// there is one. A workspace goes with its last tab, unless it is the
    /// only workspace.
    @discardableResult
    public mutating func remove(_ id: TabID, toLastUsed: Bool = false) -> Tab? {
        let wasOnShow = selectedTab == id
        guard let holder = index(holding: id), let tab = workspaces[holder].remove(id) else { return nil }
        if workspaces[holder].tabs.isEmpty { removeWorkspace(workspaces[holder].id) }
        if toLastUsed, wasOnShow, let last = shownTabs.last(where: { index(holding: $0) != nil }) { select(last) }
        return tab
    }

    /// Notes that the selected tab is on show. Called once it is, so that one
    /// selected only on the way to another does not count as used.
    public mutating func noteShown() {
        guard let selectedTab, shownTabs.last != selectedTab else { return }
        shownTabs = shownTabs.filter { $0 != selectedTab && index(holding: $0) != nil } + [selectedTab]
    }

    /// Selects a tab, and the workspace it is in.
    public mutating func select(_ id: TabID) {
        guard let holder = index(holding: id) else { return }
        workspaces[holder].select(id)
        selectedWorkspace = workspaces[holder].id
    }

    /// Selects the tab `offset` places from the selected one, wrapping.
    public mutating func selectNeighbor(offset: Int) {
        guard let index = selectedIndex else { return }
        let count = tabs.count
        workspaces[current].select(tabs[((index + offset) % count + count) % count].id)
    }

    /// Selects the tab at a position in the current workspace, if there is one.
    public mutating func selectTab(at position: Int) {
        guard tabs.indices.contains(position) else { return }
        workspaces[current].select(tabs[position].id)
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

// MARK: Panels

extension WindowLayout {
    /// Where `panel` lives, if any dock holds it.
    public func place(of panel: String) -> DockPlace? {
        for edge in DockEdge.allCases {
            if let slot = docks[edge]?.slot(of: panel) { return DockPlace(edge, slot) }
        }
        return nil
    }

    /// True while `panel` is on show, wherever it lives.
    public func isShowing(_ panel: String) -> Bool {
        guard let place = place(of: panel) else { return false }
        return docks[place.edge]?[place.slot].shown == panel
    }

    /// The panels on show, by where they are.
    public var shownPanels: [DockPlace: String] {
        var shown: [DockPlace: String] = [:]
        for (edge, dock) in docks {
            for slot in DockSlot.allCases {
                if let panel = dock[slot].shown { shown[DockPlace(edge, slot)] = panel }
            }
        }
        return shown
    }

    /// The docks as they look without the panels in `absent`, which keep
    /// their places here for when they are back.
    public func docks(without absent: Set<String>) -> [DockEdge: Dock] {
        docks.mapValues { dock in
            var dock = dock
            for slot in DockSlot.allCases {
                var group = dock[slot]
                if let shown = group.shown, absent.contains(shown) { group.isVisible = false }
                group.panels.removeAll(where: absent.contains)
                dock[slot] = group
            }
            return dock
        }
    }

    /// Shows `panel` where it lives, or hides it when it is on show.
    public mutating func togglePanel(_ panel: String) {
        guard let place = place(of: panel) else { return }
        docks[place.edge]?[place.slot].toggle(panel)
    }

    /// Shows `panel` where it lives.
    public mutating func showPanel(_ panel: String) {
        guard let place = place(of: panel) else { return }
        docks[place.edge]?[place.slot].selectedPanel = panel
        docks[place.edge]?[place.slot].isVisible = true
    }

    /// Hides `panel` when it is on show.
    public mutating func hidePanel(_ panel: String) {
        guard let place = place(of: panel), isShowing(panel) else { return }
        docks[place.edge]?[place.slot].isVisible = false
    }

    /// Shows exactly these panels, as `shownPanels` had them, but for those
    /// in `absent`. One that has moved since shows where it lives now, unless
    /// a panel that has not moved shows there.
    public mutating func showOnly(_ panels: [DockPlace: String], without absent: Set<String> = []) {
        for panel in shownPanels.values { hidePanel(panel) }
        let wanted = panels.filter { !absent.contains($0.value) }.sorted { $0.key.description < $1.key.description }
        for (was, panel) in wanted where place(of: panel) != was { showPanel(panel) }
        for (was, panel) in wanted where place(of: panel) == was { showPanel(panel) }
    }

    /// Moves `panel` to `place`, at `index` among the panels there (counted
    /// without it, and without those in `absent`). A panel on show stays on
    /// show in its new place; the slot it leaves closes.
    public mutating func movePanel(
        _ panel: String, to place: DockPlace, at index: Int, without absent: Set<String> = []
    ) {
        guard let from = self.place(of: panel) else { return }
        var source = docks[from.edge]?[from.slot] ?? DockGroup()
        let wasShown = source.shown == panel
        source.panels.removeAll { $0 == panel }
        if source.selectedPanel == panel {
            source.selectedPanel = source.panels.first
            source.isVisible = false
        }
        docks[from.edge]?[from.slot] = source

        var dock = docks[place.edge] ?? Dock()
        var target = dock[place.slot]
        let present = target.panels.filter { !absent.contains($0) }
        let next = present.dropFirst(max(index, 0)).first.flatMap { target.panels.firstIndex(of: $0) }
        target.panels.insert(panel, at: next ?? target.panels.count)
        if wasShown {
            target.selectedPanel = panel
            target.isVisible = true
        } else if target.selectedPanel == nil {
            target.selectedPanel = panel
        }
        dock[place.slot] = target
        docks[place.edge] = dock
    }

    /// Makes the docks hold exactly `panels`, each once: a panel no dock
    /// holds goes to the place it starts in, one this build does not know
    /// is dropped, and each slot shows one of its own panels or nothing.
    /// Used on whatever a file or another window handed over.
    public mutating func arrangePanels(_ panels: [(id: String, home: DockPlace)]) {
        let known = Set(panels.map(\.id))
        var seen = Set<String>()
        for edge in DockEdge.allCases {
            guard var dock = docks[edge] else { continue }
            if edge == .bottom, let lower = dock.lower {
                // The bottom dock has one slot.
                dock.panels += lower.panels
                dock.lower = nil
            }
            for slot in DockSlot.allCases {
                var group = dock[slot]
                group.panels = group.panels.filter { known.contains($0) && seen.insert($0).inserted }
                dock[slot] = group
            }
            docks[edge] = dock
        }
        for (id, home) in panels where !seen.contains(id) {
            var dock = docks[home.edge] ?? Dock()
            dock[home.slot].panels.append(id)
            docks[home.edge] = dock
        }
        for edge in DockEdge.allCases {
            guard var dock = docks[edge] else { continue }
            for slot in DockSlot.allCases {
                var group = dock[slot]
                if !group.panels.contains(group.selectedPanel ?? "") { group.selectedPanel = group.panels.first }
                if group.selectedPanel == nil { group.isVisible = false }
                dock[slot] = group
            }
            docks[edge] = dock
        }
    }
}
