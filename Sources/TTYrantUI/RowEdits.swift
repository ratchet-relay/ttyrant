import DatabaseDriver
import Foundation

/// The rows of a result as the user has changed them, none of it saved yet.
/// Rows are counted as the grid shows them: the result's own, then the new.
struct RowEdits: Equatable {
    enum Value: Equatable {
        case text(String)
        case null
        /// Only in a new row: what the table gives a column that is left out.
        case standard

        init(_ text: String?) { self = text.map(Value.text) ?? .null }

        /// Byte for byte, as the database compares: to Swift, an accent
        /// written in two ways is one string.
        static func == (one: Value, other: Value) -> Bool {
            switch (one, other) {
            case (.text(let one), .text(let other)): one.utf8.elementsEqual(other.utf8)
            case (.null, .null), (.standard, .standard): true
            default: false
            }
        }
    }

    enum RowState { case same, changed, deleted, added }

    let table: EditableRows
    private let shown: [[String?]]
    private struct Changes: Equatable {
        /// Those of a row that is to be deleted wait here in case it is kept after all.
        var changed: [Int: [Int: Value]] = [:]
        var deleted: Set<Int> = []
        var added: [[Int: Value]] = []
    }
    private var now = Changes()
    /// As they were before each step, to undo and redo it.
    private var past: [Changes] = []
    private var future: [Changes] = []
    /// Why nothing can be changed or saved any more, to go after `Read-only: `.
    var lock: String?

    init(_ result: QueryResult, _ table: EditableRows) {
        self.table = table
        shown = result.rows
    }

    var rowCount: Int { shown.count + now.added.count }
    /// How many rows would be written.
    var count: Int { now.deleted.union(now.changed.keys).count + now.added.count }
    var isEmpty: Bool { count == 0 }

    func state(of row: Int) -> RowState {
        if row >= shown.count { return .added }
        if now.deleted.contains(row) { return .deleted }
        return now.changed[row] == nil ? .same : .changed
    }

    func value(row: Int, column: Int) -> Value {
        if row >= shown.count { return now.added[row - shown.count][column] ?? .standard }
        if now.deleted.contains(row) { return Value(shown[row][column]) }
        return now.changed[row]?[column] ?? Value(shown[row][column])
    }

    func isChanged(row: Int, column: Int) -> Bool {
        row < shown.count ? now.changed[row]?[column] != nil : now.added[row - shown.count][column] != nil
    }

    /// Why a value cannot be changed, to go after `Read-only: `; nil when it can.
    func refusal(row: Int, column: Int) -> String? {
        if let lock { return lock }
        if state(of: row) == .deleted { return "the row is to be deleted" }
        guard table.columns.indices.contains(column), let known = table.columns[column] else {
            return "the query computes this column"
        }
        return known.readOnlyReason
    }

    /// Why no row can be added, as a sentence; nil when one can.
    var refusalToAdd: String? {
        if let lock { return "Read-only: \(lock)" }
        guard !table.missingFromNewRows.isEmpty else { return nil }
        let names = table.missingFromNewRows.map { "“\($0)”" }.formatted(.list(type: .and).locale(Locale(identifier: "en_US")))
        return "Add \(names) to the query to add rows"
    }

    func isNullable(_ column: Int) -> Bool {
        table.columns.indices.contains(column) && table.columns[column]?.isNullable == true
    }

    /// One put back to what the result has is no change.
    mutating func set(_ value: Value, row: Int, column: Int) {
        guard refusal(row: row, column: column) == nil else { return }
        if row >= shown.count {
            now.added[row - shown.count][column] = value == .standard ? nil : value
            return
        }
        guard value != .standard else { return }
        now.changed[row, default: [:]][column] = value == Value(shown[row][column]) ? nil : value
        if now.changed[row]?.isEmpty == true { now.changed[row] = nil }
    }

