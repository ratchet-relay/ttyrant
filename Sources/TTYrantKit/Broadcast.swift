import Foundation

/// A tab's broadcast bar: a command line apart from the panes, whose input
/// goes to the tab's terminal panes the user picked. Kept while the app
/// runs, never saved: a tab always opens without it.
public struct Broadcast: Equatable, Sendable {
    /// Whether the bar is shown under the tab's panes.
    public var isOpen = false
    /// Keys go to the panes as they are pressed. Otherwise the bar edits a
    /// line, and Return sends it.
    public var isLive = false
    /// The panes left out. Every other pane, a new one too, is sent to.
    public private(set) var excluded: Set<PaneID> = []
    public private(set) var history = LineHistory()

    public init() {}

    public func isTarget(_ pane: PaneID) -> Bool { !excluded.contains(pane) }

    /// The panes of `panes` that input goes to, in their order.
    public func targets(in panes: [PaneID]) -> [PaneID] { panes.filter(isTarget) }

    public mutating func toggle(_ pane: PaneID) {
        if excluded.remove(pane) == nil { excluded.insert(pane) }
    }

    /// Forgets the panes that are gone.
    public mutating func keep(only panes: [PaneID]) {
        excluded.formIntersection(panes)
    }

    public mutating func sent(_ line: String) { history.add(line) }
    public mutating func older(than draft: String) -> String? { history.older(than: draft) }
    public mutating func newer() -> String? { history.newer() }
}

/// The lines sent from a broadcast bar, walked with the arrow keys the way
/// a shell walks its own.
public struct LineHistory: Equatable, Sendable {
    public static let limit = 100
    public private(set) var lines: [String] = []
    /// Where the walk is, while there is one: an index into `lines`.
    private var position: Int?
    /// What was in the field when the walk started, given back at its end.
    private var draft = ""

    public init() {}

    /// Adds a sent line, unless it is blank or the same as the last one,
    /// and ends the walk.
    public mutating func add(_ line: String) {
        position = nil
        guard !line.trimmingCharacters(in: .whitespaces).isEmpty, line != lines.last else { return }
        lines.append(line)
        if lines.count > Self.limit { lines.removeFirst(lines.count - Self.limit) }
    }

    /// The line before the one shown, or nil at the oldest. `draft` is what
    /// the field holds, kept when the walk starts.
    public mutating func older(than draft: String) -> String? {
        let next = (position ?? lines.count) - 1
        guard next >= 0 else { return nil }
        if position == nil { self.draft = draft }
        position = next
        return lines[next]
    }

    /// The line after the one shown, the draft after the newest, or nil
    /// when no walk is going on.
    public mutating func newer() -> String? {
        guard let position else { return nil }
        if position + 1 < lines.count {
            self.position = position + 1
            return lines[position + 1]
        }
        self.position = nil
        return draft
    }
}
