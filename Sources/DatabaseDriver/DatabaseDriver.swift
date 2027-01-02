import Foundation

/// A kind of database the app can talk to. The query tab, the result grid,
/// saved connections and the schema browser know databases only through
/// this protocol and `DatabaseConnection`; whatever differs from one
/// database to the next is the driver's to answer. A driver's own client
/// library is imported by its module and by nothing else.
public protocol DatabaseDriver: Sendable {
    /// The name saved connections and saved state use, such as `postgres`.
    var id: String { get }
    /// The name the user reads, such as `PostgreSQL`.
    var name: String { get }
    /// What a connection to this kind of database is made of, in the order
    /// a form shows it.
    var connectionFields: [ConnectionField] { get }
    /// How its SQL is written, for the highlighter.
    var dialect: SQLDialect { get }

    /// The schemes of the URLs it connects with, in lower case, such as
    /// `postgresql`: a query tab's connection line picks its driver by them.
    var urlSchemes: [String] { get }

    /// The port its servers listen on when the settings name none.
    var defaultPort: Int? { get }

    /// The connection field that picks one database on a server, for a
    /// driver whose servers hold several; nil for one that has no such thing.
    var databaseField: String? { get }

    /// A database every server of this kind has, to connect to for browsing
    /// when none is named and the driver's own default is not there.
    var serverDatabase: String? { get }

    /// Whether a database's tables are in schemas. The top of `catalog()` is
    /// then its schemas; otherwise it is the tables themselves.
    var hasSchemas: Bool { get }

    /// Whether a schema in the catalog is the server's own, such as its
    /// system tables, which the schema browser hides unless asked.
    func isSystemSchema(_ name: String) -> Bool

    /// Whether a database on a server is the server's own, holding such
    /// things as its accounts, whose tables are not the user's to drop.
    func isSystemDatabase(_ name: String) -> Bool

    /// What its statements can do that not every database's can.
    var capabilities: DriverCapabilities { get }

    /// A statement that makes a new object of this kind, for the user to fill
    /// in: it runs as it is. `name` is SQL, quoted and qualified as need be.
    /// Nil for a kind there is none for.
    func template(creating kind: CatalogObject.Kind, named name: String) -> String?

    /// A `CREATE TRIGGER` statement for the user to fill in, where a trigger has a body of its own. Both names are SQL.
    func template(creatingTrigger name: String, on table: String) -> String

    /// The statements that make a new table, or turn one there is into what
    /// the draft says. Throws for what cannot be done, or not without losing
    /// something: what the database itself refuses is for it to say.
    func script(for draft: TableDraft) throws -> TableScript

    /// The statement that gives an object of `DriverCapabilities.renamableKinds` another name, where it is.
    /// Throws for a name the server would not refuse but change.
    func statement(renaming object: CatalogObject, to name: String) throws -> String

    /// The statement that makes a database. `options` has what was chosen of
    /// `DriverCapabilities.databaseOptions`, by id; the server's default
    /// stands for one left out. Throws for a name the server would not refuse
    /// but change.
    func statement(creatingDatabase name: String, options: [String: String]) throws -> String

    /// The statement that drops a database and all it holds.
    func statement(droppingDatabase name: String) -> String

    /// The statements that make a new function or procedure.
    func script(creatingRoutine definition: String) -> TableScript

    /// The statements that put an edited definition in the place of a function
    /// or a procedure there is.
    func script(changing routine: CatalogObject, to definition: String) -> TableScript

    /// The body a new function or procedure starts with, one the server takes
    /// where it can be told what that is.
    func startingBody(for header: RoutineHeader) -> String

    /// A statement that calls a function or a procedure of the catalog, with
    /// something in the place of each argument for the user to write over.
    /// `name` is SQL, as for `template`. Nil for one that cannot be called.
    func call(_ routine: CatalogNode, named name: String) -> String?

    /// What goes around exported INSERT statements. `copyingTable` is for a
    /// whole table's rows, which may refer to each other in any order.
    func insertSession(copyingTable: Bool) -> InsertSession

    /// What goes around the INSERTs into `table`, written as SQL, when they give values to `columns`, which are
    /// identity columns of a query's result; nil when nothing is needed.
    func givingIdentities(to table: String, columns: [String]) -> (before: String, after: String)?

    /// A value of a result as SQL, its type named as `QueryResult.Column`
    /// does; nil is NULL.
    func literal(_ value: String?, type: String) -> String

    /// What to select for a column, written as SQL, to lose nothing of it:
    /// the column itself, unless the server would round what it prints.
    func wholeValue(of column: String, type: String) -> String

    /// An expression that has the server write a column's value as SQL, for a type whose values cannot be written from what a
    /// result says of them; nil for any other.
    func writtenValue(of column: String, type: String) -> String?

    func connect(_ settings: ConnectionSettings) async throws -> any DatabaseConnection

