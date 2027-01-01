/// One thing in a database that can be described, defined or dropped, named
/// in full: what `DatabaseConnection.describe` and `ddl` are asked about.
public struct CatalogObject: Hashable, Sendable {
    /// The raw value is the word `CatalogNode.kind` uses.
    public enum Kind: String, Hashable, Sendable {
        case table
        case foreignTable = "foreign table"
        case view
        case materializedView = "materialized view"
        case function
        case procedure

        public var isRoutine: Bool { self == .function || self == .procedure }
    }

    public var kind: Kind
    /// The schema it is in; nil for the one unqualified names land in, and
    /// for a driver without schemas.
    public var schema: String?
    public var name: String
    /// A function's or procedure's arguments, exactly as its `CatalogNode`
    /// gives them: where names are overloaded, they say which one is meant.
    public var signature: String?

    public init(kind: Kind, schema: String? = nil, name: String, signature: String? = nil) {
        self.kind = kind
        self.schema = schema
        self.name = name
        self.signature = signature
    }

    /// What a node of the catalog stands for; nil for a schema or a column.
    public init?(_ node: CatalogNode, schema: String? = nil) {
        guard let kind = Kind(rawValue: node.kind) else { return nil }
        self.init(kind: kind, schema: schema, name: node.name, signature: node.signature)
    }
}

/// What a table is made of. Names are plain, not quoted; types, defaults and
/// expressions are SQL, as the database writes them.
public struct TableDescription: Equatable, Sendable {
    public struct Column: Equatable, Sendable {
        /// Where a column's value comes from when it is not a plain default.
        public enum Generation: Equatable, Sendable {
            /// Computed from other columns.
            case expression(String, isStored: Bool)
            /// `GENERATED ... AS IDENTITY`; `always` refuses a value given.
            case identity(always: Bool)
            /// MySQL's `AUTO_INCREMENT`.
            case autoIncrement
        }

        public var name: String
        public var type: String
        public var isNullable: Bool
        /// The default as an SQL expression, a string in its quotes.
        public var defaultValue: String?
        /// What the default is called where it is a constraint, which is then dropped by that name.
        public var defaultName: String?
        public var generation: Generation?
        /// What an update that does not name the column sets it to: MySQL's
        /// `ON UPDATE CURRENT_TIMESTAMP`.
        public var onUpdate: String?
        /// The collation, where it is not the one the column would get anyway.
        public var collation: String?
        public var comment: String?
        /// What else it is declared with that no field here says, as SQL,
        /// such as MySQL's `INVISIBLE`: kept when the column is changed.
        public var attributes: String?

        public init(
            name: String, type: String, isNullable: Bool = true, defaultValue: String? = nil,
            generation: Generation? = nil, onUpdate: String? = nil, collation: String? = nil, comment: String? = nil,
            attributes: String? = nil, defaultName: String? = nil
        ) {
            self.defaultName = defaultName
            self.name = name
            self.type = type
            self.isNullable = isNullable
            self.defaultValue = defaultValue
            self.generation = generation
            self.onUpdate = onUpdate
            self.collation = collation
            self.comment = comment
            self.attributes = attributes
        }
    }

    /// A primary key or a unique constraint.
    public struct Key: Equatable, Sendable {
        public var name: String
        public var columns: [String]
        /// The constraint in the database's own words, which may say more
        /// (`DEFERRABLE`, `INCLUDE`); nil where the database gives none.
        public var definition: String?
        /// What is said of the constraint. A database that has comments only
        /// on indexes gives it on the key's index instead.
        public var comment: String?

        public init(name: String, columns: [String], definition: String? = nil, comment: String? = nil) {
            self.name = name
            self.columns = columns
            self.comment = comment
            self.definition = definition
        }
    }

    public struct Check: Equatable, Sendable {
        public var name: String
        public var expression: String
        public var isEnforced: Bool
        /// As `Key.definition`.
        public var definition: String?
        public var comment: String?

        public init(
            name: String, expression: String, isEnforced: Bool = true, definition: String? = nil, comment: String? = nil
        ) {
            self.name = name
            self.comment = comment
            self.expression = expression
            self.isEnforced = isEnforced
            self.definition = definition
        }
    }

    public struct ForeignKey: Equatable, Sendable {
        public var name: String
        public var columns: [String]
        /// The schema of the table it points at; in MySQL, its database.
        public var referencedSchema: String?
        public var referencedTable: String
        public var referencedColumns: [String]
        /// `NO ACTION`, `RESTRICT`, `CASCADE`, `SET NULL` or `SET DEFAULT`.
        public var onDelete: String
        public var onUpdate: String
        public var isEnforced: Bool
        /// As `Key.definition`.
        public var definition: String?
        public var comment: String?

