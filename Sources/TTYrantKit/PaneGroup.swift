import Foundation

/// A workspace as a list of agents shows it: what it is called and marked
/// with, and its tabs' panes in order, by the names agents know them by.
public struct PaneGroup: Equatable, Sendable, Identifiable {
    public struct Tab: Equatable, Sendable {
        public let id: TabID
        public let panes: [String]

        public init(id: TabID, panes: [String]) {
            self.id = id
            self.panes = panes
        }
    }

    public let id: WorkspaceID
    /// Which of the app's windows has it, counted in their order.
    public var window: Int
    public var title: String
    public var color: WorkspaceColor?
    public var symbol: String?
    public var tabs: [Tab]

    public init(
        id: WorkspaceID, window: Int = 0, title: String, color: WorkspaceColor? = nil, symbol: String? = nil,
        tabs: [Tab]
    ) {
        self.id = id
        self.window = window
        self.title = title
        self.color = color
        self.symbol = symbol
        self.tabs = tabs
    }

    public var panes: [String] { tabs.flatMap(\.panes) }
}

extension WindowLayout {
    /// The workspaces as groups of panes, for the window at `window`.
    public func paneGroups(window: Int = 0) -> [PaneGroup] {
        workspaces.map { workspace in
            PaneGroup(
                id: workspace.id, window: window, title: workspace.title, color: workspace.color,
                symbol: workspace.symbol,
                tabs: workspace.tabs.map { PaneGroup.Tab(id: $0.id, panes: $0.panes.map(\.rawValue.uuidString)) })
        }
    }
}

/// The agents of one workspace, in the list's order.
public struct AgentSection: Equatable, Sendable, Identifiable {
    /// Nil for the agents whose panes no workspace has.
    public var group: PaneGroup?
    public var agents: [Agent]

    public var id: WorkspaceID? { group?.id }
}

extension AgentRoster {
    /// The agents by workspace, in the groups' order; a workspace with no
    /// agent is left out, and agents whose panes no group has come last.
    public func sections(in groups: [PaneGroup]) -> [AgentSection] {
        var left = agents
        var sections: [AgentSection] = []
        for group in groups {
            let panes = Set(group.panes)
            let held = left.filter { panes.contains($0.paneID) }
            guard !held.isEmpty else { continue }
            left.removeAll { panes.contains($0.paneID) }
            sections.append(AgentSection(group: group, agents: held))
        }
        if !left.isEmpty { sections.append(AgentSection(group: nil, agents: left)) }
        return sections
    }
}

/// A tab to move: to which workspace, and where among its tabs once the tab
/// is out of them.
public struct TabMove: Equatable, Sendable {
    public var tab: TabID
    public var workspace: WorkspaceID
    public var index: Int

    public init(tab: TabID, workspace: WorkspaceID, index: Int) {
        self.tab = tab
        self.workspace = workspace
        self.index = index
    }
}

extension Array where Element == PaneGroup {
    /// The group that has a pane.
    public func group(holding pane: String) -> PaneGroup? {
        first { $0.tabs.contains { $0.panes.contains(pane) } }
    }

    /// The panes that share a tab with `pane`, itself among them.
    public func tabmates(of pane: String) -> [String] {
        lazy.flatMap(\.tabs).first { $0.panes.contains(pane) }?.panes ?? []
    }

    /// The move that puts the tab holding `pane` right before or right after
    /// the tab holding `other`, in that tab's workspace. Nil when either
    /// pane is unknown, both are in one tab, they are in different windows,
    /// or the tab is there already.
    public func move(ofTabHolding pane: String, beside other: String, after: Bool) -> TabMove? {
        guard let home = group(holding: pane), let target = group(holding: other), home.window == target.window,
            let tab = home.tabs.first(where: { $0.panes.contains(pane) }),
            let anchor = target.tabs.first(where: { $0.panes.contains(other) }), tab.id != anchor.id
        else { return nil }
        let rest = target.tabs.filter { $0.id != tab.id }
        guard let position = rest.firstIndex(where: { $0.id == anchor.id }) else { return nil }
        let index = position + (after ? 1 : 0)
        if home.id == target.id, target.tabs.firstIndex(where: { $0.id == tab.id }) == index { return nil }
        return TabMove(tab: tab.id, workspace: target.id, index: index)
    }
}