    /// The settings as they may be written to disk: no password, including
    /// one written inside another field.
    func savable(_ settings: ConnectionSettings) -> ConnectionSettings
}

extension DatabaseDriver {
    public var urlSchemes: [String] { [] }
    public var defaultPort: Int? { nil }
    public var databaseField: String? { nil }
    public var serverDatabase: String? { nil }
    public var hasSchemas: Bool { true }
    public func isSystemSchema(_ name: String) -> Bool { false }
    public func isSystemDatabase(_ name: String) -> Bool { false }
    public var capabilities: DriverCapabilities { DriverCapabilities() }
    public func template(creating kind: CatalogObject.Kind, named name: String) -> String? { nil }
    public func template(creatingTrigger name: String, on table: String) -> String {
        "CREATE TRIGGER \(name) BEFORE INSERT ON \(table) FOR EACH ROW\nBEGIN\nEND"
    }
    public func script(for draft: TableDraft) throws -> TableScript {
        throw DatabaseError(kind: .query, message: "\(name) tables cannot be designed here.")
    }
    public func statement(renaming object: CatalogObject, to name: String) throws -> String {
        dialect.statement(renaming: object, to: name)
    }
    public func statement(creatingDatabase name: String, options: [String: String]) throws -> String {
        "CREATE DATABASE \(dialect.identifier(name))"
    }
    public func statement(droppingDatabase name: String) -> String {
        "DROP DATABASE \(dialect.identifier(name))"
    }

    public func script(changing routine: CatalogObject, to definition: String) -> TableScript { script(creatingRoutine: definition) }
    public func script(creatingRoutine definition: String) -> TableScript {
        TableScript(
            statements: [definition.withoutLastSemicolon], isAtomic: capabilities.hasTransactionalDDL, start: dialect.transactionStart)
    }
    public func startingBody(for header: RoutineHeader) -> String { "" }
    public func call(_ routine: CatalogNode, named name: String) -> String? { nil }

    /// Drops the secret fields. A driver whose other fields can carry a
    /// password, as a URL can, takes it out of them as well.
    public func savable(_ settings: ConnectionSettings) -> ConnectionSettings { withoutSecrets(settings) }

    /// The settings without the driver's secret fields.
    public func withoutSecrets(_ settings: ConnectionSettings) -> ConnectionSettings {
        var kept = settings
        for field in connectionFields where field.kind == .secret { kept.values[field.id] = nil }
        return kept
    }
}

/// Who a connection is signed in as, where, and to what. The database is not
/// in it, as a session can move to another.
public struct ServerPlace: Equatable, Sendable {
    /// `sa@127.0.0.1:1433`
    public var login: String
    /// `SQL Server 2025`
    public var product: String

    public init(login: String, product: String) {
        self.login = login
        self.product = product
    }
}

/// One open connection. It runs one thing at a time, in the order asked.
public protocol DatabaseConnection: Sendable {
    /// Where it is connected, in a line: who, where and to what server.
    var summary: String { get }

    /// The same without the database, or nil for a driver that has only the line.
    var place: ServerPlace? { get }

    /// Runs what was typed, which may be several statements, and gives a
    /// result for each one that ran. No result holds more than `rowLimit`
    /// rows: past it the result is marked as cut short, and what the script
    /// did before and does after stands. Where the statements after it could
    /// not run, the result says so in `skippedRest` or `mayHaveSkippedRest`.
    func run(_ sql: String, rowLimit: Int) async throws -> [QueryResult]

    /// The columns of `table`, written as SQL, that an INSERT has to leave out, as the server fills them in. Nil
    /// when there is no such table here, or it is not known: then `QueryResult.Column.refusesValues` tells.
    func columnsRefusingValues(in table: String) async throws -> Set<String>?

    /// Runs one maintenance statement, handing over what the server says as
    /// it says it, from any thread. One it reports on in rows can end without
    /// throwing and still have failed: a message then has the level `error`.
    func maintain(_ sql: String, onMessage: @escaping @Sendable (ServerMessage) -> Void) async throws

    /// Stops what is running, from any thread. The `run` in progress then
    /// throws an error whose `kind` is `canceled`. Does nothing when idle.
    func cancel()

    /// The database it is connected to, for a driver with `databaseField`.
    var database: String? { get }

    /// The databases on its server that a connection can be made to, for a
    /// driver with `databaseField`; empty for one without.
    func databases() async throws -> [String]

    /// What the database holds, for the schema browser.
    func catalog() async throws -> [CatalogNode]

    /// What a table is made of. A view answers too, with what it has of it.
    func describe(_ table: CatalogObject) async throws -> TableDescription

    /// What there is here for a column to be made with.
    func columnChoices() async throws -> ColumnChoices

    /// What the server has for each of `DriverCapabilities.databaseOptions`, by id.
    func databaseChoices() async throws -> [String: [ColumnChoices.TableOption.Value]]

