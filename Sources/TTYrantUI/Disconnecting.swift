import AppKit
import TTYrantKit

/// Turning off a saved connection, or one of its databases, or removing it:
/// the query, designer and table list tabs on it close first, in every window, and each is
/// asked about before any of them goes.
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

    private var tabs: [(window: TerminalWindowController, id: PaneID, pane: any Pane)] {
        windows.flatMap { window in
            window.databasePanes(on: connection, database: database).map { (window, $0.id, $0.pane) }
        }
    }

    /// Closes the tabs. False, with every one of them still open, when the
    /// user calls it off.
    func closeTabs() async -> Bool {
        guard let first = windows.first else { return true }
        guard !isHeldBySheet() else { return false }
        var losses: [String] = []
        for case let (_, _, pane as QueryPane) in tabs {
            if let loss = await pane.whatClosingLoses() { losses.append(loss) }
        }
        if !losses.isEmpty {
            let detail = losses.joined(separator: "\n") + "\nClosing its tabs ends that."
            guard first.confirm("\(verb) “\(name)”?", detail, verb) else { return false }
        }
        // Looked up again: tabs and sheets may have come and gone meanwhile.
        // From here on nothing else runs until the tabs are closed.
        guard !isHeldBySheet() else { return false }
        for window in windows {
            let ids = window.databasePanes(on: connection, database: database).map(\.id)
            guard window.offerToSave(ids) else { return false }
        }
        for window in windows {
            window.closePanes(window.databasePanes(on: connection, database: database).map(\.id))
        }
        return true
    }

    /// Whether a tab has a sheet open, which would be left with no tab to go
    /// back to. Shows the tab and says so.
    private func isHeldBySheet() -> Bool {
        for (window, id, pane) in tabs {
            if let query = pane as? QueryPane, query.isExporting {
                window.show(id)
                window.queryPrompts.failed(
                    "“\(query.title)” is exporting its results.", "Finish or close the export, then try again.")
                return true
            }
            if let query = pane as? QueryPane, query.isSavingView {
                window.show(id)
                window.queryPrompts.failed("“\(query.title)” is being saved.", "Save or cancel it, then try again.")
                return true
            }
            if let query = pane as? QueryPane, query.isReviewingRows {
                window.show(id)
                window.queryPrompts.failed(
                    "The changed rows of “\(query.title)” are being reviewed.", "Save or cancel them, then try again.")
                return true
            }
            if let edited = pane as? any ReviewedPane, window.reviewedDesign == id {
                window.show(id)
                window.queryPrompts.failed(
                    "The changes to “\(edited.editedName)” are being reviewed.", "Run or cancel them, then try again.")
                return true
            }
        }
        return false
    }
}
