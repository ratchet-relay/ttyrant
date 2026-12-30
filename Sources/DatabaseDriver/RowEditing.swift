import Foundation

/// Whether the rows of a result can be changed where they are shown.
public enum RowEditability: Equatable, Sendable {
    case editable(EditableRows)
    /// Why not, to go after `Read-only: `.
    case readOnly(String)
}

/// The table a result's rows are in, and how each row is found there.
public struct EditableRows: Equatable, Sendable {
    /// A column of the table that the result shows.
    public struct Column: Equatable, Sendable {
        public var name: String
        /// The type as `TableDescription` has it.
        public var type: String
        public var isNullable: Bool
        /// The server numbers a new row with it when it is given no value.
        public var isNumbered: Bool
        /// Why it takes no value, to go after `Read-only: `; nil when it does.
        public var readOnlyReason: String?

        public init(
            name: String, type: String, isNullable: Bool = true, isNumbered: Bool = false, readOnlyReason: String? = nil
        ) {
            self.name = name
            self.type = type
            self.isNullable = isNullable
            self.isNumbered = isNumbered
            self.readOnlyReason = readOnlyReason
        }
    }

    public var table: CatalogObject
    /// For each column of the result, the table's own; nil for one that is
    /// computed by the query, which cannot be edited.
    public var columns: [Column?]
    /// The places in `columns` of the key that tells the rows apart.
    public var key: [Int]
    /// The columns a new row needs a value for that the result does not
    /// show: while there are any, no row can be added.
    public var missingFromNewRows: [String]

    public init(table: CatalogObject, columns: [Column?], key: [Int], missingFromNewRows: [String] = []) {
        self.table = table
        self.columns = columns
        self.key = key
        self.missingFromNewRows = missingFromNewRows
    }

    /// The key of a row of the result.
    public func key(of row: [String?]) -> [String?] { key.map { row.indices.contains($0) ? row[$0] : nil } }
}

/// One row changed, added or deleted, but not saved yet.
public enum RowChange: Equatable, Sendable {
    public struct Value: Equatable, Sendable {
        /// The column's place in the result.
        public var column: Int
        /// What was typed; nil is NULL.
        public var text: String?

        public init(_ column: Int, _ text: String?) {
            self.column = column
            self.text = text
        }
    }

    /// `row` is the whole row as the result has it.
    case update(row: [String?], values: [Value])
    case delete(row: [String?])
    /// A column that is not in `values` gets its default.
    case insert(values: [Value])
}

/// The statements that save some changes: what a review shows is what runs.
public struct RowScript: Equatable, Sendable {
    public struct Statement: Equatable, Sendable {
        public var sql: String
        /// The place of the change it makes among `changes`.
        public var change: Int
        /// What the key will be, as SQL: nil for a column the server fills in.
        package var key: [String?]
    }

    /// Reads a row and holds on to it, to compare it with what was shown.
    package struct Lock: Equatable, Sendable {
        package var sql: String
        package var shown: [String?]
        package var change: Int
    }

    public let rows: EditableRows
    public let changes: [RowChange]
    /// In the order they run: deletes first, so that a value can go from a
    /// deleted row to another, and new rows last.
    public let statements: [Statement]
    package let locks: [Lock]
    /// How the session read text when the statements were written. They run
    /// only in one that reads it so too.
    package let session: [String]
}

/// What the server made of the changes.
public struct SavedRows: Equatable, Sendable {
    /// For each change, the key its row has now, as a result shows it. Nil
    /// for a deleted row, and where the server does not tell a new row's.
    public var keys: [[String?]?]

    public init(keys: [[String?]?]) { self.keys = keys }
}

/// Why changes were not saved. None of them was, but for `mayBeSaved`.
public struct RowSaveError: Error, Equatable, Sendable, CustomStringConvertible {
    /// The place of the change that could not be made; nil when it was none
    /// of them in particular.
    public var change: Int?
    public var error: DatabaseError
    /// The transaction the user had open is gone, with all it had done.
    public var endedTransaction = false
    /// The connection was lost while the changes were committed: whether the
    /// server did is not known.
    public var mayBeSaved = false