    /// The statements that make an object as it is now, each ended with a
    /// semicolon: for a table, its indexes, constraints, triggers and
    /// comments as well.
    func ddl(for object: CatalogObject) async throws -> String

    /// A view as it is now, to be changed and put in its own place. For the
    /// driver's `replaceableKinds`.
    func viewDefinition(of view: CatalogObject) async throws -> ViewDefinition

    /// A function or a procedure, to be edited.
    func routine(_ object: CatalogObject) async throws -> RoutineDefinition

    /// Called before `DatabaseDriver.script(changing:to:)` is run on this
    /// connection. Throws when the server would not take the definition, where
    /// finding out later would be too late. Leaves the database as it was.
    /// The position of an error is one in `definition`.
    func prepare(changing routine: CatalogObject, from original: RoutineDefinition, to definition: String) async throws

    /// What gives an object another name where `DatabaseDriver.statement(renaming:to:)` would leave something
    /// with the old one, all or nothing once the connection is closed; nil where that statement is enough. Throws
    /// where something would be lost.
    func script(renaming object: CatalogObject, to name: String) async throws -> String?

    /// What the user has to know before an object gets another name, as what would not come along; nil where nothing is.
    func warning(renaming object: CatalogObject, to name: String) async throws -> String?

    /// What the user has to know before a table or a view of this name is made, as who could read it at once; nil where nothing is.
    func warning(creating object: CatalogObject) async throws -> String?

    /// The same before a database of this name is made.
    func warning(creatingDatabase name: String) async throws -> String?

    /// A table's DDL in two, for its rows to go between. A partitioned table
    /// comes with its partitions, which its rows need somewhere to go.
    func ddlAroundRows(of table: CatalogObject) async throws -> TableScriptAroundRows

    /// What goes around a table's rows where they are written without its DDL, for a table that is there already. `target` is
    /// what the INSERT statements call it, as SQL.
    func scriptAroundRows(of table: CatalogObject, into target: String) async throws -> TableScriptAroundRows

    /// Holds this connection to looking from now on: nothing it runs can
    /// change the database, and nothing keeps the server busy past the
    /// limits. For a connection of its own, closed after, as what planning
    /// takes (an advisory lock) can outlast its transaction. Throws where
    /// the driver cannot promise that.
    func restrict(to limits: ReadLimits) async throws

    /// How much a table holds. Only on a connection held to looking.
    func statistics(of table: CatalogObject) async throws -> TableStatistics

    /// The tables of a schema, or of the database for a driver without
    /// schemas, all read at once. One that is locked is in the list, without
    /// what the lock keeps from being read. Only on a connection held to looking.
    func tables(inSchema schema: String?) async throws -> TableList

    /// How the server would run one statement, which it does not run; it may
    /// still run functions and subqueries in it to plan. Only on a connection
    /// held to looking. `DriverCapabilities.planning` says which statements
    /// it takes and whether `values`, in the order of the parameters, are needed.
    func plan(_ sql: String, values: [SampleValue]) async throws -> QueryPlan

    /// The statement that makes an index which a step with this condition
    /// could use; nil where the column cannot have one, or it would not be
    /// used. It throws where the driver cannot tell, as another column may not
    /// be the better one then. It does not look at the indexes there are.
    func indexStatement(for condition: QueryPlan.Step.Condition, on table: CatalogObject) async throws -> PlanAdvice.Index?

    /// Why an index on the column does not serve a step with this condition,
    /// and what would; nil where that is not known, or would not help. Asked
    /// only where there is such an index.
    func unusedIndex(for condition: QueryPlan.Step.Condition, on table: CatalogObject) async throws -> PlanAdvice.UnusedIndex?

    /// Those of a plan's tables that the server has never looked at, so that what it says of their rows is a guess.
    /// One where that is not known is not among them.
    func missingStatistics(among tables: Set<CatalogObject>) async throws -> [CatalogObject: PlanAdvice.MissingStatistics]

    /// The same for an index that gives a table's rows in the order of a
    /// column. Only asked by a driver whose plans have a step's `firstRows`.
    func indexStatement(forOrderBy column: String, on table: CatalogObject) async throws -> PlanAdvice.Index?

    /// The statements that have the counters behind a table's columns go on
    /// from where they are; empty when its rows see to that by themselves.
    /// Read after the rows, so none of them is past its counter.
    func counters(of table: CatalogObject) async throws -> String

    /// What makes a copy of a table in its own schema and database. The
    /// server copies the rows; the original is only read.
    func script(duplicating table: CatalogObject, as copy: TableDuplicate) async throws -> TableDuplicateScript

    /// Why closing the connection now would lose something, in a few words
    /// (`in a transaction`, `holds temporary tables`), or nil when a new
    /// connection would serve as well.
    func reasonToStayOpen() async -> String?

