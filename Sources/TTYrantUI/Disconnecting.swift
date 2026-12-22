import AppKit
import TTYrantKit

/// Turning off a saved connection, or one of its databases, or removing it:
/// the query tabs on it close first, in every window, and each is asked about
/// before any of them goes.
@MainActor
struct Disconnecting {
    /// Every window, the one the user is in first.
    var windows: [TerminalWindowController]
    var connection: String
    /// Nil for all of the connection's databases.
    var database: String?
    /// What is turned off, as the user knows it.
    var name: String
    /// What the button of the question says: `Disconnect` or `Remove`.
    var verb = "Disconnect"

    private var tabs: [(window: TerminalWindowController, id: PaneID, pane: QueryPane)] {
        windows.flatMap { window in
            window.queryPanes(on: connection, database: database).map { (window, $0.id, $0.pane) }
        }
    }

    /// Closes the tabs. False, with every one of them still open, when the
    /// user calls it off.
    func closeTabs() async -> Bool {
        guard let first = windows.first else { return true }
        // Its sheet would be left with no tab to go back to.
        if let exporting = tabs.first(where: \.pane.isExporting) {
            exporting.window.show(exporting.id)
            exporting.window.queryPrompts.failed(
                "“\(exporting.pane.title)” is exporting its results.", "Finish or close the export, then try again.")
            return false
        }
        var losses: [String] = []
        for (_, _, pane) in tabs {
            if let loss = await pane.whatClosingLoses() { losses.append(loss) }
        }
        if !losses.isEmpty {
            let detail = losses.joined(separator: "\n") + "\nClosing its tabs ends that."
            guard first.confirm("\(verb) “\(name)”?", detail, verb) else { return false }
        }
        // Looked up again: tabs may have come and gone meanwhile. From here on
        // nothing else runs until they are closed.
        for window in windows {
            let ids = window.queryPanes(on: connection, database: database).map(\.id)
            guard window.offerToSave(ids) else { return false }
        }
        for window in windows {
            window.closeQueryPanes(window.queryPanes(on: connection, database: database).map(\.id))
        }
        return true
    }
}