    public init(change: Int? = nil, _ error: DatabaseError) {
        self.change = change
        self.error = error
    }

    init(change: Int, _ message: String) {
        self.init(change: change, DatabaseError(kind: .query, message: message))
    }

    public var description: String { error.message }
}

extension DatabaseConnection {
    public func editability(of result: QueryResult) async throws -> RowEditability {
        .readOnly("rows cannot be edited here")
    }
    public func script(for changes: [RowChange], in rows: EditableRows) async throws -> RowScript { throw Self.cannotEdit }
    public func save(_ script: RowScript) async throws -> SavedRows { throw Self.cannotEdit }
    private static var cannotEdit: RowSaveError {
        RowSaveError(DatabaseError(kind: .query, message: "Rows cannot be edited here."))
    }
}

// MARK: - For drivers

extension EditableRows {
    /// Whether the rows of a result can be edited, from what its table is
    /// made of. `names` has the table's column behind each one of the result.
    /// `isExact` says whether a value of a type is found again by what the
    /// server prints of it.
    package static func editability(
        of table: CatalogObject, _ description: TableDescription, names: [String?], isExact: (_ type: String) -> Bool
    ) -> RowEditability {
        let made = Dictionary(description.columns.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        var seen: Set<String> = []
        let columns = names.map { name -> Column? in
            guard let name, let column = made[name] else { return nil }
            var reason: String?
            var isNumbered = false
            switch column.generation {
            case .expression: reason = "“\(name)” is computed by the table"
            case .identity(let always):
                isNumbered = true
                if always { reason = "“\(name)” is always numbered by the server" }
            case .autoIncrement: isNumbered = true
            case nil: break
            }
            if !seen.insert(name).inserted { reason = "“\(name)” is in the result twice" }
            return Column(
                name: name, type: column.type, isNullable: column.isNullable, isNumbered: isNumbered, readOnlyReason: reason)
        }

        let indexes = description.indexes.compactMap { index -> [String]? in
            guard index.isUnique, index.isInUse, index.predicate == nil else { return nil }
            let parts = index.parts.compactMap { part -> String? in
                guard case .column(let column) = part.term, part.prefixLength == nil else { return nil }
                return column
            }
            return parts.count == index.parts.count ? parts : nil
        }
        let keys = ([description.primaryKey?.columns].compactMap { $0 } + description.uniqueConstraints.map(\.columns) + indexes)
            .filter { !$0.isEmpty && $0.allSatisfy { made[$0]?.isNullable == false } }
        guard let first = keys.first else {
            return .readOnly("“\(table.name)” has no primary key or non-null unique key")
        }
        guard let key = keys.first(where: { $0.allSatisfy { name in seen.contains(name) && isExact(made[name]?.type ?? "") } })
        else {
            let missing = first.filter { !seen.contains($0) }.map { "“\($0)”" }
            guard missing.isEmpty else {
                return .readOnly("add \(missing.formatted(.list(type: .and).locale(Locale(identifier: "en_US")))) to the query to edit these rows")
            }
            return .readOnly("the key of “\(table.name)” has a type whose values are rounded")
        }
        return .editable(
            EditableRows(
                table: table, columns: columns,
                key: key.compactMap { name in columns.firstIndex { $0?.name == name } },
                missingFromNewRows: description.columns.filter {
                    !$0.isNullable && $0.defaultValue == nil && $0.generation == nil && !seen.contains($0.name)
                }.map(\.name)))
    }
}

/// What one kind of database writes in its own way in these statements.
package struct RowSyntax: Sendable {
    package var dialect: SQLDialect
    /// A value for a column as SQL, whatever was typed. Throws a sentence
    /// where the server would take it for something else.
    package var literal: @Sendable (_ text: String, _ column: EditableRows.Column) throws -> String
    /// The query that reads the row a condition finds, and locks it.
    package var lock: @Sendable (_ columns: String, _ table: String, _ condition: String) -> String
    /// What an INSERT says after the table's name to give a row all its defaults.
    package var rowOfDefaults: String
    /// Whether `RETURNING` gives the key of a written row.
    package var returnsKeys: Bool

    package init(
        dialect: SQLDialect, rowOfDefaults: String, returnsKeys: Bool,
        lock: @escaping @Sendable (String, String, String) -> String,
        literal: @escaping @Sendable (String, EditableRows.Column) throws -> String
    ) {
        self.dialect = dialect
        self.rowOfDefaults = rowOfDefaults
        self.returnsKeys = returnsKeys
        self.lock = lock
        self.literal = literal
    }

    package struct BadValue: Error {
        package var message: String
        package init(_ message: String) { self.message = message }
    }

    /// Digits, with a sign or without: what no server rounds.
    package static func isWholeNumber(_ text: String) -> Bool {
        text.wholeMatch(of: /[+-]?[0-9]+/) != nil
    }

    /// A number that is safe to write without quotes. Not `isPlainNumber`,
    /// which is for what a server printed: it takes `--` as well.
    package static func isNumber(_ text: String) -> Bool {
        text.wholeMatch(of: /-?[0-9]+(\.[0-9]+)?([eE][+-]?[0-9]+)?/) != nil
    }

    package func script(for changes: [RowChange], in rows: EditableRows, session: [String]) throws -> RowScript {
        let table = ([rows.table.schema, rows.table.name] as [String?]).compactMap { $0 }.map(dialect.identifier)
            .joined(separator: ".")
        let shown = rows.columns.indices.filter { rows.columns[$0] != nil }
        let shownNames = shown.map { dialect.identifier(rows.columns[$0]?.name ?? "") }.joined(separator: ", ")
        let keyNames = rows.key.map { dialect.identifier(rows.columns[$0]?.name ?? "") }

        func literal(_ text: String?, _ column: EditableRows.Column, _ change: Int) throws -> String {
            guard let text else { return "NULL" }
            do {
                return try self.literal(text, column)
            } catch let error as BadValue {
                throw RowSaveError(change: change, "\(column.name): \(error.message)")
            }
        }
        /// Each column once, with what it is set to.
        func assignments(_ values: [RowChange.Value], _ change: Int) throws -> [(place: Int, name: String, value: String)] {
            var places: Set<Int> = []
            return try values.map { value in
                guard rows.columns.indices.contains(value.column), let column = rows.columns[value.column] else {
                    throw RowSaveError(change: change, "A column of the query's own cannot be edited.")
                }
                if let reason = column.readOnlyReason {
                    throw RowSaveError(change: change, "\(column.name) cannot be edited: \(reason).")
                }
                guard places.insert(value.column).inserted else {
                    throw RowSaveError(change: change, "\(column.name) is set twice.")
                }
                return (value.column, dialect.identifier(column.name), try literal(value.text, column, change))
            }
        }
        /// The row's key as SQL. A row without one is found by nothing.
        func key(of row: [String?], _ change: Int) throws -> [String] {
            guard !rows.key.isEmpty, row.count == rows.columns.count else {
                throw RowSaveError(change: change, "The row has no key.")
            }
            return try rows.key.map { place in
                guard let column = rows.columns[place], let text = row[place] else {
                    throw RowSaveError(change: change, "The row has no key.")
                }
                return try literal(text, column, change)
            }
        }
        func condition(_ key: [String]) -> String {
            zip(keyNames, key).map { "\($0) = \($1)" }.joined(separator: " AND ")
        }

        var locks: [RowScript.Lock] = []
        var deletes: [RowScript.Statement] = []
        var updates: [RowScript.Statement] = []
        var inserts: [RowScript.Statement] = []
        let returning = returnsKeys ? " RETURNING " + keyNames.joined(separator: ", ") : ""
        for (place, change) in changes.enumerated() {
            func lockRow(_ row: [String?], _ key: [String]) {
                locks.append(.init(sql: lock(shownNames, table, condition(key)), shown: shown.map { row[$0] }, change: place))
            }
            switch change {
            case .delete(let row):
                let key = try key(of: row, place)
                lockRow(row, key)
                deletes.append(.init(sql: "DELETE FROM \(table) WHERE \(condition(key))", change: place, key: key))
            case .update(let row, let values):
                let key = try key(of: row, place)
                // One put back to what it was changes nothing.
                let set = try assignments(values.filter { !row.indices.contains($0.column) || row[$0.column] != $0.text }, place)
                guard !set.isEmpty else { continue }
                lockRow(row, key)
                let newKey = zip(rows.key, key).map { place, old in set.first { $0.place == place }?.value ?? old }
                let list = set.map { "\($0.name) = \($0.value)" }.joined(separator: ", ")
                updates.append(
                    .init(sql: "UPDATE \(table) SET \(list) WHERE \(condition(key))\(returning)", change: place, key: newKey))
            case .insert(let values):
                guard rows.missingFromNewRows.isEmpty else {
                    throw RowSaveError(
                        change: place, "A new row needs \(rows.missingFromNewRows.joined(separator: ", ")), which the query does not show.")
                }
                let set = try assignments(values, place)
                let row =
                    set.isEmpty
                    ? rowOfDefaults
                    : "(\(set.map(\.name).joined(separator: ", "))) VALUES (\(set.map(\.value).joined(separator: ", ")))"
                inserts.append(
                    .init(
                        sql: "INSERT INTO \(table) \(row)\(returning)", change: place,
                        key: rows.key.map { key in set.first { $0.place == key }.flatMap { $0.value == "NULL" ? nil : $0.value } }))
            }
        }
        return RowScript(rows: rows, changes: changes, statements: deletes + updates + inserts, locks: locks, session: session)
    }
}

/// A connection as it saves changes, on its own thread.
package protocol RowWriter {
    /// Starts a transaction, or in the user's own a savepoint. True when the
    /// transaction is ours to end. Throws where neither can be.
    func begin() throws -> Bool
    func read(_ sql: String) throws -> [[String?]]
    /// Runs one statement, which has to change one row, and gives the row's
    /// key as the server has it now, where that can be told.
    func write(_ statement: RowScript.Statement, in rows: EditableRows) throws -> [String?]?
    /// Not to be stopped once it is sent.
    func commit() throws
    /// Lets go of the savepoint, keeping what was done since.
    func keep() throws
    /// Undoes what was done since `begin`. False when it could not go back
    /// to the savepoint, as the user's transaction is gone.
    func undo(isOurs: Bool) -> Bool
    /// Throws when the user has asked to stop.
    func checkCanceled() throws
}

extension RowWriter {
    /// Saves all the changes or none. Every row is locked and compared before
    /// the first one is written, so none is compared with what we did ourselves.
    package func save(_ script: RowScript) throws -> SavedRows {
        guard !script.statements.isEmpty else { return SavedRows(keys: script.changes.map { _ in nil }) }
        let isOurs: Bool
        do { isOurs = try begin() } catch let error as DatabaseError { throw RowSaveError(error) }

        var change: Int?
        var isCommitting = false
        do {
            for lock in script.locks {
                change = lock.change
                try checkCanceled()
                let found = try read(lock.sql)
                guard let row = found.first else {
                    throw DatabaseError(kind: .query, message: "The row is no longer there. Nothing was saved.")
                }
                guard found.count == 1 else {
                    throw DatabaseError(kind: .query, message: "The key finds \(found.count) rows, not one. Nothing was saved.")
                }
                guard row == lock.shown else {
                    throw DatabaseError(kind: .query, message: "The row has changed since the query ran. Nothing was saved.")
                }
            }
            var keys: [[String?]?] = script.changes.map { change in
                if case .update(let row, _) = change { script.rows.key(of: row) } else { nil }
            }
            for statement in script.statements {
                change = statement.change
                try checkCanceled()
                let key = try write(statement, in: script.rows)
                if case .delete = script.changes[statement.change] { continue }
                keys[statement.change] = key
            }
            change = nil
            try checkCanceled()
            isCommitting = isOurs
            if isOurs { try commit() } else { try keep() }
            return SavedRows(keys: keys)
        } catch let error as DatabaseError {
            var failure = RowSaveError(change: change, error)
            failure.mayBeSaved = isCommitting && error.kind == .connection
            let isBack = undo(isOurs: isOurs)
            failure.endedTransaction = !isOurs && !isBack
            throw failure
        }
    }
}