        public init(
            name: String, columns: [String], referencedSchema: String? = nil, referencedTable: String,
            referencedColumns: [String], onDelete: String = "NO ACTION", onUpdate: String = "NO ACTION",
            isEnforced: Bool = true, definition: String? = nil, comment: String? = nil
        ) {
            self.isEnforced = isEnforced
            self.comment = comment
            self.name = name
            self.columns = columns
            self.referencedSchema = referencedSchema
            self.referencedTable = referencedTable
            self.referencedColumns = referencedColumns
            self.onDelete = onDelete
            self.onUpdate = onUpdate
            self.definition = definition
        }
    }

    public struct Index: Equatable, Sendable {
        /// One thing the index is ordered by.
        public struct Part: Equatable, Sendable {
            public enum Term: Equatable, Sendable {
                case column(String)
                case expression(String)
            }

            public var term: Term
            public var isDescending: Bool
            /// How much of the column is indexed, where not all of it is (MySQL).
            public var prefixLength: Int?

            public init(_ term: Term, isDescending: Bool = false, prefixLength: Int? = nil) {
                self.term = term
                self.isDescending = isDescending
                self.prefixLength = prefixLength
            }
        }

        public var name: String
        public var parts: [Part]
        /// Columns kept in the index but not ordered by.
        public var includedColumns: [String]
        public var isUnique: Bool
        /// `btree`, `gin`, `fulltext` and so on, in lower case.
        public var method: String
        /// The condition of an index on only some rows.
        public var predicate: String?
        /// The constraint this index enforces, which goes when that does;
        /// nil for an index that stands by itself.
        public var constraint: String?
        public var comment: String?
        /// As `Key.definition`.
        public var definition: String?
        /// As `Column.attributes`.
        public var attributes: String?
        /// Whether the server finds rows with it. Not one that is hidden from
        /// its planner, nor one it did not finish making: that one does not
        /// keep its columns unique either.
        public var isInUse: Bool

        public init(
            name: String, parts: [Part], includedColumns: [String] = [], isUnique: Bool = false, method: String,
            predicate: String? = nil, constraint: String? = nil, comment: String? = nil, definition: String? = nil,
            attributes: String? = nil, isInUse: Bool = true
        ) {
            self.attributes = attributes
            self.isInUse = isInUse
            self.name = name
            self.parts = parts
            self.includedColumns = includedColumns
            self.isUnique = isUnique
            self.method = method
            self.predicate = predicate
            self.constraint = constraint
            self.comment = comment
            self.definition = definition
        }
    }

    public struct Trigger: Equatable, Sendable {
        public var name: String
        /// Its `CREATE TRIGGER` statement.
        public var definition: String
        public var isEnabled: Bool
        /// The function it runs, for a database whose triggers have no body.
        public var function: CatalogObject?
        /// The statement that makes that function, or makes it anew; nil
        /// where there is none to write, as for one an extension brought.
        public var functionDefinition: String?
        /// The other triggers that run that function, on this table or any
        /// other, each as `name on table`: they change when it does.
        public var functionUsers: [String]
        /// What to set in the session before it is made, and after, for it to be as it was, each a statement.
        public var settings: [Setting]
        public var comment: String?

        public struct Setting: Equatable, Sendable {
            public var before: String
            public var after: String

            public init(before: String, after: String) {
                self.before = before
                self.after = after
            }
        }

        public init(
            name: String, definition: String, isEnabled: Bool = true, function: CatalogObject? = nil,
            functionDefinition: String? = nil, functionUsers: [String] = [], settings: [Setting] = [],
            comment: String? = nil
        ) {
            self.settings = settings
            self.comment = comment
            self.functionDefinition = functionDefinition
            self.functionUsers = functionUsers
            self.name = name
            self.definition = definition
            self.isEnabled = isEnabled
            self.function = function
        }
    }

    /// Something said of the whole table that differs from one kind of
    /// database to the next, such as MySQL's engine.
    public struct Option: Equatable, Sendable {
        /// What it is called in code, such as `engine`.
        public var id: String
        /// What the user reads, such as `Engine`.
        public var label: String
        public var value: String

        public init(id: String, label: String, value: String) {
            self.id = id
            self.label = label
            self.value = value
        }
    }

