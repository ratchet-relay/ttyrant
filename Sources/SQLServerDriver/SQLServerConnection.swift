import CFreeTDS
import Darwin
import DatabaseDriver
import Foundation

/// What the server and the library say while a call into the library runs.
/// The library has one handler for all connections, and calls it on the thread that called it.
final class Said {
    struct Message {
        var number: Int32
        var severity: Int32
        var text: String
        /// The procedure it comes from; empty for the batch itself.
        var procedure: String
        var line: Int
    }

    /// The most messages that are kept of a run, and the most errors. A loop can print a million in a second.
    static let most = 1000

    private(set) var messages: [Message] = []
    /// How many came since `forget`, with those that were not kept.
    private var messageCount = 0, errorCount = 0
    var messagesLeftOut: Int { max(0, messageCount - Self.most) }
    var errorsLeftOut: Int { max(0, errorCount - Self.most) }
    /// The last error since `startBatch`, also when it was not kept.
    private(set) var lastError: Message?
    private var hasFailed = false
    /// The first of each number. `reason` is the system's error, or why a certificate was refused.
    private(set) var libraryErrors: [(number: Int32, text: String, reason: Int32)] = []

    /// Called once, when the server first says something of a batch.
    var onFirstWord: (() -> Void)?
    /// Whether the driver's own signal is still to come, which nobody else is to see.
    private var awaitsSignal = false
    private(set) var hasHeardSignal = false

    func expect(signal: Bool) { (awaitsSignal, hasHeardSignal) = (signal, false) }

    func begin() {
        let first = onFirstWord
        onFirstWord = nil
        first?()
    }

    /// Whether it is that signal: an empty message, which the server makes a space, with a state of its own.
    func isSignal(state: Int32, severity: Int32, _ text: UnsafePointer<CChar>?) -> Bool {
        guard awaitsSignal, state == SQLServerBatch.signalState, severity == 0, text.map({ ["", " "].contains(String(cString: $0)) }) ?? true else { return false }
        awaitsSignal = false
        hasHeardSignal = true
        return true
    }

    func hear(severity: Int32, _ message: () -> Message) {
        guard severity > 10 else {
            messageCount += 1
            if messageCount <= Self.most { messages.append(message()) }
            return
        }
        errorCount += 1
        hasFailed = true
        let error = message()
        lastError = error
        if errorCount <= Self.most { messages.append(error) }
    }

    func hearLibrary(_ number: Int32, _ text: String, reason: Int32) {
        if !libraryErrors.contains(where: { $0.number == number }) { libraryErrors.append((number, text, reason)) }
    }

    /// The counts go on, as they are for all batches of a run.
    func startBatch() {
        messages = []
        libraryErrors = []
        lastError = nil
        hasFailed = false
    }

    func forget() {
        startBatch()
        (messageCount, errorCount) = (0, 0)
    }

    /// Whether there was an error since the last time.
    func takeFailure() -> Bool {
        defer { hasFailed = false }
        return hasFailed
    }

    private static let key = "ttyrant.sqlserver.said"

    static var current: Said? { Thread.current.threadDictionary[key] as? Said }

    func hears<T>(_ body: () throws -> T) rethrows -> T {
        let threadDictionary = Thread.current.threadDictionary
        let before = threadDictionary[Self.key]
        threadDictionary[Self.key] = self
        defer { threadDictionary[Self.key] = before }
        return try body()
    }

    func takeMessages() -> [Message] {
        defer { messages = [] }
        return messages
    }
}

final class SQLServerConnection: DatabaseConnection, @unchecked Sendable {
    /// Everything that touches `connection` runs here, one thing at a time,
    /// but for `dbrequestcancel`.
    private let queue = DispatchQueue(label: "ttyrant.sqlserver.connection", qos: .userInitiated)
    private var connection: OpaquePointer?
    /// Holds the tunnel open.
    private let endpoint: SQLServerEndpoint
    private let said = Said()

    /// What the session was like when last asked. Read and set on `queue`.
    private struct Session {
        var transactions = 0
        var options = 0
        /// Where names without a schema land: the user's own, which a session cannot change.
        var schema: String?

        var endsTransactionWhenStopped: Bool { options & 16384 != 0 }
        var opensTransactions: Bool { options & 2 != 0 }
    }
    private var session = Session()
    private var leftSomething = false
    /// Whether an export is reading, between `startFetch` and `endFetch`.
    private var isFetching = false
    /// The columns it reads.
    private var fetched: [QueryResult.Column] = []

    /// Guards what `cancel` shares with a running query.
    private let lock = NSLock()
    private var isRunning = false
    private var userCanceled = false
    /// When the batch that runs now had been sent; nil until it has.
    private var sentAt: ContinuousClock.Instant?
    /// Whether the first statement of the batch failed. The server says why, but for a few times.
    private var hasFailedUnsaid = false
    /// Whether the server has said anything of the batch that runs now: then it has begun.
    private var hasBegun = false
    /// Whether what runs now is not to be stopped. The connection is given up all the same when the server does not answer.
    private var isUnstoppable = false
    /// How long a stop waits for that.
    private var grace = shortGrace
    /// Whether a mode is on in which the signal would show, or would not come. Read and set on `queue`.
    private var hidesSignal = false

    /// Counts the batches sent, so that a stop that waits reaches only its own.
    private var batchNumber = 0
    /// The last of them that a stop was asked for.
    private var stoppedNumber = 0
    /// Whether the session has something the user would lose with it.
    private var holdsState = false

    /// How long the server may take to answer a stop, before the connection is given up. When the network has gone
    /// silent no answer comes, and the reader would wait for it without end. But a server that undoes a large
    /// change is as silent, so it gets longer where the session is worth waiting for.
    private static let patience = Duration.seconds(10), patienceWithState = Duration.seconds(60)

    /// SQL Server 2025 puts off a stop that comes before the batch has begun until the batch is done, and nothing
    /// sent after it changes that; 2022 does not. So a stop waits until the server has said something of the batch.
    /// Of 1,622 sent after that none was put off, of 50 sent before it 44 were. Most queries say nothing
    /// until they end, so there the driver puts a signal before the batch: `SQLServerBatch.takesSignal`.
    ///
    /// Where nothing is heard the stop goes out after a while all the same. Without a signal that is a guess: on a server with
    /// two busy cores 1 batch in 100 took more than 250 ms to begin, and the slowest 1.8 s. With one it is for a
    /// batch that waits for a lock before it begins, as the server reads all of it first.
    private static let shortGrace = Duration.milliseconds(250), graceUnsignaled = Duration.seconds(2), graceSignaled = Duration.seconds(5)

