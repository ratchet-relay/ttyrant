import Foundation

/// A tab that edits something in a database, such as a table: its edits reach
/// the database only through a review of the SQL.
@MainActor
protocol ReviewedPane: Pane {
    /// What is edited, by its name.
    var editedName: String { get }
    var hasUnappliedEdits: Bool { get }
    /// Shows the statements to the user, who may run them.
    var onReview: (TableDesignReview) -> Void { get set }

    func review()
    /// Whether it is on a saved connection, and in that database of it when
    /// one is given.
    func isOn(_ connection: String, database: String?) -> Bool
}