    /// Something the server has on a part of the table, such as a permission on a column, in the driver's own terms.
    public struct Detail: Equatable, Sendable {
        public var kind: String
        /// The name of the part.
        public var part: String
        public var columns: [String]
        public var values: [String: String]

        public init(kind: String, part: String, columns: [String] = [], values: [String: String] = [:]) {
            self.kind = kind
            self.part = part
            self.columns = columns
            self.values = values
        }
    }

    public var columns: [Column]
    public var primaryKey: Key?
    public var uniqueConstraints: [Key]
    public var checks: [Check]
    public var foreignKeys: [ForeignKey]
    /// Every index, those that enforce a constraint included.
    public var indexes: [Index]
    public var triggers: [Trigger]
    public var comment: String?
    public var options: [Option]
    /// What else the driver has to put back when it makes a part again. Nothing shows or edits these.
    public var details: [Detail] = []
    /// Why nothing about the table can be changed here, where that is so.
    public var fixedReason: String?

    public init(
        columns: [Column], primaryKey: Key? = nil, uniqueConstraints: [Key] = [], checks: [Check] = [],
        foreignKeys: [ForeignKey] = [], indexes: [Index] = [], triggers: [Trigger] = [], comment: String? = nil,
        options: [Option] = []
    ) {
        self.columns = columns
        self.primaryKey = primaryKey
        self.uniqueConstraints = uniqueConstraints
        self.checks = checks
        self.foreignKeys = foreignKeys
        self.indexes = indexes
        self.triggers = triggers
        self.comment = comment
        self.options = options
    }
}

/// What a kind of database can do that another cannot, as data, so the app
/// offers only what will work.
public struct DriverCapabilities: Equatable, Sendable {
    /// A word a `TRUNCATE` or `DROP` may end with, or a `REFRESH` may have
    /// before the name.
    public enum Option: String, Equatable, Sendable {
        case restartIdentity = "RESTART IDENTITY"
        case cascade = "CASCADE"
        case concurrently = "CONCURRENTLY"
    }

    /// In the order the statement takes them.
    public var truncateOptions: [Option]
    public var dropOptions: [Option]
    /// Those of `REFRESH MATERIALIZED VIEW`.
    public var refreshOptions: [Option]
    /// What a changed query can be put in place of, by what
    /// `DatabaseConnection.viewDefinition(of:)` gives. Some are dropped and
    /// made again for it: see `ViewDefinition.recreation`.
    public var replaceableKinds: Set<CatalogObject.Kind>
    /// What can be given another name. A connection refuses one that would lose what was granted on it.
    public var renamableKinds: Set<CatalogObject.Kind>
    /// Whether a transaction can take back a `CREATE`, `ALTER` or `DROP`.
    public var hasTransactionalDDL: Bool
    /// Whether `DatabaseDriver.script(for:)` can write its tables.
    public var canDesignTables: Bool
    /// The types a column of which can be an identity column, or MySQL's
    /// `AUTO_INCREMENT`. These sets, and those below, hold a type's first word.
    public var identityTypes: Set<String>
    public var autoIncrementTypes: Set<String>
    /// Those a column of which can be set to the current time by an update.
    public var onUpdateTypes: Set<String>
    /// Those that hold text, and have a collation.
    public var collatedTypes: Set<String>
    /// Types to suggest for a column, the most used first. Others may be typed.
    public var columnTypes: [String]
    /// Less used ones, for completing what is typed.
    public var otherColumnTypes: [String]
    /// The length to give a type typed without one that cannot go without.
    public var neededLengths: [String: Int]
    /// The types not to be written without a length: the server refuses them,
    /// or picks one that loses data, as MySQL's `decimal` does the decimals.
    public var typesNeedingLength: Set<String>
    /// Other names types go by, in lower case, each with the name the
    /// database itself gives: `int8` for `bigint`.
    public var typeAliases: [String: String]
    /// The types that can have a length or a precision, in groups for which
    /// it means the same.
    public var typesWithLength: [Set<String>]
    /// Those that can have a number of decimals too.
    public var typesWithDecimals: Set<String>
    /// What a foreign key can do when the row it points at goes or changes.
    public var foreignKeyActions: [String]
    /// The methods an index can be made with, the usual one first.
    public var indexMethods: [String]
    /// Those that keep their columns in order: only such an index can be unique, or have a column descending.
    public var orderedIndexMethods: Set<String>
    /// Whether an identity column can be made to refuse a value always.
    public var hasIdentityAlways: Bool
    /// Whether a unique index of whole columns is a unique constraint, and
    /// is described as one.
    public var uniqueIndexesAreConstraints: Bool
    /// Whether a trigger can be switched off and left in place.
    public var canDisableTriggers: Bool
    /// Whether a trigger can have a comment.
    public var hasTriggerComments: Bool
    /// Whether a trigger runs a function made apart from it, and has no body
    /// of its own.
    public var triggersRunFunctions: Bool
    /// Whether a function or a procedure can be edited, with
    /// `DatabaseDriver.script(changing:to:)`.
    public var canEditRoutines: Bool
    /// How a function or a procedure is written; nil shows no fields for one.
    public var routineSyntax: RoutineSyntax?
    /// Whether functions can share a name, told apart by their arguments.
    public var hasOverloads: Bool
    /// What a copy of a table can be asked to have; nil where none can be made.
    public var duplicateParts: [TableDuplicate.Part]?
    /// What it can do to keep a table in shape, in the order it is offered.
    public var maintenance: [TableMaintenance]
    /// What a new database can be given, in the order to show it, without the
    /// values, which `DatabaseConnection.databaseChoices()` reads; nil where
    /// databases cannot be made and dropped.
    public var databaseOptions: [ColumnChoices.TableOption]?
    /// What `DatabaseConnection.plan` takes; nil where there are no plans.
    public var planning: PlanSupport?
    /// Whether `DatabaseConnection.statistics(of:)` answers.
    public var hasTableStatistics: Bool
    /// Whether `DatabaseConnection.tables(inSchema:)` answers.
    public var hasTableList: Bool
    /// Whether `DatabaseConnection.catalog()` answers. Without it nothing connects just to read names.
    public var hasCatalog: Bool
    /// Whether `DatabaseConnection.setSchema` can choose where names without a schema land.
    public var canSetSchema: Bool
    /// Whether `DatabaseConnection.editability(of:)` clears the warnings and
    /// row counts of the statement before it, which the user may ask for next.
    public var editabilityClearsWarnings: Bool