    /// Whether a transaction is open, a failed one included: what it changed
    /// is not there for other connections to see.
    func isInTransaction() async -> Bool

    /// The schema unqualified names land in, for a driver that has
    /// schemas; nil when there is none or it cannot be asked now.
    func currentSchema() async -> String?

    /// The schemas a query can be run in, the server's own among them, for
    /// a driver that has schemas; empty for one without.
    func schemas() async throws -> [String]

    /// Has unqualified names land in a schema first, and after it wherever
    /// they would without this. It is no reason to stay open: whoever set it
    /// sets it again on a new connection. Throws when the schema is not there.
    func setSchema(_ name: String) async throws

    /// The schemas unqualified names are looked for in, in their order, as
    /// the session has them now; nil when there are none or it cannot be
    /// asked now.
    func schemaPath() async -> [String]?

    /// As `setSchema`, for the schemas of another session's `schemaPath`,
    /// which go first in that order. A driver may take the first only.
    func setSchemas(_ names: [String]) async throws

    /// The database the session is on now, which a statement can have
    /// changed since it connected to `database`.
    func currentDatabase() async -> String?

    /// Runs one query that returns rows and hands its rows over in batches
    /// of at most `batchSize`, each after the last has been handled, until
    /// the rows run out, `limit` rows have been handed over or `handle`
    /// returns false. Nothing it runs can change the database. Canceling
    /// the task, or `cancel`, stops it with a `canceled` error.
    func fetch(
        _ sql: String, batchSize: Int, limit: Int?,
        handle: @escaping @Sendable (_ columns: [QueryResult.Column], _ rows: [[String?]]) async throws -> Bool
    ) async throws

    /// Whether the rows of a result can be changed where they are, and how
    /// each is found. To be asked before anything else runs, as it looks at
    /// the session's own tables and settings.
    func editability(of result: QueryResult) async throws -> RowEditability

    /// The statements that make the changes, which `save` runs. Throws a
    /// `RowSaveError` for a value the server would take for another, and when
    /// the session's settings are not what they were for `editability`.
    func script(for changes: [RowChange], in rows: EditableRows) async throws -> RowScript

    /// Saves all the changes or none, in a transaction, or in the one the
    /// user has open, which stays open. A row that is gone or not what the
    /// result showed fails them all. Throws a `RowSaveError`.
    func save(_ script: RowScript) async throws -> SavedRows

    /// Runs a query again by the app's own doing, as after a save. When it
    /// fails or is stopped, the transaction the user has open is as it was.
    func runAgain(_ sql: String, rowLimit: Int) async throws -> [QueryResult]

    func close() async
}

extension DatabaseConnection {
    public func maintain(_ sql: String, onMessage: @escaping @Sendable (ServerMessage) -> Void) async throws {
        _ = try await run(sql, rowLimit: 1)
    }
    public func columnsRefusingValues(in table: String) async throws -> Set<String>? { nil }
    public func script(renaming object: CatalogObject, to name: String) async throws -> String? { nil }
    public func warning(renaming object: CatalogObject, to name: String) async throws -> String? { nil }
    public func warning(creating object: CatalogObject) async throws -> String? { nil }
    public func warning(creatingDatabase name: String) async throws -> String? { nil }
    public var database: String? { nil }
    public var place: ServerPlace? { nil }
    public func databases() async throws -> [String] { [] }
    public func reasonToStayOpen() async -> String? { nil }
    public func isInTransaction() async -> Bool { false }
    public func currentSchema() async -> String? { nil }
    public func schemas() async throws -> [String] { [] }
    public func columnChoices() async throws -> ColumnChoices { ColumnChoices() }
    public func databaseChoices() async throws -> [String: [ColumnChoices.TableOption.Value]] { [:] }
    public func viewDefinition(of view: CatalogObject) async throws -> ViewDefinition {
        throw DatabaseError(kind: .query, message: "A \(view.kind.rawValue) cannot be edited here.")
    }
    public func routine(_ object: CatalogObject) async throws -> RoutineDefinition {
        RoutineDefinition(sql: try await ddl(for: object))
    }
    public func prepare(
        changing routine: CatalogObject, from original: RoutineDefinition, to definition: String
    ) async throws {}
    public func setSchema(_ name: String) async throws {}
    public func schemaPath() async -> [String]? { await currentSchema().map { [$0] } }
    public func setSchemas(_ names: [String]) async throws {
        if let first = names.first { try await setSchema(first) }
    }
    public func restrict(to limits: ReadLimits) async throws { throw Self.cannotLook }
    public func statistics(of table: CatalogObject) async throws -> TableStatistics { throw Self.cannotLook }
    public func tables(inSchema schema: String?) async throws -> TableList { throw Self.cannotLook }
    public func plan(_ sql: String, values: [SampleValue]) async throws -> QueryPlan { throw Self.cannotLook }
    public func indexStatement(for condition: QueryPlan.Step.Condition, on table: CatalogObject) async throws -> PlanAdvice.Index? { nil }
    public func unusedIndex(for condition: QueryPlan.Step.Condition, on table: CatalogObject) async throws -> PlanAdvice.UnusedIndex? { nil }
    public func indexStatement(forOrderBy column: String, on table: CatalogObject) async throws -> PlanAdvice.Index? { nil }
    /// For a server that counts a table's rows by itself, as MySQL does.
    public func missingStatistics(among tables: Set<CatalogObject>) async throws -> [CatalogObject: PlanAdvice.MissingStatistics] { [:] }
    private static var cannotLook: DatabaseError {
        var error = DatabaseError(kind: .query, message: "Table sizes and query plans are not available for this kind of database.")
        error.isMessageFreeOfValues = true
        return error
    }
    public func currentDatabase() async -> String? { database }

