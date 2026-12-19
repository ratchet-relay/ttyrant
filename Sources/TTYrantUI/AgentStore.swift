import Foundation
import Observation
import TTYrantKit

/// The app's agents: every pane's Claude session, in every window, as the
/// hooks report it.
@MainActor
@Observable
final class AgentStore {
    private(set) var roster = AgentRoster()
    @ObservationIgnored private var listener: AgentListener?
    /// Whether the user is looking at a pane right now. An agent that comes
    /// to need them there does not call for them.
    @ObservationIgnored var isWatched: (String) -> Bool = { _ in false }
    /// Called when the set of panes whose agent calls for the user changes.
    @ObservationIgnored var onAttentionChange: () -> Void = {}
    /// Called with an agent that has just come to need the user, unwatched.
    @ObservationIgnored var onNeedsUser: (Agent) -> Void = { _ in }

    /// Starts taking the hooks' reports. Without the socket the panes still
    /// work; the agent list only stays empty.
    func start(socket: URL) {
        do {
            listener = try AgentListener(path: socket.path) { [weak self] event in
                Task { @MainActor in self?.apply(event) }
            }
        } catch {
            NSLog("Could not listen for Claude's hooks at \(socket.path): \(error)")
        }
    }

    func apply(_ event: AgentEvent, at date: Date = Date()) {
        change { roster in
            let called = roster[event.paneID]?.needsAttention ?? false
            roster.apply(event, at: date)
            guard let agent = roster[event.paneID], agent.needsAttention, !called else { return }
            if isWatched(agent.paneID) {
                roster.markSeen(paneID: agent.paneID)
            } else {
                onNeedsUser(agent)
            }
        }
    }

    /// The user is looking at a pane.
    func seen(pane: String) {
        guard roster[pane]?.needsAttention == true else { return }
        change { $0.markSeen(paneID: pane) }
    }

    private func change(_ body: (inout AgentRoster) -> Void) {
        var changed = roster
        body(&changed)
        guard changed != roster else { return }
        let calling = roster.needingAttention
        roster = changed
        if changed.needingAttention != calling { onAttentionChange() }
    }

    func stop() {
        listener?.stop()
        listener = nil
    }

    /// The pane's shell is back at a prompt, so no Claude runs in it.
    func forget(pane: PaneID) {
        change { $0.remove(paneID: pane.rawValue.uuidString) }
    }

    /// Drops the agents of panes that are gone.
    func keep(only panes: Set<PaneID>) {
        let live = Set(panes.map(\.rawValue.uuidString))
        change { roster in
            for agent in roster.agents where !live.contains(agent.paneID) {
                roster.remove(paneID: agent.paneID)
            }
        }
    }
}