    public init(
        truncateOptions: [Option] = [], dropOptions: [Option] = [], refreshOptions: [Option] = [],
        replaceableKinds: Set<CatalogObject.Kind> = [], renamableKinds: Set<CatalogObject.Kind> = [.table, .foreignTable],
        hasTransactionalDDL: Bool = false,
        canDesignTables: Bool = false, identityTypes: Set<String> = [], autoIncrementTypes: Set<String> = [],
        onUpdateTypes: Set<String> = [], collatedTypes: Set<String> = [], columnTypes: [String] = [],
        otherColumnTypes: [String] = [], neededLengths: [String: Int] = [:], typesNeedingLength: Set<String> = [],
        typeAliases: [String: String] = [:], typesWithLength: [Set<String>] = [], typesWithDecimals: Set<String> = [],
        foreignKeyActions: [String] = [], indexMethods: [String] = ["btree"],
        orderedIndexMethods: Set<String> = ["btree"], hasIdentityAlways: Bool = true,
        uniqueIndexesAreConstraints: Bool = false, canDisableTriggers: Bool = false, hasTriggerComments: Bool = false,
        triggersRunFunctions: Bool = false, canEditRoutines: Bool = false, routineSyntax: RoutineSyntax? = nil,
        hasOverloads: Bool = false, duplicateParts: [TableDuplicate.Part]? = nil,
        maintenance: [TableMaintenance] = [], databaseOptions: [ColumnChoices.TableOption]? = nil,
        planning: PlanSupport? = nil, hasTableStatistics: Bool = false, hasTableList: Bool = false,
        hasCatalog: Bool = true, canSetSchema: Bool = true, editabilityClearsWarnings: Bool = false
    ) {
        self.truncateOptions = truncateOptions
        self.dropOptions = dropOptions
        self.refreshOptions = refreshOptions
        self.replaceableKinds = replaceableKinds
        self.renamableKinds = renamableKinds
        self.hasTransactionalDDL = hasTransactionalDDL
        self.canDesignTables = canDesignTables
        self.identityTypes = identityTypes
        self.autoIncrementTypes = autoIncrementTypes
        self.onUpdateTypes = onUpdateTypes
        self.collatedTypes = collatedTypes
        self.columnTypes = columnTypes
        self.otherColumnTypes = otherColumnTypes
        self.neededLengths = neededLengths
        self.typesNeedingLength = typesNeedingLength
        self.typeAliases = typeAliases
        self.typesWithLength = typesWithLength
        self.typesWithDecimals = typesWithDecimals
        self.foreignKeyActions = foreignKeyActions
        self.indexMethods = indexMethods
        self.orderedIndexMethods = orderedIndexMethods
        self.hasIdentityAlways = hasIdentityAlways
        self.uniqueIndexesAreConstraints = uniqueIndexesAreConstraints
        self.canDisableTriggers = canDisableTriggers
        self.hasTriggerComments = hasTriggerComments
        self.triggersRunFunctions = triggersRunFunctions
        self.canEditRoutines = canEditRoutines
        self.routineSyntax = routineSyntax
        self.hasOverloads = hasOverloads
        self.duplicateParts = duplicateParts
        self.maintenance = maintenance
        self.databaseOptions = databaseOptions
        self.planning = planning
        self.hasTableStatistics = hasTableStatistics
        self.hasTableList = hasTableList
        self.hasCatalog = hasCatalog
        self.canSetSchema = canSetSchema
        self.editabilityClearsWarnings = editabilityClearsWarnings
    }
}