    /// Runs the query whole and hands its rows over in batches: for a
    /// driver with no way to fetch part of a result.
    public func fetch(
        _ sql: String, batchSize: Int, limit: Int?,
        handle: @escaping @Sendable (_ columns: [QueryResult.Column], _ rows: [[String?]]) async throws -> Bool
    ) async throws {
        guard let result = try await run(sql, rowLimit: limit ?? .max).first(where: { !$0.columns.isEmpty }) else {
            throw DatabaseError(kind: .query, message: "The query returned no rows to export.")
        }
        var start = 0
        repeat {
            try Task.checkCancellation()
            let rows = Array(result.rows[start..<min(start + batchSize, result.rows.count)])
            guard try await handle(result.columns, rows) else { return }
            start += batchSize
        } while start < result.rows.count
    }
}

/// What one statement gave back.
public struct QueryResult: Equatable, Sendable {
    public struct Column: Equatable, Sendable {
        public var name: String
        /// The type as the database names it, such as `timestamp with time zone`.
        public var typeName: String
        /// Whether the server numbers the rows with it and takes no value for it, unless told to.
        public var isIdentity: Bool
        /// Whether the server fills it in and never takes a value for it, so that an INSERT has to leave it out.
        public var refusesValues: Bool

        public init(name: String, typeName: String, isIdentity: Bool = false, refusesValues: Bool = false) {
            self.name = name
            self.typeName = typeName
            self.isIdentity = isIdentity
            self.refusesValues = refusesValues
        }
    }

    /// Where a result came from, for `DatabaseConnection.editability`.
    public struct Source: Equatable, Sendable {
        /// The table's column that a column shows as it is, each in the
        /// driver's own words.
        public struct Column: Equatable, Sendable {
            public var schema: String
            public var table: String
            public var name: String

            public init(schema: String = "", table: String, name: String) {
                self.schema = schema
                self.table = table
                self.name = name
            }
        }

        /// The statement, as it was sent.
        public var sql: String
        /// One for each column of the result; nil for one that is computed.
        public var columns: [Column?]
        /// How the session wrote and read values when the rows came, in the
        /// driver's own words.
        package var session: [String] = []

        public init(sql: String, columns: [Column?]) {
            self.sql = sql
            self.columns = columns
        }
    }

    /// Empty for a statement that returns no rows.
    public var columns: [Column]
    /// Each value as the database's own client would print it; nil is NULL.
    public var rows: [[String?]]
    /// True when there were more rows than the limit.
    public var isCutShort: Bool
    /// True when stopping at the limit also stopped any statements after it.
    public var skippedRest = false
    /// The same where the driver cannot tell whether there were any, or whether they ran.
    public var mayHaveSkippedRest = false
    /// What the server said while it ran, such as what `PRINT` prints.
    public var messages: [ServerMessage] = []
    /// How many of those came before its rows, or the count of what it did.
    public var messagesBefore = 0
    /// What the database said the statement did, such as `UPDATE 3`.
    public var status: String
    /// The rows a statement changed, when it says.
    public var rowsAffected: Int?
    /// Nil where the driver does not say.
    public var source: Source?

    public init(
        columns: [Column] = [], rows: [[String?]] = [], isCutShort: Bool = false, status: String = "",
        rowsAffected: Int? = nil
    ) {
        self.columns = columns
        self.rows = rows
        self.isCutShort = isCutShort
        self.status = status
        self.rowsAffected = rowsAffected
    }
}

/// What went wrong, in the database's words.
public struct DatabaseError: Error, Equatable, Sendable, CustomStringConvertible {
    public enum Kind: Equatable, Sendable {
        /// The connection could not be made, or was lost.
        case connection
        /// The database refused a statement.
        case query
        /// The user stopped it.
        case canceled
    }

