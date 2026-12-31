/// Something a server can do to keep a table in shape, which leaves its rows
/// as they are.
public struct TableMaintenance: Equatable, Sendable {
    /// What it is called, such as `Vacuum`.
    public var name: String
    /// Which kind of it this is, where there are several: those that share a
    /// name are offered together.
    public var variant: String?
    /// What of the table it is done to, as the menu says it: `Table`, or `Indexes`.
    public var object: String
    /// The statement up to the table's name.
    public var statement: String
    /// What comes after the name.
    public var end: String
    /// Whether the statement takes the name as a string.
    public var quotesName: Bool
    /// What to tell the user before it runs, for one that keeps others from
    /// the table meanwhile; nil for one that runs without asking.
    public var warning: String?
    /// Whether it can be done to a foreign table.
    public var takesForeignTables: Bool

    public init(
        _ name: String, variant: String? = nil, object: String = "Table", statement: String, end: String = "",
        quotesName: Bool = false, warning: String? = nil, takesForeignTables: Bool = false
    ) {
        self.name = name
        self.variant = variant
        self.object = object
        self.statement = statement
        self.end = end
        self.quotesName = quotesName
        self.warning = warning
        self.takesForeignTables = takesForeignTables
    }

    /// The whole statement, for a table named as the database reads it.
    public func sql(_ table: String) -> String {
        statement + (statement.hasSuffix("(") ? "" : " ") + (quotesName ? "N'" + table.escaping(["'": "''"]) + "'" : table) + end
    }
}

/// Something a server said while it ran a statement.
public struct ServerMessage: Equatable, Sendable {
    public enum Level: Equatable, Sendable {
        case info
        case warning
        /// It left a table out, as the user may not do this to it. The
        /// statement did not fail.
        case denied
        /// It did not do what it was asked, though the statement did not fail.
        case error
    }

    public var level: Level
    public var text: String
    /// Where in the text that was run it points, as `DatabaseError.position` does.
    public var position: Int?
    /// It in a few words, for one that is not to be missed: `Transaction left open`.
    public var notice: String?

    public init(level: Level = .info, text: String, position: Int? = nil, notice: String? = nil) {
        self.level = level
        self.text = text
        self.position = position
        self.notice = notice
    }
}