/// A view as the statement that puts it in its own place, in parts: the user
/// edits the query, and the rest stays as it is.
public struct ViewDefinition: Codable, Equatable, Sendable {
    /// Up to and with the `AS`: the name, and settings such as its security.
    public var head: String
    public var query: String
    /// What comes after the query, such as MySQL's `WITH CHECK OPTION`.
    public var tail: String
    /// For one that no statement can replace, as a materialized view.
    public var recreation: Recreation?
    /// What is run before and after the statement, such as what gives a view its indexes back, all in one transaction.
    public var opening: String?
    public var closing: String?
    /// Whether the query is as its author wrote it, and not as the server writes one: it is then shown as it is.
    public var isAsWritten: Bool?

    /// What goes around the statement that makes it, all in one transaction.
    public struct Recreation: Codable, Equatable, Sendable {
        public var drop: String
        /// Gives the new one what the old one had, such as its indexes.
        public var restore: [String]

        public init(drop: String, restore: [String]) {
            self.drop = drop
            self.restore = restore
        }
    }

    public init(
        head: String, query: String, tail: String = "", recreation: Recreation? = nil, opening: String? = nil, closing: String? = nil,
        isAsWritten: Bool? = nil
    ) {
        self.head = head
        self.query = query
        self.tail = tail
        self.recreation = recreation
        self.opening = opening
        self.closing = closing
        self.isAsWritten = isAsWritten
    }

    /// The statement with another query in it. The query may end in a line
    /// comment, so what follows is on a line of its own.
    public func statement(with query: String) -> String {
        let create = (opening ?? "") + [head, query, tail].filter { !$0.isEmpty }.joined(separator: "\n") + "\n;\n" + (closing ?? "")
        guard let recreation else { return create }
        return "BEGIN;\n\(recreation.drop);\n" + create + recreation.restore.map { $0 + ";\n" }.joined() + "COMMIT;\n"
    }
}

/// What a server has for a column to be made with, which another server of
/// its kind may not.
public struct ColumnChoices: Equatable, Sendable {
    public struct Collation: Equatable, Sendable {
        /// What the user reads and types.
        public var name: String
        /// How `TableDescription.Column.collation` has it.
        public var sql: String

        public init(name: String, sql: String) {
            self.name = name
            self.sql = sql
        }
    }

    /// What one of a table's options can be set to.
    public struct TableOption: Equatable, Sendable {
        public struct Value: Equatable, Sendable {
            public var name: String
            /// What picking it makes of other options, by their ids: a
            /// collation brings its character set.
            public var sets: [String: String]

            public init(_ name: String, sets: [String: String] = [:]) {
                self.name = name
                self.sets = sets
            }
        }

        /// As `TableDescription.Option` has them.
        public var id: String
        public var label: String
        public var values: [Value]
        /// Whether there can be so many values that typing is the way to find
        /// one. A new database's other options are picked from a menu.
        public var isLongList: Bool

        public init(id: String, label: String, values: [Value] = [], isLongList: Bool = false) {
            self.id = id
            self.label = label
            self.values = values
            self.isLongList = isLongList
        }
    }

    public var collations: [Collation]
    /// Whether a computed column need not be stored.
    public var computesOnRead: Bool
    /// The options a table can be made with, in the order to show them.
    public var tableOptions: [TableOption]

    public init(collations: [Collation] = [], computesOnRead: Bool = true, tableOptions: [TableOption] = []) {
        self.collations = collations
        self.computesOnRead = computesOnRead
        self.tableOptions = tableOptions
    }
}
