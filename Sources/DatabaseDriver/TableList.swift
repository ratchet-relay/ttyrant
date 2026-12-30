import Foundation

/// The tables of one schema, or of a database without schemas, with what the
/// driver says of each to compare them by. Nothing in it comes from a row of
/// a table: it has names, counts, sizes and dates only.
public struct TableList: Equatable, Sendable {
    public struct Column: Equatable, Sendable {
        /// How a column's values are shown and sorted.
        public enum Kind: Equatable, Sendable {
            /// As it is written. A date is text too: written year first, it
            /// sorts as one.
            case text
            /// Digits.
            case number
            /// Digits that are the server's estimate. No value is one the
            /// server does not know yet.
            case estimate
            /// A size, in bytes.
            case bytes
        }

        /// What its header says.
        public var name: String
        public var kind: Kind

        public init(_ name: String, _ kind: Kind = .text) {
            self.name = name
            self.kind = kind
        }
    }

    public struct Row: Equatable, Sendable {
        public var table: CatalogObject
        /// One for each column; nil for what the table does not have, or the
        /// server does not tell.
        public var values: [String?]

        public init(table: CatalogObject, values: [String?]) {
            self.table = table
            self.values = values
        }
    }

    /// What there is beside the table's name, in the order to show it.
    public var columns: [Column]
    public var rows: [Row]

    public init(columns: [Column] = [], rows: [Row] = []) {
        self.columns = columns
        self.rows = rows
    }
}

extension TableList {
    /// The rows in the order of a column, or of the tables' names for nil.
    /// Those without a value are last either way, and those with the same one
    /// are in the order of their names.
    public func sorted(by column: Int?, ascending: Bool) -> [Row] {
        let byName = rows.sorted { Self.isBefore($0.table.name, $1.table.name) }
        guard let column, columns.indices.contains(column) else { return ascending ? byName : byName.reversed() }
        let values = byName.map { $0.values.indices.contains(column) ? $0.values[column] : nil }
        let places: [Int]
        if columns[column].kind == .text {
            places = Self.order(values, ascending, Self.isBefore)
        } else {
            // A `Decimal` has room for every digit of a 64-bit number.
            places = Self.order(values.map { $0.flatMap { Decimal(string: $0) } }, ascending, <)
        }
        return places.map { byName[$0] }
    }

    private static func isBefore(_ one: String, _ other: String) -> Bool {
        one.localizedStandardCompare(other) == .orderedAscending
    }

    private static func order<Value>(
        _ values: [Value?], _ ascending: Bool, _ isBefore: (Value, Value) -> Bool
    ) -> [Int] {
        values.indices.sorted { one, other in
            switch (values[one], values[other]) {
            case (let a?, let b?):
                if ascending ? isBefore(a, b) : isBefore(b, a) { return true }
                if ascending ? isBefore(b, a) : isBefore(a, b) { return false }
                return one < other
            case (.some, nil): return true
            case (nil, .some): return false
            case (nil, nil): return one < other
            }
        }
    }
}
