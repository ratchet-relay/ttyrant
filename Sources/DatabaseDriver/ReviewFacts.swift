// What a review by Claude is told of a database. Everything here is copied
// field by field from what a driver gives, so what a driver adds later stays
// out until someone adds it here. No field may hold a value from a row.

/// A table as a review sees it.
public struct ReviewTable: Codable, Equatable, Sendable {
    public struct Column: Codable, Equatable, Sendable {
        public var name: String
        public var type: String
        public var isNullable: Bool
        public var defaultValue: String?
        /// The expression it is computed from.
        public var expression: String?
        /// Whether the server numbers it.
        public var isNumbered: Bool
    }

    public struct Key: Codable, Equatable, Sendable {
        public var name: String
        public var columns: [String]
    }

    public struct ForeignKey: Codable, Equatable, Sendable {
        public var name: String
        public var columns: [String]
        public var referencedSchema: String?
        public var referencedTable: String
        public var referencedColumns: [String]
        public var onDelete: String
        public var onUpdate: String
    }

    public struct Index: Codable, Equatable, Sendable {
        public var name: String
        /// Columns and expressions, each with `DESC` where it is descending
        /// and with its length where only the start of it is indexed.
        public var parts: [String]
        public var includedColumns: [String]
        public var isUnique: Bool
        public var method: String
        public var predicate: String?
        /// As in `TableDescription.Index`.
        public var isInUse: Bool
    }

    public struct Check: Codable, Equatable, Sendable {
        public var name: String
        public var expression: String
        public var isEnforced: Bool
    }

    /// The name of the saved connection it was read from.
    public var connection: String
    public var schema: String?
    public var name: String
    public var columns: [Column]
    public var primaryKey: Key?
    public var uniqueConstraints: [Key]
    public var foreignKeys: [ForeignKey]
    public var indexes: [Index]
    public var checks: [Check]
    /// Their names only: a trigger's code is not for a review.
    public var triggers: [String]
    /// As in `TableStatistics`.
    public var rowCount: Int?
    public var bytes: Int?

    public init(
        connection: String, table: CatalogObject, description: TableDescription, statistics: TableStatistics
    ) {
        self.connection = connection
        schema = table.schema
        name = table.name
        columns = description.columns.map { column in
            var expression: String?
            var isNumbered = false
            switch column.generation {
            case .expression(let text, isStored: _): expression = text
            case .identity, .autoIncrement: isNumbered = true
            case nil: break
            }
            return Column(
                name: column.name, type: column.type, isNullable: column.isNullable,
                defaultValue: column.defaultValue, expression: expression, isNumbered: isNumbered)
        }
        primaryKey = description.primaryKey.map { Key(name: $0.name, columns: $0.columns) }
        uniqueConstraints = description.uniqueConstraints.map { Key(name: $0.name, columns: $0.columns) }
        foreignKeys = description.foreignKeys.map {
            ForeignKey(
                name: $0.name, columns: $0.columns, referencedSchema: $0.referencedSchema,
                referencedTable: $0.referencedTable, referencedColumns: $0.referencedColumns,
                onDelete: $0.onDelete, onUpdate: $0.onUpdate)
        }
        indexes = description.indexes.map { index in
            Index(
                name: index.name, parts: index.parts.map(Self.text), includedColumns: index.includedColumns,
                isUnique: index.isUnique, method: index.method, predicate: index.predicate,
                isInUse: index.isInUse)
        }
        checks = description.checks.map { Check(name: $0.name, expression: $0.expression, isEnforced: $0.isEnforced) }
        triggers = description.triggers.map(\.name)
        rowCount = statistics.rowCount
        bytes = statistics.bytes
    }

    private static func text(_ part: TableDescription.Index.Part) -> String {
        let term =
            switch part.term {
            case .column(let name): name
            case .expression(let text): "(\(text))"
            }
        return term + (part.prefixLength.map { "(\($0))" } ?? "") + (part.isDescending ? " DESC" : "")
    }
}

/// A plan as a review sees it: without the server's own words, which can hold
/// values from rows. The estimates stay, and they do tell a little of how
/// common a value is.
public struct ReviewPlan: Codable, Equatable, Sendable {
    public struct Step: Codable, Equatable, Sendable {
        public var role: QueryPlan.Step.Role
        public var schema: String?
        public var table: String?
        public var index: String?
        public var cost: Double?
        public var rowCount: Double?
        public var steps: [Step]

        init(_ step: QueryPlan.Step) {
            role = step.role
            schema = step.schema
            table = step.table
            index = step.index
            cost = step.cost
            rowCount = step.rowCount
            steps = step.steps.map(Step.init)
        }
    }

    /// The name of the saved connection it was made on.
    public var connection: String
    public var steps: [Step]
    /// As in `QueryPlan`.
    public var dependsOnValues: Bool

    public init(connection: String, plan: QueryPlan) {
        self.connection = connection
        steps = plan.steps.map(Step.init)
        dependsOnValues = plan.dependsOnValues
    }
}

/// What a review is told when a database refuses. A server's message can
/// quote a row, so it is passed on only when the driver vouches for it.
public struct ReviewError: Error, Codable, Equatable, Sendable {
    /// The name of the saved connection.
    public var connection: String
    public var message: String
    /// The database's own code for it, where the message says what it is. A
    /// function can fail under any code, one made from a row too.
    public var code: String?

    public init(connection: String, _ error: any Error) {
        self.connection = connection
        guard let error = error as? DatabaseError else {
            message = error is CancellationError ? "It was stopped." : "It failed."
            return
        }
        if let known = error.isMessageFreeOfValues ? error.message : error.messageForReview {
            message = known
            code = error.code
        } else {
            message =
                switch error.kind {
                case .connection: "The connection failed."
                case .query: "The database refused it. Its message is left out, as it can hold values from rows."
                case .canceled: "It was stopped."
                }
        }
    }
}
