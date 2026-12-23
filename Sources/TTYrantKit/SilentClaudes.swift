import Foundation

/// The panes where Claude runs and none of its hooks has reported. Without
/// the hooks a session is not in the agent list, and nothing says why.
public struct SilentClaudes: Equatable, Sendable {
    /// How long Claude may run before its silence means something. It
    /// reports once it has started, and it starts in a second or two.
    public static let patience: TimeInterval = 20

    /// The panes, in the order given to `look`.
    public private(set) var panes: [String] = []
    private var since: [String: Date] = [:]
    private var heard: Set<String> = []

    public init() {}

    /// Takes the panes that run Claude now, and those whose Claude is known
    /// from its hooks. One heard from once is not silent again while it runs.
    public mutating func look(running: [String], reporting: Set<String>, at date: Date) {
        let now = Set(running)
        since = since.filter { now.contains($0.key) }
        heard = heard.intersection(now).union(reporting.intersection(now))
        for pane in running where since[pane] == nil { since[pane] = date }
        panes = running.filter { pane in
            !heard.contains(pane) && since[pane].map { date.timeIntervalSince($0) >= Self.patience } ?? false
        }
    }
}