    public var kind: Kind
    public var message: String
    public var detail: String?
    public var hint: String?
    /// Where in the text that was run the database points, counted in
    /// characters from 1.
    public var position: Int?
    /// The database's own code for the error, such as a SQLSTATE.
    public var code: String?
    /// For a connection that could not be made: the server answered, and it is
    /// this one database it has not, or does not let the user into. Another
    /// may work; for any other failure, trying again only repeats it.
    public var refusesOnlyDatabase = false
    /// For a connection that could not be made: the driver has tried for as long as is worth waiting,
    /// and with another database it would only do so again.
    public var wasWaitedFor = false
    /// The driver knows that `message` quotes no row, as its own words do
    /// not. Nothing is known of `detail` and `hint`.
    public var isMessageFreeOfValues = false
    /// What a review is told in place of a `message` that may quote a row.
    /// See `setMessageForReview`.
    public private(set) var messageForReview: String?
    /// The results of the statements that ran before the one that failed, and
    /// after it where a script goes on, as a batch of SQL Server's does.
    public var resultsBefore: [QueryResult]
    /// How many of those results and of their messages, counted together, came before it. Nil when all did.
    public var place: Int?
    /// True when what those statements did, or the later ones of them, was
    /// rolled back with the one that failed.
    public var rolledBackBefore = false

    public init(
        kind: Kind, message: String, detail: String? = nil, hint: String? = nil, position: Int? = nil,
        code: String? = nil, resultsBefore: [QueryResult] = []
    ) {
        self.kind = kind
        self.message = message
        self.detail = detail
        self.hint = hint
        self.position = position
        self.code = code
        self.resultsBefore = resultsBefore
    }

    public var description: String { message }

    /// Says what is wrong with `sql`, for a review. A server can run a
    /// function while it only reads a statement, and that can fail with any
    /// text under any code. So `problem` is the driver's own sentence, without
    /// its period, and what it is about is quoted from `sql`: a name if it is
    /// there as a whole word, and else what is at `position`.
    public mutating func setMessageForReview(_ problem: String, in sql: String, name: String? = nil) {
        var about = ""
        if let name, sql.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "_" && $0 != "$" }).contains(where: { $0 == name }) {
            about = ": “\(name)”"
        } else if let position, position > 0 {
            let rest = String(String.UnicodeScalarView(sql.unicodeScalars.dropFirst(position - 1).prefix(40)))
            let line = rest.prefix { !$0.isNewline }.trimmingCharacters(in: .whitespaces)
            about = line.isEmpty ? "" : ", at “\(line)”"
        }
        messageForReview = problem + about + "."
    }
}

/// One named thing in a database and what is inside it: a schema and its
/// tables, a table and its columns. What kinds there are is the driver's
/// business; the browser shows the tree.
public struct CatalogNode: Equatable, Sendable {
    public var name: String
    /// What it is, in a word the user reads: `schema`, `column`, or one of
    /// `CatalogObject.Kind`.
    public var kind: String
    /// More about it, such as a column's type or what a function returns.
    public var detail: String?
    /// The arguments of a function or a procedure, empty for one that takes
    /// none; nil for anything else.
    public var signature: String?
    /// What a call of a function or a procedure passes, in order; nil when
    /// the driver does not say, and for anything else.
    public var parameters: [RoutineParameter]?
    /// An extension brought it, so it is not the user's own: it can be called
    /// and completed, and the browser leaves it out. Said of functions and
    /// procedures only.
    public var isFromExtension: Bool
    public var children: [CatalogNode]

    public init(
        name: String, kind: String, detail: String? = nil, signature: String? = nil,
        parameters: [RoutineParameter]? = nil, isFromExtension: Bool = false, children: [CatalogNode] = []
    ) {
        self.name = name
        self.kind = kind
        self.detail = detail
        self.signature = signature
        self.parameters = parameters
        self.isFromExtension = isFromExtension
        self.children = children
    }
}

/// One argument of a function or a procedure.
public struct RoutineParameter: Equatable, Sendable {
    /// Nil for one that has only a type.
    public var name: String?
    public var type: String
    /// `OUT` or `INOUT`, or `OUTPUT` as SQL Server has it; nil for one that is only read.
    public var mode: String?
    /// The value it has when a call leaves it out, as SQL; nil when a call
    /// has to pass it.
    public var defaultValue: String?
    /// It takes any number of values, and is the last.
    public var isVariadic: Bool

    /// Whether a call may leave it out.
    public var isOptional: Bool { defaultValue != nil }

    public init(
        name: String?, type: String, mode: String? = nil, defaultValue: String? = nil, isVariadic: Bool = false
    ) {
        self.name = name
        self.type = type
        self.mode = mode
        self.defaultValue = defaultValue
        self.isVariadic = isVariadic
    }
}

