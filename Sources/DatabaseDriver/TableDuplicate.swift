/// A copy to make of a table, beside it. It always has the columns, the
/// primary key, unique constraints, checks, indexes and comments, and
/// counters of its own.
public struct TableDuplicate: Equatable, Sendable {
    /// What a copy has only when asked for.
    public enum Part: String, CaseIterable, Sendable {
        /// The table's own, not those of other tables that point to it.
        case foreignKeys = "Foreign keys"
        case triggers = "Triggers"
        case rowSecurity = "Row security and its policies"
    }

    public var name: String
    /// With its rows, the counters go on from where the original's are.
    public var includesRows: Bool
    public var parts: Set<Part>

    public init(name: String, includesRows: Bool, parts: Set<Part> = []) {
        self.name = name
        self.includesRows = includesRows
        self.parts = parts
    }

    /// The name with a suffix, and a number after that when it is taken:
    /// `orders_copy`, `orders_copy_2`. A long name is cut so that the whole
    /// is at most 63 bytes, which every database here takes.
    public static func freeName(for name: String, suffix: String = "_copy", isTaken: (String) -> Bool) -> String {
        var number = 1
        while true {
            let end = number == 1 ? suffix : "\(suffix)_\(number)"
            var start = name
            while start.utf8.count + end.utf8.count > 63, !start.isEmpty { start.removeLast() }
            if !isTaken(start + end) { return start + end }
            number += 1
        }
    }
}

/// The SQL that makes a copy of a table, each part run whole and in turn on
/// the connection that wrote it.
public struct TableDuplicateScript: Equatable, Sendable {
    /// What the session needs set first; empty for nothing.
    public var setup: String
    /// Makes the table. When it fails, there is none.
    public var create: String
    /// Fills it and adds the rest; empty when `create` did it all.
    public var finish: String
    /// Takes the table away again when `finish` fails.
    public var undo: String

    public init(setup: String = "", create: String, finish: String = "", undo: String = "") {
        self.setup = setup
        self.create = create
        self.finish = finish
        self.undo = undo
    }
}

extension DatabaseConnection {
    public func script(duplicating table: CatalogObject, as copy: TableDuplicate) async throws -> TableDuplicateScript {
        throw DatabaseError(kind: .query, message: "Tables cannot be duplicated here.")
    }
}