    let summary: String
    let place: ServerPlace?
    let database: String?
    /// Azure SQL Database, where each database is much like a server of its own. Not Managed Instance.
    private let isAzureDatabase: Bool
    /// The catalog of 2014 and older lacks views that the details of a table are read from. Azure's own version says nothing of the sort.
    let isBefore2016: Bool
    /// SQL Server 2025 and later. Azure says that it is version 12.
    private let putsOffStops: Bool

    /// The library sets up its own state once, before the first connection.
    static let libraryReady: Void = {
        dbinit()
        dbsetlogintime(10)
        // Without handlers it prints what is said.
        dberrhandle { _, _, number, reason, text, _ in
            Said.current?.hearLibrary(number, text.map { String(cString: $0) } ?? "", reason: reason)
            return Int32(INT_CANCEL)
        }
        dbmsghandle { _, number, state, severity, text, _, procedure, line in
            // Which database and language it is now.
            guard number != 5701, number != 5703 else { return 0 }
            guard let said = Said.current else { return 0 }
            said.begin()
            guard !said.isSignal(state: state, severity: severity, text) else { return 0 }
            said.hear(severity: severity) {
                .init(
                    number: number, severity: severity, text: text.map { String(cString: $0) } ?? "",
                    procedure: procedure.map { String(cString: $0) } ?? "", line: Int(line))
            }
            return 0
        }
    }()

    /// What other clients set, and the library does not: without the ANSI options 1/0 is NULL, and without
    /// the text size a long value is cut at 4,096 bytes with no error.
    private static let setup = """
        set ansi_nulls, ansi_padding, ansi_warnings, arithabort, concat_null_yields_null, quoted_identifier, ansi_null_dflt_on on;
        set numeric_roundabort, implicit_transactions, cursor_close_on_commit off;
        set textsize 2147483647;
        select cast(serverproperty('ProductVersion') as varchar(40)), cast(serverproperty('EngineEdition') as int), db_name(), @@options, schema_name(), suser_sname()
        """

