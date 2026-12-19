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
        roster.apply(event, at: date)
    }

    func stop() {
        listener?.stop()
        listener = nil
    }

    /// The pane's shell is back at a prompt, so no Claude runs in it.
    func forget(pane: PaneID) {
        guard roster[pane.rawValue.uuidString] != nil else { return }
        roster.remove(paneID: pane.rawValue.uuidString)
    }

    /// Drops the agents of panes that are gone.
    func keep(only panes: Set<PaneID>) {
        let live = Set(panes.map(\.rawValue.uuidString))
        for agent in roster.agents where !live.contains(agent.paneID) {
            roster.remove(paneID: agent.paneID)
        }
    }
}