    /// Adds a row of defaults, and gives its place.
    mutating func add() -> Int? {
        guard refusalToAdd == nil else { return nil }
        now.added.append([:])
        return rowCount - 1
    }

    /// Marks rows to be deleted. A new one just goes.
    mutating func delete(_ rows: IndexSet) {
        guard lock == nil else { return }
        for row in rows.reversed() where row < rowCount {
            if row >= shown.count {
                now.added.remove(at: row - shown.count)
            } else {
                now.deleted.insert(row)
            }
        }
    }

    /// Takes back that rows are to be deleted: they are as they were before.
    mutating func keep(_ rows: IndexSet) { now.deleted.subtract(rows) }

    /// Puts rows back to what the result has. A new one goes.
    mutating func restore(_ rows: IndexSet) {
        for row in rows.reversed() where row < rowCount {
            if row >= shown.count {
                now.added.remove(at: row - shown.count)
            } else {
                now.changed[row] = nil
                now.deleted.remove(row)
            }
        }
    }

    // MARK: Undo

    /// Does something to the rows as one step to undo. False when that changed nothing.
    mutating func step(_ body: (inout RowEdits) -> Void) -> Bool {
        let before = now
        body(&self)
        guard now != before else { return false }
        past.append(before)
        future = []
        return true
    }

    var canUndo: Bool { lock == nil && !past.isEmpty }
    var canRedo: Bool { lock == nil && !future.isEmpty }

    /// Takes the last step back, and gives the rows it was about that are
    /// still there. Nil when there is none.
    mutating func undo() -> IndexSet? {
        guard canUndo, let other = past.popLast() else { return nil }
        future.append(now)
        return go(to: other)
    }

    mutating func redo() -> IndexSet? {
        guard canRedo, let other = future.popLast() else { return nil }
        past.append(now)
        return go(to: other)
    }

    private mutating func go(to other: Changes) -> IndexSet {
        let old = now
        now = other
        var rows = IndexSet(old.deleted.symmetricDifference(now.deleted))
        for row in Set(old.changed.keys).union(now.changed.keys) where old.changed[row] != now.changed[row] { rows.insert(row) }
        for case .insert(let place, _, _) in now.added.difference(from: old.added) { rows.insert(shown.count + place) }
        return rows
    }

    /// What a question says of changes that are about to go.
    static func fate(mayBeSaved: Bool) -> String {
        mayBeSaved
            ? "They may be saved already: the connection was lost while saving. See what the table has before you make them again."
            : "They were not saved to the database."
    }

    /// What the driver is to write, and the row of the grid each is of.
    var changes: (changes: [RowChange], rows: [Int]) {
        func values(_ set: [Int: Value]) -> [RowChange.Value] {
            set.sorted { $0.key < $1.key }.compactMap { column, value in
                switch value {
                case .text(let text): .init(column, text)
                case .null: .init(column, nil)
                case .standard: nil
                }
            }
        }
        var changes: [RowChange] = []
        var rows: [Int] = []
        for row in now.deleted.union(now.changed.keys).sorted() {
            changes.append(
                now.deleted.contains(row) ? .delete(row: shown[row]) : .update(row: shown[row], values: values(now.changed[row] ?? [:])))
            rows.append(row)
        }
        for (place, row) in now.added.enumerated() {
            changes.append(.insert(values: values(row)))
            rows.append(shown.count + place)
        }
        return (changes, rows)
    }

    /// The rows of the result with these keys, and how many keys it has none for.
    func find(_ keys: [[String?]]) -> (rows: IndexSet, missing: Int) {
        func bytes(_ key: [String?]) -> [[UInt8]?] { key.map { $0.map { Array($0.utf8) } } }
        var places: [[[UInt8]?]: [Int]] = [:]
        for (place, row) in shown.enumerated() { places[bytes(table.key(of: row)), default: []].append(place) }
        let found = keys.map { places[bytes($0)] ?? [] }
        return (IndexSet(found.joined()), found.filter(\.isEmpty).count)
    }
}