/// How a database's SQL is written, as data: enough to color it, not to
/// parse it. The highlighter reads this and knows no database by name.
public struct SQLDialect: Equatable, Sendable {
    /// Reserved words, in lower case: colored, and a name that is one is quoted.
    public var keywords: Set<String>
    /// Words colored as keywords that are still plain names where a name
    /// goes, such as `returns`. A name that is one needs no quotes, unless
    /// it is in `reservedWords` too.
    public var unreservedKeywords: Set<String>
    /// Words, in lower case, that are quoted as names besides `keywords`,
    /// whether they are colored or not.
    public var reservedWords: Set<String>
    /// Type names, in lower case, each word of one written in several
    /// (`double`, `precision`). Colored only where a type goes, as many
    /// are column names too (`name`, `date`, `text`).
    public var typeNames: Set<String>
    /// The built-in functions offered as a query is typed, in lower case:
    /// those a person would write in one, not all the server has.
    public var functions: Set<String>
    /// The ones among them called with nothing in their parentheses, as `now()`.
    public var functionsWithoutArguments: Set<String>
    /// The built-in functions that give rows, in lower case: offered where a
    /// query reads from a table, along with the user's own functions. Empty
    /// where the database takes no function there.
    public var tableFunctions: Set<String>
    /// The characters that quote an identifier, opening and closing: `"` for
    /// most, a backtick or square brackets for some.
    public var identifierQuotes: [QuotePair]
    /// The characters that open and close a string: `'` in standard SQL,
    /// and `"` as well where that is a string and not a name, as in MySQL.
    public var stringQuotes: Set<Character>
    /// True when a backslash escapes the next character inside a plain string.
    public var stringsUseBackslashEscapes: Bool
    /// Letters that, written right before a string's quote, make backslashes
    /// escape inside it, as `E'it\'s'` does in PostgreSQL.
    public var escapeStringPrefixes: Set<Character>
    /// True for strings written `$tag$ ... $tag$`.
    public var hasDollarQuotedStrings: Bool
    /// The languages, in lower case, whose code in a dollar-quoted string is
    /// colored as this dialect's SQL, each with the words it adds to the
    /// keywords there, such as `elsif`. The first is the one a block that
    /// names none is in.
    public var bodyLanguages: [BodyLanguage]
    /// True when `/* */` comments can hold others.
    public var blockCommentsNest: Bool
    /// What starts a comment that runs to the end of the line.
    public var lineCommentStarts: [String]
    /// True when a name written without quotes is taken in lower case, as
    /// in PostgreSQL.
    public var foldsBareNames: Bool
    /// The word, in lower case, that alone on a line ends a batch, `go`, where a script
    /// goes to the server in batches and not by statement; nil elsewhere.
    public var batchSeparator: String?
    /// True where a query says how many rows it wants with `TOP` or `FETCH NEXT`, and has no `LIMIT`.
    public var limitsWithTop: Bool
    /// The words, in lower case, that come before the name of a procedure to run it.
    public var callWords: Set<String>
    /// Whether what a procedure is given is in parentheses, as in `call p(1, 2)`; not in `exec p 1, 2`.
    public var callsHaveParentheses: Bool
    /// True where a function of the user's own is found only with its schema before it, `dbo.f(1)`, but for one that gives rows.
    /// That one stands only where a table does, and the others only where a value does.
    public var functionsNeedSchema: Bool
    /// The characters that start a name and can be in one besides letters: `@` of a variable and `#` of a temporary
    /// table. A name that starts with `@` is a variable's.
    public var nameMarks: Set<Character>
    /// The server's own variables, in lower case, with their marks: `@@rowcount`.
    public var globalVariables: Set<String>
    /// Letters written right before a string's quote that are a part of it, as in `N'...'`, and change nothing about
    /// where it ends.
    public var stringPrefixes: Set<Character>
    /// True where a name with capitals needs no quotes to keep them.
    public var bareNamesKeepCase: Bool
    /// The statement that starts a transaction. `BEGIN` alone opens a block in T-SQL.
    public var transactionStart: String
    /// Where every `BEGIN` opens a block, the words after it that make it another statement, as in `BEGIN TRANSACTION`.
    /// Nil where one outside of a routine starts a transaction.
    public var statementsWithBegin: Set<String>?
    /// True where scripts have `DELIMITER` lines, which the database's own client reads.
    public var hasDelimiterCommand: Bool

    public struct BodyLanguage: Equatable, Sendable {
        public var name: String
        public var keywords: Set<String>

        public init(_ name: String, keywords: Set<String> = []) {
            self.name = name
            self.keywords = keywords
        }
    }

    public struct QuotePair: Equatable, Sendable {
        public var open: Character
        public var close: Character

        public init(_ open: Character, _ close: Character) {
            self.open = open
            self.close = close
        }
    }

