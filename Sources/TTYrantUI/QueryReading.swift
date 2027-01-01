import DatabaseDriver
import Foundation

// What a query tab reads in the text it runs. A script of megabytes takes a second or more, so a tab does this off the
// main thread.

/// The text of a tab at the key press that runs or explains something in it.
struct QueryReading: Sendable {
    var text: String
    /// The editor's version of that text, to tell whether it was edited since.
    var version: Int
    var selection: NSRange
    /// The whole text, whatever is selected.
    var isAll: Bool
    var dialect: SQLDialect
    var rowLimit: Int
    var maxRows: Int

    /// What to send.
    struct Chosen: Sendable {
        var sql: String
        /// What the text has before it, for pointing at an error.
        var before: String
        /// The statement to flash in the editor, when it was found by the cursor.
        var flashed: NSRange?
        var cap: RowCap
    }

    enum Found: Sendable {
        case chosen(Chosen)
        /// As in `QueryText.AtCursor`.
        case unclear, partOfBatch
        case nothing
    }

    /// The selection, or the statement at the cursor when there is none.
    func find() async -> Found {
        await Task.detached(priority: .userInitiated) { found() }.value
    }

    private func found() -> Found {
        let sql: String
        let offset: Int
        var flashed: NSRange?
        if isAll || selection.length > 0 {
            guard let found = QueryText.toRun(text, selection: isAll ? NSRange() : selection) else { return .nothing }
            (sql, offset) = found
        } else {
            switch QueryText.atCursor(selection.location, in: text, dialect: dialect) {
            case .statement(let found, let start, let range): (sql, offset, flashed) = (found, start, range)
            case .unclear: return .unclear
            case .partOfBatch: return .partOfBatch
            case nil: return .nothing
            }
        }
        return .chosen(Chosen(
            sql: sql, before: (text as NSString).substring(to: offset), flashed: flashed,
            cap: QueryText.rowCap(for: sql, dialect: dialect, rowLimit: rowLimit, maxRows: maxRows)))
    }
}

/// What some SQL may have changed, and the names it wrote before a dot.
struct QueryTraces: Sendable {
    var changes: CatalogChanges
    var qualifiers: [String]

    /// Reads them while the SQL runs. `database` is where the session was before.
    static func read(_ sql: String, database: String?, driver: any DatabaseDriver) -> Task<QueryTraces, Never> {
        Task.detached(priority: .userInitiated) {
            QueryTraces(
                changes: CatalogChanges(sql: sql, database: database, driver: driver),
                qualifiers: QueryText.qualifiers(in: sql, dialect: driver.dialect))
        }
    }
}