    static func connect(_ endpoint: SQLServerEndpoint) async throws -> SQLServerConnection {
        // Asked for each time, as it is not kept.
        let token = endpoint.signIn == .entra ? try await EntraToken().ask(tenant: endpoint.tenant) : nil
        return try await withCheckedThrowingContinuation { continuation in
            // Connecting blocks, on the network and on name lookup.
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try SQLServerConnection(endpoint, token: token) })
            }
        }
    }

    init(_ endpoint: SQLServerEndpoint, token: String? = nil) throws {
        self.endpoint = endpoint
        let opened = try endpoint.open(token: token)
        connection = opened
        let row: [String?]
        do {
            row = try Self.ask(Self.setup, opened, said).last ?? []
        } catch {
            dbclose(opened)
            connection = nil
            throw error
        }
        guard row.count == 6 else {
            dbclose(opened)
            connection = nil
            throw DatabaseError(kind: .connection, message: "The server did not say what it is.")
        }
        session.options = row[3].flatMap(Int.init) ?? 0
        session.schema = row[4]
        database = row[2]
        isAzureDatabase = row[1] == "5"
        isBefore2016 = Self.isBefore2016(version: row[0] ?? "", edition: row[1] ?? "")
        let user = endpoint.signIn == .entra ? row[5] ?? "Entra ID" : endpoint.user
        let place = ServerPlace(
            login: "\(user)@\(endpoint.host):\(endpoint.port)", product: Self.product(version: row[0] ?? "", edition: row[1] ?? ""))
        self.place = place
        summary = "\(place.login)/\(row[2] ?? ""), \(place.product)"
        putsOffStops = (row[0]?.split(separator: ".").first.flatMap { Int($0) } ?? 0) >= 17
    }

    deinit {
        // Nothing else can be using it now.
        if let connection { dbclose(connection) }
    }

    /// SQL Database, Synapse, Managed Instance and Fabric.
    private static let azureEditions = ["5", "6", "8", "9", "11", "12"]

    static func isBefore2016(version: String, edition: String) -> Bool {
        !azureEditions.contains(edition) && version.split(separator: ".").first.flatMap { Int($0) }.map { $0 < 13 } ?? false
    }

    static func product(version: String, edition: String) -> String {
        if azureEditions.contains(edition) { return "Azure SQL" }
        let years = ["17": "2025", "16": "2022", "15": "2019", "14": "2017", "13": "2016", "12": "2014", "11": "2012"]
        let major = version.split(separator: ".").first.map(String.init) ?? ""
        return "SQL Server \(years[major] ?? version)"
    }

    // MARK: What the app asks

    func run(_ sql: String, rowLimit: Int) async throws -> [QueryResult] {
        let stop = StopRequest()
        return try await withTaskCancellationHandler {
            try await onQueue { try self.runScript(sql, rowLimit: rowLimit, stop) }
        } onCancel: {
            stop.make()
            self.cancel()
        }
    }

    /// The library only marks the connection and wakes the thread that reads, which
    /// tells the server. The lock is held throughout, so a stop meant for one query
    /// cannot reach the next: `finish` takes it before the query counts as over.
    func cancel() {
        lock.withLock {
            guard isRunning else { return }
            userCanceled = true
            requestStop()
        }
    }

    /// With the lock held. Until the batch is sent there is nothing to stop, and `dispatch` comes here again after that.
    /// But the sending can hang as well, so the wait for the server begins at once.
    private func requestStop() {
        guard let connection else { return }
        let early = hasBegun || isUnstoppable ? .zero : sentAt.map { max(.zero, grace - (ContinuousClock.now - $0)) } ?? .zero
        if isUnstoppable {} else if early > .zero { whileThisRuns(after: early) { dbrequestcancel($0) } } else if sentAt != nil { dbrequestcancel(connection) }
        guard stoppedNumber != batchNumber else { return }
        stoppedNumber = batchNumber
        // The read or the write then ends, and the connection counts as lost.
        whileThisRuns(after: early + (holdsState ? Self.patienceWithState : Self.patience)) { shutdown(dbiordesc($0), SHUT_RDWR) }
    }

    /// The server has said something of the batch, so it takes a stop now.
    private func begin() {
        lock.withLock {
            guard !hasBegun else { return }
            hasBegun = true
            if userCanceled { requestStop() }
        }
    }

    /// Does something later, with the lock held, if the batch that runs now still does. Called with the lock held.
    private func whileThisRuns(after delay: Duration, _ body: @escaping @Sendable (OpaquePointer) -> Void) {
        let number = batchNumber
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + delay / .seconds(1)) { [weak self] in
            guard let self else { return }
            lock.withLock {
                guard self.isRunning, self.batchNumber == number, let connection = self.connection else { return }
                body(connection)
            }
        }
    }

    func close() async {
        try? await onQueue {
            guard let connection = self.connection else { return }
            self.lock.withLock { self.connection = nil }
            dbclose(connection)
        }
    }

    /// On Azure SQL Database only `master` has them all, and `has_dbaccess` is NULL for any but the one the session is on.
    /// So one that the login may not open can be among them.
    func databases() async throws -> [String] {
        guard isAzureDatabase else { return try await names("where has_dbaccess(name) = 1") }
        if database == Self.master { return try await names() }
        var endpoint = endpoint
        endpoint.database = Self.master
        let master: SQLServerConnection
        do {
            master = try await Self.connect(endpoint)
        } catch let error as DatabaseError where Self.isRefusal(error) {
            return [database].compactMap { $0 }
        }
        let listed = try await master.names()
        await master.close()
        return listed
    }

    private static let master = "master"

    /// Whether the server does not let the login into `master`, and will not the next time either: it has no user there,
    /// is a user of its own database only, or comes from an address that only its database lets in.
    static func isRefusal(_ error: DatabaseError) -> Bool { ["4060", "916", "18456", "40615"].contains(error.code) }

    private func names(_ condition: String = "") async throws -> [String] {
        try await run("select name from sys.databases \(condition) order by name", rowLimit: .max).first?.rows.compactMap { $0[0] } ?? []
    }

    func currentDatabase() async -> String? {
        try? await onQueue { self.connection.flatMap { dbname($0) }.map { String(cString: $0) } }
    }

    func reasonToStayOpen() async -> String? {
        try? await onQueue {
            guard self.connection != nil else { return nil }
            if self.session.transactions > 0 { return "in a transaction" }
            return self.leftSomething ? "holds session state (SET options, temporary tables, cursors, keys or an application role)" : nil
        }
    }

    func currentSchema() async -> String? { try? await onQueue { self.session.schema } }

    /// Only the one names land in, as no other can be chosen.
    func schemas() async throws -> [String] { await currentSchema().map { [$0] } ?? [] }

    func setSchema(_ name: String) async throws {
        guard let schema = await currentSchema(), schema != name else { return }
        throw DatabaseError(kind: .query, message: "SQL Server cannot change the schema of a session. Names without one are in \(schema).")
    }

    /// Computed columns, those of a temporal table's period and a rowversion.
    func columnsRefusingValues(in table: String) async throws -> Set<String>? {
        let name = SQLServerDriver.quoted(table, prefix: "N")
        let rows = try await run("""
            select name, case when is_computed = 1 or system_type_id = 189
                or isnull(columnproperty(object_id, name, 'GeneratedAlwaysType'), 0) <> 0 then 1 else 0 end
            from sys.columns where object_id = object_id(\(name)) and isnull(parsename(\(name), 3), db_name()) = db_name()
            """, rowLimit: .max).first?.rows ?? []
        return rows.isEmpty ? nil : Set(rows.filter { $0[1] == "1" }.compactMap { $0[0] })
    }

    func isInTransaction() async -> Bool {
        (try? await onQueue { self.connection != nil && self.session.transactions > 0 }) ?? false
    }

    /// The server says most of it at the end, so it is handed over then. What it finds wrong with a table comes as
    /// errors, of which the first is thrown and the others are messages.
    func maintain(_ sql: String, onMessage: @escaping @Sendable (ServerMessage) -> Void) async throws {
        do {
            for message in try await run(sql, rowLimit: 1).flatMap(\.messages) { onMessage(message) }
        } catch let error as DatabaseError {
            for message in error.resultsBefore.flatMap(\.messages) { onMessage(message) }
            throw error
        }
    }

    /// Runs one batch of the driver's own, which only reads, and gives its results that have columns. It runs in a scope of its own, so
    /// that what it sets ends with it.
    func read(_ sql: String) async throws -> [QueryResult] {
        let stop = StopRequest()
        return try await withTaskCancellationHandler {
            try await onQueue { try self.readBatch(sql, stop) }
        } onCancel: {
            stop.make()
            self.cancel()
        }
    }

    /// Whoever changes a table holds a lock on its part of the catalog until the change is committed, and that can be long.
    private static let lockTimeout = 5_000, lockTimedOut = "1222"

    private func readBatch(_ sql: String, _ stop: StopRequest) throws -> [QueryResult] {
        let connection = try open()
        start(stop)
        lock.withLock { holdsState = leftSomething || session.transactions > 0 }
        said.forget()
        // An error ends only its statement, and each of the next ones would wait for the lock as long again.
        // With XACT_ABORT on, one would end the user's transaction.
        let text = "set nocount on; set xact_abort off; set rowcount 0; set lock_timeout \(Self.lockTimeout);\nbegin try\n\(sql)\nend try begin catch throw; end catch"
        let batch = SQLServerBatch(text: "exec sys.sp_executesql \(SQLServerDriver.quoted(text, prefix: "N"))", offset: 0, count: 1, words: [])
        var gathered = Gathered()
        let outcome = send(batch, connection, rowLimit: .max, readsToEnd: true, into: &gathered)
        finish(connection)
        if var error = outcome.error {
            // They are about the text above.
            (error.position, error.detail) = (nil, error.kind == .query ? nil : error.detail)
            if error.code == Self.lockTimedOut {
                error.message = "Another session is changing it, and has not committed that yet."
                error.hint = "Try again once it is done."
            }
            throw error
        }
        return gathered.results.filter { !$0.columns.isEmpty }
    }

    /// SQL Server has no read-only transaction, so it runs in one that is rolled back whatever
    /// happens, and what could end that one or reach past it is refused.
    func fetch(
        _ sql: String, batchSize: Int, limit: Int?,
        handle: @escaping @Sendable (_ columns: [QueryResult.Column], _ rows: [[String?]]) async throws -> Bool
    ) async throws {
        let stop = StopRequest()
        try await withTaskCancellationHandler {
            do {
                let columns = try await onQueue { try self.startFetch(sql, stop) }
                var handed = 0
                while true {
                    try Task.checkCancellation()
                    let count = min(batchSize, (limit ?? .max) - handed)
                    guard count > 0 else { break }
                    let rows = try await onQueue { try self.fetchRows(count) }
                    handed += rows.count
                    guard try await handle(columns, rows), rows.count == count else { break }
                }
            } catch {
                try? await onQueue { self.endFetch() }
                throw error
            }
            try await onQueue { self.endFetch() }
        } onCancel: {
            stop.make()
            self.cancel()
        }
    }

    // MARK: On the queue

    func onQueue<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try self.said.hears(body) }) }
        }
    }

    private func open() throws -> OpaquePointer {
        guard let connection else { throw DatabaseError(kind: .connection, message: "The connection is closed.") }
        guard dbdead(connection) == 0 else { throw Self.lost }
        return connection
    }

    private static let lost = DatabaseError(kind: .connection, message: "The connection to the server was lost.")

    /// The same, when the server said why.
    private static func lost(_ reason: DatabaseError?) -> DatabaseError {
        guard var error = reason else { return lost }
        error.kind = .connection
        error.detail = lost.message
        return error
    }

    /// `stop` is made before `cancel` is called, so one that came too early to find this running is seen here.
    private func start(_ stop: StopRequest) {
        lock.withLock {
            isRunning = true
            // So that what waits for the last batch does not take this for it.
            batchNumber += 1
            userCanceled = stop.isMade
            sentAt = nil
            holdsState = false
        }
    }

    private var isCanceled: Bool { lock.withLock { userCanceled } }

    /// Whether `cancel` finds something to stop. For the tests.
    var takesAStop: Bool { lock.withLock { isRunning } }

    /// Makes the connection fit for the next query. From the moment the lock is
    /// had, no request to stop is on its way; one that came just as the query ended is
    /// still marked on the connection, and `dbcancel` takes that off.
    private func finish(_ connection: OpaquePointer) {
        let wasCanceled = lock.withLock {
            isRunning = false
            return userCanceled
        }
        if wasCanceled { dbcancel(connection) }
    }

    private func canceled(_ results: [QueryResult]) -> DatabaseError {
        DatabaseError(kind: .canceled, message: "The query was stopped.", resultsBefore: results)
    }

    /// After an error the server can have undone it all the same.
    private static func stoppedTooLate(hasFailed: Bool) -> ServerMessage {
        ServerMessage(
            level: .warning, text: "The stop came too late. The query had run to its end" + (hasFailed ? "." : ", and what it changed was not undone."),
            notice: "Stop came too late")
    }

    /// A lost connection, not only a stop, so that the next run makes a new one.
    private static let stoppedAndLost = DatabaseError(
        kind: .connection, message: "The query was stopped, and the connection was lost.", detail: "The server did not answer the stop.")

    private func runScript(_ sql: String, rowLimit: Int, _ stop: StopRequest) throws -> [QueryResult] {
        let connection = try open()
        // Before the looking through and the splitting, which take a while for a large script: a stop meanwhile counts.
        start(stop)
        // The library would send only what is before it.
        guard !sql.utf8.contains(0) else {
            finish(connection)
            throw DatabaseError(kind: .query, message: "The text has a NUL character in it, which cannot be sent.")
        }
        let batches = SQLServerBatch.batches(in: sql)
        let before = session
        said.forget()
        var gathered = Gathered()
        var problem: DatabaseError?
        var wasStopped = false
        var ran: [SQLServerBatch] = []
        // Of all batches so far, kept as they come: a script can have thousands.
        var mayLeave = leftSomething
        var mayAbort = session.endsTransactionWhenStopped
        var mayBeInTransaction = session.transactions > 0 || session.opensTransactions

        script: for (index, batch) in batches.enumerated() {
            ran.append(batch)
            mayLeave = mayLeave || batch.mayLeaveSomething
            mayAbort = mayAbort || batch.mentions(["xact_abort"])
            mayBeInTransaction = mayBeInTransaction || batch.mentions(["tran", "transaction", "implicit_transactions"])
            lock.withLock { holdsState = mayLeave || mayBeInTransaction }
            // With XACT_ABORT on, stopping a batch rolls back the transaction it is in, the user's too. Then what is past
            // the row limit is read and thrown away. The answer of a procedure is always read, as it can do both by itself.
            let readsToEnd = batch.runsProcedure || (mayAbort && mayBeInTransaction)
            for turn in 0..<batch.count {
                if isCanceled {
                    problem = canceled([])
                    break script
                }
                let outcome = send(batch, connection, rowLimit: rowLimit, readsToEnd: readsToEnd, into: &gathered)
                if let error = outcome.error {
                    problem = error
                    break script
                }
                guard outcome.wasStopped else { continue }
                wasStopped = true
                if batch.isOneQuery { continue }
                gathered.results[gathered.results.count - 1].mayHaveSkippedRest = true
                // What comes next may count on what was not run.
                let isLast = index == batches.count - 1 && turn == batch.count - 1
                if !batch.onlyReads, !isLast { break script }
            }
        }
        finish(connection)
        gathered.sayWhatIsLeftOut(messages: said.messagesLeftOut, errors: said.errorsLeftOut)
        var results = gathered.results

        leftSomething = mayLeave
        // Not asked when nothing can have changed: it would replace the @@ROWCOUNT the
        // user's next statement may be about. An error can end a transaction.
        if dbdead(connection) == 0, wasStopped || (before.transactions > 0 && problem != nil) || before.opensTransactions || ran.contains(where: \.mayChangeSession) {
            readSession(connection)
        }
        // The server rolls back what a lost connection had open.
        let lostTransaction = before.transactions > 0 && (session.transactions == 0 || dbdead(connection) != 0)
        if var problem {
            problem.resultsBefore = results
            // Words of the script's own may have ended it.
            if lostTransaction, !ran.contains(where: { $0.mentions(["commit", "rollback"]) }) { problem.rolledBackBefore = true }
            throw problem
        }
        if wasStopped, lostTransaction, let last = results.indices.last, !ran.contains(where: { $0.mentions(["commit", "rollback"]) }) {
            results[last].messages.append(ServerMessage(
                level: .warning, text: "Stopping at the row limit rolled back the open transaction.", notice: "Transaction rolled back"))
        }
        // Without a COMMIT in it, the script was going to leave it open.
        if wasStopped, session.transactions > before.transactions, let last = results.indices.last, ran.contains(where: { $0.mentions(["commit", "rollback"]) }) {
            results[last].messages.append(ServerMessage(
                level: .warning, text: "Stopping at the row limit left a transaction open. Commit it or roll it back.", notice: "Transaction left open"))
        }
        return results.isEmpty ? [QueryResult(status: "Done")] : results
    }

    private func readSession(_ connection: OpaquePointer) {
        // Not the last row: with SET STATISTICS on, a plan can follow.
        guard let row = (try? Self.ask("select @@trancount, @@options, schema_name()", connection, said))?.first(where: { $0.count == 3 })
        else { return }
        session = Session(transactions: row[0].flatMap(Int.init) ?? 0, options: row[1].flatMap(Int.init) ?? 0, schema: row[2])
    }

    /// The results of a script. A loop can give one for each of its turns, so past
    /// the first of them, counts that follow each other are put together.
    struct Gathered {
        static let mostCounts = 100
        /// The most results it keeps. A loop without an end can give a million in a second, and the app
        /// shows a list of them.
        static let mostResults = 1000

        private var leftOut = 0
        var isFull: Bool { results.count >= Self.mostResults }

        private(set) var counts = 0
        /// How many statements the last result is for, when that is several.
        private var together = 0
        var results: [QueryResult] = []

        mutating func add(_ result: QueryResult) {
            guard result.columns.isEmpty, let count = result.rowsAffected else {
                together = 0
                keep(result)
                return
            }
            counts += 1
            if counts > Self.mostCounts, result.messages.isEmpty, let last = results.last, last.columns.isEmpty, let before = last.rowsAffected {
                together = max(together, 1) + 1
                results[results.count - 1].rowsAffected = before + count
                results[results.count - 1].status = Self.affected(before + count) + " in \(together) statements"
                return
            }
            together = 0
            keep(result)
        }

        /// What the server said with one that is left out goes to the last.
        private mutating func keep(_ result: QueryResult) {
            guard isFull else { return results.append(result) }
            leftOut += 1
            results[results.count - 1].messages += result.messages
        }

        /// How many results and messages there are, as `DatabaseError.place` counts them.
        var size: Int { results.reduce(results.count) { $0 + $1.messages.count } }

        /// Puts a message where `place` says, which counts as `size` does.
        mutating func insert(_ message: ServerMessage, at place: Int) {
            var left = place
            for index in results.indices {
                let size = results[index].messages.count + 1
                if left <= size {
                    let isBefore = left <= results[index].messagesBefore
                    results[index].messages.insert(message, at: isBefore ? left : left - 1)
                    if isBefore { results[index].messagesBefore += 1 }
                    return
                }
                left -= size
            }
            var alone = QueryResult(status: "Done")
            (alone.messages, alone.messagesBefore) = ([message], 1)
            results.append(alone)
        }

        /// At the very end, so that no place before it changes.
        mutating func sayWhatIsLeftOut(messages: Int, errors: Int) {
            guard let last = results.indices.last else { return }
            let all = [(leftOut, Self.mostResults, "results"), (messages, Said.most, "messages"), (errors, Said.most, "errors")]
            results[last].messages.append(contentsOf: all.filter { $0.0 > 0 }.map { count, most, what in
                ServerMessage(level: .warning, text: "Only the first \(most.formatted()) \(what) are kept. \(count.formatted()) more \(count == 1 ? "was" : "were") left out.")
            })
        }

        static func affected(_ count: Int) -> String { "\(count) \(count == 1 ? "row" : "rows") affected" }
    }

    private struct Outcome {
        /// The first; later ones are messages, as the batch goes on after most.
        var error: DatabaseError?
        /// Whether it was stopped at the row limit.
        var wasStopped = false
    }

    /// Sends a batch and waits for the first of its answer. False when it
    /// was stopped before that: then nothing is sent.
    private func dispatch(_ batch: SQLServerBatch, _ connection: OpaquePointer) -> Bool {
        hidesSignal = hidesSignal || batch.changesWhatIsRun
        let hasSignal = putsOffStops && !hidesSignal && batch.takesSignal
        let isWanted = lock.withLock {
            sentAt = nil
            hasBegun = false
            grace = !putsOffStops ? Self.shortGrace : hasSignal ? Self.graceSignaled : Self.graceUnsignaled
            batchNumber += 1
            return !userCanceled
        }
        guard isWanted else { return false }
        said.startBatch()
        said.expect(signal: hasSignal)
        said.onFirstWord = { [unowned self] in begin() }
        defer { said.onFirstWord = nil }
        dbfreebuf(connection)
        if hasSignal { dbcmd(connection, SQLServerBatch.signal) }
        // Added to what is there.
        dbcmd(connection, batch.text)
        hasFailedUnsaid = false
        guard dbsqlsend(connection) == SUCCEED else { return true }
        lock.withLock {
            sentAt = .now
            // One that came while it was being sent.
            if userCanceled { requestStop() }
        }
        hasFailedUnsaid = dbsqlok(connection) == FAIL
        // It returns at the first of the answer, which need not be a message.
        said.begin()
        return true
    }

    private func send(_ batch: SQLServerBatch, _ connection: OpaquePointer, rowLimit: Int, readsToEnd: Bool, into gathered: inout Gathered) -> Outcome {
        var outcome = Outcome()
        /// Whether one of the results is this batch's.
        var hasResult = false
        /// Whether a statement of it has come to its end.
        var isPastFirst = false
        /// Messages from before the first result.
        var early: [ServerMessage] = []
        var places: SQLServerBatch.Places?

        /// Whether one of what was said since the last time is an error.
        @discardableResult func listen() -> Bool {
            for message in said.takeMessages() {
                let isError = message.severity > 10
                if isError, outcome.error == nil {
                    var error = Self.error(message, in: batch)
                    error.place = gathered.size + early.count
                    outcome.error = error
                    continue
                }
                var told = ServerMessage(level: isError ? .error : .info, text: message.text)
                // As `error` has it: not for a line of a routine that was called, or of text run with EXEC.
                if isError, batch.makesModule || (message.procedure.isEmpty && !batch.runsText) {
                    let known = places ?? SQLServerBatch.Places(batch)
                    places = known
                    told.position = known.position(line: message.line, message: message.text)
                }
                if hasResult { gathered.results[gathered.results.count - 1].messages.append(told) } else { early.append(told) }
            }
            return said.takeFailure()
        }
        func add(_ result: QueryResult) {
            var result = result
            result.messagesBefore = early.count
            result.messages = early + result.messages
            early = []
            hasResult = true
            gathered.add(result)
        }

        guard dispatch(batch, connection) else {
            outcome.error = canceled([])
            return outcome
        }
        var mayBeSignal = said.hasHeardSignal
        while true {
            // After a stop as well, up to the server's answer to it: it can have come too late, and then these are the results.
            let code = dbresults(connection)
            let hasFailed = listen()
            if code == NO_MORE_RESULTS || dbdead(connection) != 0 { break }
            // The end of the driver's own statement, before those of the batch.
            if mayBeSignal, code == SUCCEED, dbnumcols(connection) == 0, dbdonecommand(connection) == Self.raiserrorCommand {
                mayBeSignal = false
                continue
            }
            mayBeSignal = false
            guard code == SUCCEED else {
                // A statement failed, and the next can be fine. With nothing said there is no next.
                if hasFailed { continue }
                // Or it is the answer to the stop.
                hasFailedUnsaid = !isCanceled
                break
            }
            guard dbnumcols(connection) > 0 else {
                isPastFirst = true
                // One for a SELECT without columns, a SET or a DECLARE is of a variable that was given a value.
                // One for a procedure is of its RETURN, always 1: those of its statements came before it.
                if dbiscount(connection) != 0, ![Self.selectCommand, Self.procedureCommand].contains(dbdonecommand(connection)) {
                    let count = Int(dbcount(connection))
                    add(QueryResult(status: Gathered.affected(count), rowsAffected: count))
                }
                continue
            }
            let readsToEnd = readsToEnd || (batch.mayReturnWhatItChanges && (isPastFirst || !batch.startsWithQuery))
            isPastFirst = true
            var result = QueryResult(columns: Self.columns(connection))
            // Which columns they are is asked only when rows are to be edited: `editability`.
            result.source = .init(sql: batch.text, columns: Array(repeating: nil, count: result.columns.count))
            result.source?.session = whereNamesLand
            var status: STATUS
            if Self.isDocument(result.columns) {
                (result.rows, status) = Self.document(connection)
            } else {
                status = dbnextrow(connection)
            }
            while status == REG_ROW {
                if result.rows.count < rowLimit {
                    result.rows.append(Self.row(connection, count: result.columns.count))
                } else {
                    result.isCutShort = true
                    guard readsToEnd else { break }
                }
                status = dbnextrow(connection)
            }
            if !result.isCutShort { result.status = "\(result.rows.count) \(result.rows.count == 1 ? "row" : "rows")" }
            if result.columns.contains(where: { $0.typeName == "sql_variant" }), !result.rows.isEmpty, !gathered.isFull {
                result.messages.append(ServerMessage(level: .warning, text: Self.variantProblem))
            }
            // One that failed before its first row did not get here: `dbresults` says so.
            // What was said until now can be about the statement before it.
            add(result)
            if result.isCutShort, !readsToEnd {
                dbcancel(connection)
                _ = said.takeMessages()
                outcome.wasStopped = !isCanceled
                break
            }
            // It can fail after its last row, too.
            if !listen(), !hasFailed, status == FAIL { hasFailedUnsaid = !isCanceled }
        }

        let first = outcome.error
        let isStopped = isCanceled, isLate = isStopped && dbdead(connection) == 0 && dbendedbyitself(connection) != 0
        if isStopped, !isLate {
            outcome.error = dbdead(connection) != 0 ? Self.stoppedAndLost : canceled([])
        } else if dbdead(connection) != 0 {
            outcome.error = Self.lost(said.lastError.map { Self.error($0, in: batch) })
        } else if outcome.error == nil, let failed = said.libraryErrors.first(where: { $0.number != Int32(SYBESMSG) && !Self.isReplaced($0.number) }) {
            outcome.error = DatabaseError(kind: .query, message: failed.text, code: String(failed.number))
        } else if outcome.error == nil, hasFailedUnsaid {
            outcome.error = Self.unsaid
        }
        // What is left of the answer would be in the way of the next batch.
        if hasFailedUnsaid, dbdead(connection) == 0 { dbcancel(connection) }
        if !early.isEmpty { add(QueryResult(status: "Done")) }
        // The stop, or the lost connection, is the run's error now.
        if let first, let place = first.place, first.message != outcome.error?.message {
            gathered.insert(ServerMessage(level: .error, text: first.message, position: first.position), at: place)
        }
        if said.libraryErrors.contains(where: { Self.isReplaced($0.number) }), let last = gathered.results.indices.last {
            gathered.results[last].messages.append(ServerMessage(level: .warning, text: Self.replaced))
        }
        if isLate {
            if gathered.results.isEmpty { add(QueryResult(status: "Done")) }
            gathered.results[gathered.results.count - 1].messages.append(Self.stoppedTooLate(hasFailed: outcome.error != nil))
        }
        return outcome
    }

    /// A SELECT, as the server's count for it says.
    private static let selectCommand: DBINT = 0xc1
    /// A RAISERROR, as the driver's signal is.
    private static let raiserrorCommand: DBINT = 0xf6
    /// The end of a procedure.
    private static let procedureCommand: DBINT = 0xe0

    /// Whether it is what `FOR JSON` or `FOR XML` makes: one text, which the server sends in
    /// pieces of some 2,000 characters, each a row.
    private static func isDocument(_ columns: [QueryResult.Column]) -> Bool {
        columns.count == 1 && ["JSON_F52E2B61-18A1-11d1-B105-00805F49916B", "XML_F52E2B61-18A1-11d1-B105-00805F49916B"].contains(columns[0].name)
    }

    /// All its pieces as the one value they are, and how reading them ended.
    private static func document(_ connection: OpaquePointer) -> ([[String?]], STATUS) {
        var text = "", hasPiece = false
        var status = dbnextrow(connection)
        while status == REG_ROW {
            // In place: a copy for each piece takes time with the square of the size.
            text.append(row(connection, count: 1)[0] ?? "")
            hasPiece = true
            status = dbnextrow(connection)
        }
        return (hasPiece ? [[text]] : [], status)
    }

    private static let unsaid = DatabaseError(kind: .query, message: "The statement failed, and the server did not say why.")

    /// Whether a library error is only about characters: the rows go on.
    private static func isReplaced(_ number: Int32) -> Bool { [Int32(SYBEICONVI), Int32(SYBEICONVPARTIAL)].contains(number) }
    private static let replaced = "Some characters could not be converted. They are missing or shown as question marks."

    private static let variantProblem = "sql_variant values cannot be shown. Use CAST to give them a type."

    /// What Azure SQL Database says to a `USE` of another database.
    private static let cannotUse = 40508

    static func error(_ message: Said.Message, in batch: SQLServerBatch) -> DatabaseError {
        // The server ends the session after one of severity 20 or more.
        var error = DatabaseError(kind: message.severity >= 20 ? .connection : .query, message: message.text, code: String(message.number))
        if message.number == cannotUse { error.hint = "Choose the database in the tab's menu." }
        // One in a routine that the batch makes has its line in the batch, and the routine's name.
        if message.procedure.isEmpty, batch.runsText, !batch.makesModule {
            error.detail = "At line \(message.line) of the batch, or of the text it runs with EXEC."
        } else if message.procedure.isEmpty || batch.makesModule {
            error.position = batch.position(line: message.line, message: message.text).map { $0 + batch.offset }
        } else {
            error.detail = "In \(message.procedure), line \(message.line)."
        }
        return error
    }

    private static func columns(_ connection: OpaquePointer) -> [QueryResult.Column] {
        // The last can be one for the client library, as the ROWSTAT of a cursor's FETCH is.
        var count = dbnumcols(connection)
        while count > 1, dbcolhidden(connection, count) != 0 { count -= 1 }
        var columns = (1...count).map { index in
            let (type, isIdentity) = declaration(connection, index)
            // The server declares a rowversion as binary(8). Only this tells them apart.
            let isRowVersion = dbcolutype(connection, index) == Self.rowVersion
            return QueryResult.Column(
                name: dbcolname(connection, index).map { String(cString: $0) } ?? "", typeName: isRowVersion ? "rowversion" : type,
                isIdentity: isIdentity, refusesValues: isRowVersion)
        }
        // The server gives `count(*)` no name, and an INSERT cannot do without.
        var taken = Set(columns.map { $0.name.lowercased() })
        for index in columns.indices where columns[index].name.isEmpty {
            var name = "column\(index + 1)"
            while taken.contains(name) { name += "_" }
            taken.insert(name)
            columns[index].name = name
        }
        return columns
    }

    /// The user type of a rowversion, or timestamp, column.
    private static let rowVersion: DBINT = 80

    /// The type as the server declares it, such as `nvarchar(50)`, and whether the server numbers the rows with it.
    private static func declaration(_ connection: OpaquePointer, _ index: Int32) -> (type: String, isIdentity: Bool) {
        var column = DBCOL2()
        column.SizeOfStruct = DBINT(MemoryLayout<DBCOL2>.size)
        let isKnown = withUnsafeMutablePointer(to: &column) {
            $0.withMemoryRebound(to: DBCOL.self, capacity: 1) { dbtablecolinfo(connection, index, $0) == SUCCEED }
        }
        let name = isKnown ? withUnsafeBytes(of: column.ServerTypeDeclaration) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) } : ""
        // A CLR type, such as geometry, does not come with its name.
        return (name.isEmpty ? "udt" : name.lowercased(), isKnown && column.Identity != 0)
    }

    private static func row(_ connection: OpaquePointer, count: Int) -> [String?] {
        (1...Int32(count)).map { index in
            guard let data = dbdata(connection, index) else { return nil }
            let type = dbcoltype(connection, index)
            return type == SQLServerValue.variant ? "(sql_variant)" : SQLServerValue.text(type, data, dbdatlen(connection, index), connection)
        }
    }

    /// Runs statements of the driver's own, which nobody can stop, and gives all their rows.
    private static func ask(_ sql: String, _ connection: OpaquePointer, _ said: Said) throws -> [[String?]] {
        try said.hears {
            said.forget()
            dbfreebuf(connection)
            dbcmd(connection, sql)
            dbsqlexec(connection)
            var rows: [[String?]] = []
            while dbresults(connection) == SUCCEED {
                let count = Int(dbnumcols(connection))
                while dbnextrow(connection) == REG_ROW { rows.append(row(connection, count: count)) }
            }
            dbcancel(connection)
            if dbdead(connection) != 0 { throw lost }
            if let failed = said.takeMessages().first(where: { $0.severity > 10 }) {
                throw DatabaseError(kind: .query, message: failed.text, code: String(failed.number))
            }
            return rows
        }
    }

    // MARK: Saving rows

    /// The database and the schema that names without one are looked for in. On the queue.
    var whereNamesLand: [String] { [connection.flatMap { dbname($0) }.map { String(cString: $0) } ?? "", session.schema ?? ""] }

    /// Runs several batches of the driver's own, on the queue and as one run, which a stop ends wherever it is.
    func inOneRun<T: Sendable>(_ body: @escaping @Sendable (StopRequest) throws -> T) async throws -> T {
        let stop = StopRequest()
        return try await withTaskCancellationHandler {
            try await onQueue {
                let connection = try self.open()
                self.startSaving(stop)
                defer {
                    self.finish(connection)
                    if dbdead(connection) == 0 { self.readSession(connection) }
                }
                return try body(stop)
            }
        } onCancel: {
            stop.make()
            self.cancel()
        }
    }

    private func startSaving(_ stop: StopRequest) {
        start(stop)
        lock.withLock { holdsState = leftSomething || session.transactions > 0 }
    }

    /// Only these rows and this statement count, whatever the session has set. What is set here ends with the batch. With XACT_ABORT on,
    /// an error would end the transaction the user has open, where going back to a savepoint is enough.
    private static let setupForRows = """
        set ansi_nulls, ansi_padding, ansi_warnings, arithabort, concat_null_yields_null, quoted_identifier, nocount on;
        set numeric_roundabort, xact_abort off; set rowcount 0; set textsize 2147483647;

        """

    /// Runs one batch in `inOneRun`, and gives its results that have columns. Throws for any error, also one after which it went on.
    func runForRows(_ sql: String) throws -> [QueryResult] {
        let connection = try open()
        said.forget()
        let batch = SQLServerBatch(
            text: "exec sys.sp_executesql \(SQLServerDriver.quoted(Self.setupForRows + sql, prefix: "N"))", offset: 0, count: 1,
            words: [.init(text: "exec", isNested: false)])
        var gathered = Gathered()
        if var error = send(batch, connection, rowLimit: .max, readsToEnd: true, into: &gathered).error {
            // They are about the text above.
            (error.position, error.place) = (nil, nil)
            throw error
        }
        return gathered.results.filter { !$0.columns.isEmpty }
    }

    /// Runs what a stop must not reach, in `inOneRun`: a stop that came before it, or comes meanwhile, ends what is run next.
    /// Only where the network has gone silent does one end this, with the connection.
    func runUnstopped(_ sql: String, _ stop: StopRequest) throws -> [[String?]] {
        let connection = try open()
        finish(connection)
        startSaving(stop)
        lock.withLock {
            isUnstoppable = true
            if userCanceled { requestStop() }
        }
        defer {
            lock.withLock { (isRunning, isUnstoppable) = (false, false) }
            startSaving(stop)
        }
        return try Self.ask(sql, connection, said)
    }

    func checkCanceled() throws { if isCanceled { throw canceled([]) } }

    // MARK: Fetching

    private func startFetch(_ sql: String, _ stop: StopRequest) throws -> [QueryResult.Column] {
        let connection = try open()
        if let refusal = SQLServerBatch.refusal(toRead: sql) { throw DatabaseError(kind: .query, message: refusal) }
        // Without the `GO` it may end in, which is not for the server.
        guard let batch = SQLServerBatch.batches(in: sql).first else { return [] }
        guard !sql.utf8.contains(0) else { throw DatabaseError(kind: .query, message: "The text has a NUL character in it, which cannot be sent.") }
        // The rollback after it would take the user's own work back as well.
        guard session.transactions == 0 else { throw DatabaseError(kind: .query, message: "A query cannot be exported in an open transaction.") }
        _ = try Self.ask("begin transaction", connection, said)
        isFetching = true
        fetched = []
        start(stop)
        guard dispatch(batch, connection) else { throw canceled([]) }
        while true {
            let code = dbresults(connection)
            try checkFetch(connection, batch)
            guard code == SUCCEED else {
                throw code == FAIL || hasFailedUnsaid ? Self.unsaid : DatabaseError(kind: .query, message: "The query returned no rows to export.")
            }
            if dbnumcols(connection) > 0 { break }
        }
        let columns = Self.columns(connection)
        fetched = columns
        guard !columns.contains(where: { $0.typeName == "sql_variant" }) else { throw DatabaseError(kind: .query, message: Self.variantProblem) }
        return columns
    }

    private func fetchRows(_ count: Int) throws -> [[String?]] {
        let connection = try open()
        var rows: [[String?]] = []
        var status = STATUS(REG_ROW)
        if Self.isDocument(fetched) {
            // Nothing is left of it when more is asked for.
            (rows, status) = Self.document(connection)
        }
        while status == REG_ROW, rows.count < count {
            status = dbnextrow(connection)
            guard status == REG_ROW else { break }
            rows.append(Self.row(connection, count: fetched.count))
        }
        try checkFetch(connection, nil)
        // What came before is not the whole result.
        if status == FAIL { throw Self.unsaid }
        return rows
    }

    private func checkFetch(_ connection: OpaquePointer, _ batch: SQLServerBatch?) throws {
        if isCanceled { throw canceled([]) }
        let errors = said.takeMessages().filter { $0.severity > 10 }
        let isLost = dbdead(connection) != 0
        guard let failed = isLost ? errors.last : errors.first else {
            if isLost { throw Self.lost }
            // A file with other characters in it than the table has must not pass for a good one.
            if let failed = said.libraryErrors.first(where: { $0.number != Int32(SYBESMSG) }) {
                throw DatabaseError(kind: .query, message: Self.isReplaced(failed.number) ? Self.unwritable : failed.text, code: String(failed.number))
            }
            return
        }
        var error = Self.error(failed, in: batch ?? SQLServerBatch(text: "", offset: 0, count: 1, words: []))
        if batch == nil { error.position = nil }
        if error.code == Self.needsSnapshot { error.message = Self.needsSnapshotHint }
        throw isLost ? Self.lost(error) : error
    }

    /// READ COMMITTED on a memory-optimized table is only for a query outside of a transaction.
    private static let needsSnapshot = "41368"
    private static let needsSnapshotHint =
        "An export runs in a transaction, and there a memory-optimized table needs a hint. Write WITH (SNAPSHOT) after its name in the query."

    private static let unwritable = "The export stopped: some characters could not be converted. Cast their column to nvarchar or varbinary."

    private func endFetch() {
        guard isFetching, let connection else { return }
        isFetching = false
        // Rows still to come are stopped, not read. While this waits for the server, a stop can still give the connection up.
        dbcancel(connection)
        lock.withLock { isRunning = false }
        // Takes off the mark of a stop that came just now, as `finish` does.
        dbcancel(connection)
        guard dbdead(connection) == 0 else { return }
        _ = try? Self.ask("if @@trancount > 0 rollback transaction", connection, said)
    }
}