    public init(
        keywords: Set<String>, unreservedKeywords: Set<String> = [], reservedWords: Set<String> = [],
        typeNames: Set<String> = [],
        functions: Set<String> = [], functionsWithoutArguments: Set<String> = [],
        tableFunctions: Set<String> = [], identifierQuotes: [QuotePair] = [QuotePair("\"", "\"")], stringQuotes: Set<Character> = ["'"],
        stringsUseBackslashEscapes: Bool = false, escapeStringPrefixes: Set<Character> = [],
        hasDollarQuotedStrings: Bool = false, bodyLanguages: [BodyLanguage] = [], blockCommentsNest: Bool = false,
        lineCommentStarts: [String] = ["--"], foldsBareNames: Bool = false, batchSeparator: String? = nil,
        limitsWithTop: Bool = false, callWords: Set<String> = ["call"], callsHaveParentheses: Bool = true,
        functionsNeedSchema: Bool = false, nameMarks: Set<Character> = [], globalVariables: Set<String> = [],
        stringPrefixes: Set<Character> = [], bareNamesKeepCase: Bool = false, transactionStart: String = "BEGIN",
        statementsWithBegin: Set<String>? = nil, hasDelimiterCommand: Bool = false
    ) {
        self.keywords = keywords
        self.unreservedKeywords = unreservedKeywords
        self.reservedWords = reservedWords
        self.typeNames = typeNames
        self.functions = functions.union(functionsWithoutArguments)
        self.functionsWithoutArguments = functionsWithoutArguments
        self.tableFunctions = tableFunctions
        self.identifierQuotes = identifierQuotes
        self.stringQuotes = stringQuotes
        self.stringsUseBackslashEscapes = stringsUseBackslashEscapes
        self.escapeStringPrefixes = escapeStringPrefixes
        self.hasDollarQuotedStrings = hasDollarQuotedStrings
        self.bodyLanguages = bodyLanguages
        self.blockCommentsNest = blockCommentsNest
        self.lineCommentStarts = lineCommentStarts
        self.foldsBareNames = foldsBareNames
        self.batchSeparator = batchSeparator
        self.limitsWithTop = limitsWithTop
        self.callWords = callWords
        self.callsHaveParentheses = callsHaveParentheses
        self.functionsNeedSchema = functionsNeedSchema
        self.nameMarks = nameMarks
        self.globalVariables = globalVariables
        self.stringPrefixes = stringPrefixes
        self.bareNamesKeepCase = bareNamesKeepCase
        self.transactionStart = transactionStart
        self.statementsWithBegin = statementsWithBegin
        self.hasDelimiterCommand = hasDelimiterCommand
    }

    /// The statement that gives an object another name, where it is. A function is named with its arguments:
    /// others can share its name.
    public func statement(renaming object: CatalogObject, to name: String) -> String {
        let old = [object.schema, object.name].compactMap { $0 }.map(identifier).joined(separator: ".")
            + (object.signature.map { "(\($0))" } ?? "")
        return "ALTER \(object.kind.rawValue.uppercased()) \(old) RENAME TO \(identifier(name))"
    }

    /// An identifier as it is written: bare when it is a plain word that is
    /// neither a keyword nor reserved, in lower case where a bare name does not
    /// keep its capitals, and quoted otherwise.
    public func identifier(_ name: String) -> String {
        func isLetter(_ character: Character) -> Bool {
            character == "_" || (character.isASCII && (character.isLowercase || (bareNamesKeepCase && character.isUppercase)))
        }
        // `#orders`, and `##orders`, which all sessions share.
        let word = nameMarks.contains("#") ? name.drop { $0 == "#" } : name[...]
        let plain = name.count - word.count <= 2 && word.first.map(isLetter) ?? false
            && word.allSatisfy { isLetter($0) || ($0.isASCII && $0.isNumber) }
        let lowercased = name.lowercased()
        guard !plain || keywords.contains(lowercased) || reservedWords.contains(lowercased) else { return name }
        let quote = identifierQuotes.first ?? QuotePair("\"", "\"")
        let doubled = name.replacingOccurrences(of: String(quote.close), with: String(quote.close) + String(quote.close))
        return "\(quote.open)\(doubled)\(quote.close)"
    }
}

/// The drivers this build has, by id. A saved connection whose driver is
/// not here is shown as unavailable; it is not thrown away.
public struct DriverRegistry: Sendable {
    public let drivers: [any DatabaseDriver]

    public init(_ drivers: [any DatabaseDriver]) {
        self.drivers = drivers
    }

    public func driver(_ id: String) -> (any DatabaseDriver)? {
        drivers.first { $0.id == id }
    }

    /// The driver whose URLs start as this text does, such as
    /// `mysql://`; nil for text that is no URL or one no driver takes.
    public func driver(forURL text: String) -> (any DatabaseDriver)? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let colon = trimmed.range(of: "://") else { return nil }
        let scheme = trimmed[..<colon.lowerBound].lowercased()
        return drivers.first { $0.urlSchemes.contains(scheme) }
    }
}
