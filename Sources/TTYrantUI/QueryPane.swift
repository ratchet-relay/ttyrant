import AppKit
import DatabaseDriver
import SwiftUI
import MySQLDriver
import PostgresDriver
import TTYrantKit

/// The databases this build can talk to.
enum Drivers {
    static let registry = DriverRegistry([PostgresDriver(), MySQLDriver()])
    /// What a new query tab uses, and one whose connection line is no
    /// other driver's URL.
    static let standard = "postgres"
}

/// A query tab: a connection, an editor above, results below. It runs what
/// is typed and shows what comes back; nothing in it changes a row by itself.
@MainActor
final class QueryPane: NSObject, Pane {
    /// How saved state names it.
    static let kind = "query"

    /// For a tab on no saved connection, they follow its connection line.
    private var driverID: String
    private var driver: (any DatabaseDriver)?
    /// The saved connection it runs on, by id, or nil when none is chosen yet
    /// or the connection line says where.
    private(set) var savedConnectionID: String?
    /// Whether it runs where its connection line says: only a tab saved with
    /// a URL. A new one runs on a saved connection.
    private var usesURL: Bool
    /// The database on that connection's server, when it is not the one
    /// the connection names.
    private(set) var database: String?
    /// The schema unqualified names land in first, or nil for wherever the
    /// server has them land.
    private(set) var schema: String?
    /// Where the session is, as last heard from the server: what the bar
    /// shows when nothing was chosen.
    private var sessionDatabase: String?
    private var sessionSchema: String?
    /// The names the bar's menus list, once asked for; nil until then.
    private var databaseNames: [String]?
    private var schemaNames: [String]?
    /// Why a menu could not be filled, until it can.
    private var databaseProblem: String?
    private var schemaProblem: String?
    /// Goes up when what the menus list is for somewhere else, so names that
    /// arrive late are dropped.
    private var listing = 0
    private var showsSystemSchemas = false
    private weak var connections: ConnectionStore?
    /// The database the store was told this tab is connected to, while it is.
    private var reportedDatabase: String??
    /// What the session changed in a transaction that is still open: the
    /// panel, on a connection of its own, cannot see it yet.
    private var uncommitted = CatalogChanges()
    /// The names this tab read itself, for a database the Connections panel
    /// has not read.
    private var ownNames: OwnNames?
    private var readingNames: (key: String, task: Task<Void, Never>)?
    /// Where they were last read for because the user typed, and the
    /// connection as it was: one that has been corrected is worth another try.
    private var readFor: (target: QueryTarget, connection: SavedConnection)?
    /// Closes the connection once it has sat unused long enough.
    private var idleClose: Task<Void, Never>?
    private var connection: (any DatabaseConnection)?
    /// What the connection line said when the connection was made.
    private var connectedTo: String?
    private var running: Task<Void, Never>?
    /// True while a query, not a connection, is under way: only that can be canceled.
    private var querying = false
    private var results: [QueryResult] = []
    private var elapsed: Duration = .zero
    /// The SQL whose results are shown, for an export to run again.
    private var shownSQL: String?
    /// The schema unqualified names landed in when it ran, if known.
    private var shownSchema: String?
    /// Where it ran, which the bar may since have left.
    private var shownTarget: QueryTarget?
    private var exportSheet: NSWindow?
    /// Rows shown when a query ends in no LIMIT, and at most, from the settings.
    private var rowLimit = Appearance.defaultDatabaseRowLimit
    private var maxRows = Appearance.defaultDatabaseMaxRows
    /// The row cap the shown results ran with.
    private var shownCap = RowCap(count: Appearance.defaultDatabaseRowLimit, reason: .query)

    /// The saved query it is, or nil for a tab never saved.
    private(set) var file: SavedQuery?
    /// The view whose query it holds, made or still to be made, or nil for
    /// a tab of any other query.
    private(set) var viewTab: ViewTab?
    private var viewSheet: DialogSheet?

    /// The text there is nothing to save of: what the file has, or what the
    /// app put in a new tab. Nil when the file is gone or the text is all the
    /// user's.
    private var unedited: String?
    /// The state the title was last told with.
    private var wasEdited = false

    /// Closing the tab would lose text: it differs from its file's, or was
    /// typed into a tab never saved.
    var isEdited: Bool {
        if file == nil, editor.string.allSatisfy(\.isWhitespace) { return false }
        return editor.string != unedited
    }

    /// What the tab runs on, its title until it has a file.
    private var source = "Query"
    /// The file's name, with a dot before it while there are changes to save.
    var title: String { (viewTab?.title ?? file?.name).map { (isEdited ? "• " : "") + $0 } ?? source }
    var onTitleChange: (() -> Void)?
    var onDirectoryChange: (() -> Void)?
    var onClose: (() -> Void)?
    /// A run on a saved connection reached the database: the connection's
    /// id, the database, the names the SQL wrote before a dot, and the
    /// schema unqualified names land in, when known.
    var onRan: ((String, String?, [String], String?) -> Void)?

    /// The user types on a saved connection whose names nobody has read: the
    /// connection's id, the database, and the schema when known. The panel
    /// opens there and reads them. Without it the tab reads its own.
    var onNeedsNames: ((String, String?, String?) -> Void)?

    /// Asks before a session with something to lose is closed: the question,
    /// what would be lost, and the button. Tests answer.
    var confirm: @MainActor (String, String, String) -> Bool = { Confirm.ask($0, detail: $1, button: $2) }

    private let padded = PaddedView()
    let connectionPicker = TargetPicker(label: "Connection", icon: .plug, color: .systemGray)
    let databasePicker = TargetPicker(label: "Database", icon: .databaseFilled, color: .systemGreen)
    let schemaPicker = TargetPicker(label: "Schema", icon: .cube, color: CatalogIcon.schemaColor)
    private let connectionField = NSTextField()
    private let runButton = NSButton()
    /// Only in a view's tab: Save and what it is of, and reading it again.
    private let viewHead = NSHostingView(rootView: ViewToolbarHead())
    private let viewReload = NSHostingView(rootView: ViewToolbarReload())
    private var readingView: Task<Void, Never>?
    /// Asks before edits to a view are thrown away: the question.
    var confirmReload: @MainActor (String) -> Bool = {
        Confirm.ask($0, detail: "The changes you made here are lost. The database stays as it is.", button: "Discard")
    }
    /// Says that the text of a view's tab cannot be saved, and why.
    var refuseView: @MainActor (String) -> Void = { Confirm.tell("This cannot be saved as a view.", detail: $0) }
    private let editor = QueryTextView()
    /// Only in a view's tab: the start of the statement its text is the rest of.
    private let viewStatement = StatementHead()
    private let editorScroll = NSScrollView()
    private let grid = ResultGrid()
    private let resultPicker = NSPopUpButton()
    private let footer = NSTextField(wrappingLabelWithString: "")
    private let statusLabel = NSTextField(labelWithString: "")
    /// Turns while a run has gone on longer than a second.
    private let spinner = NSProgressIndicator()
    /// What a run is waiting on, `Connecting…` or `Running…`, and since when.
    private var waiting: (label: String, since: ContinuousClock.Instant)?
    /// Counts the seconds of a run in the footer, once it has taken one.
    private var ticker: Task<Void, Never>?
    private let exportButton = ToolbarButton(icon: .export, help: "Export Results…")
    private var toolbar: ToolbarStrip?
    private let split = NSSplitView()
    private var hasPlacedDivider = false
    private var bar: RowView?
    private var bottomRow: RowView?
    private var resultsStack: StackedView?

    var view: NSView { padded }
    var keyView: NSView { editor }
    var showsFocus: Bool {
        get { padded.showsFocus }
        set { padded.showsFocus = newValue }
    }
    var currentDirectory: String? { nil }
    var isBusy: Bool { running != nil }
    var busyWith: String? { running != nil ? "a query" : nil }
    var savedKind: String? { Self.kind }

    /// Set in a tab's settings when its text needs no saving. One that says
    /// nothing, as those written before queries had files, is taken to.
    static let uneditedKey = "unedited"

    /// How a tab's settings name its file.
    static func settings(for file: SavedQuery) -> [String: String] {
        ["fileConnection": file.connection, "fileDatabase": file.database, "fileName": file.name]
    }

    private static func file(in settings: [String: String]) -> SavedQuery? {
        guard let connection = settings["fileConnection"], let database = settings["fileDatabase"],
            let name = settings["fileName"], SavedQuery.problem(withName: name) == nil
        else { return nil }
        return SavedQuery(connection: connection, database: database, name: name)
    }

    var savedSettings: [String: String]? {
        var settings = connectionToSave
        settings["text"] = editor.string
        if let file { settings.merge(Self.settings(for: file)) { $1 } }
        if unedited != nil, !isEdited { settings[Self.uneditedKey] = "true" }
        if let viewTab { settings.merge(viewTab.settings(unedited: unedited)) { $1 } }
        return settings
    }

    private var connectionToSave: [String: String] {
        var chosen: [String: String] = [:]
        if let database { chosen["database"] = database }
        if let schema { chosen["schema"] = schema }
        if let savedConnectionID {
            return chosen.merging(["driver": driverID, "connection": savedConnectionID]) { $1 }
        }
        var connection = ConnectionSettings()
        connection["url"] = connectionField.stringValue
        // The driver the line is for, which may not have run yet: its own
        // scrubbing knows where its URLs keep a password.
        let saving = lineDriver()
        let kept = saving?.savable(connection) ?? connection
        var settings = ["driver": saving?.id ?? driverID]
        if let url = kept["url"] { settings["url"] = url }
        return settings.merging(chosen) { $1 }
    }

    /// Where the next run goes. A URL keeps its password: this is for this
    /// app's own use, never for a file.
    private var target: QueryTarget {
        QueryTarget(
            connection: savedConnectionID,
            url: savedConnectionID == nil
                ? connectionField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) : nil,
            database: database, schema: schema)
    }

    /// Settings for another tab that runs where this one does, or nil when
    /// this one says nowhere yet.
    var settingsForAnotherTab: [String: String]? {
        let target = target
        guard hasPlace else { return nil }
        var settings = ["driver": driverID]
        settings["connection"] = target.connection
        settings["url"] = target.url
        settings["database"] = target.database
        settings["schema"] = target.schema
        return settings
    }

    /// A tab from saved settings, or a blank one from none. With a
    /// `connection` it runs on that saved connection, which `connections`
    /// has; its driver is the saved connection's.
    init(settings: [String: String], appearance: Appearance, connections: ConnectionStore? = nil) {
        savedConnectionID = settings["connection"]
        usesURL = savedConnectionID == nil && settings["url"]?.isEmpty == false
        database = settings["database"]
        schema = settings["schema"]
        self.connections = connections
        defer { if savedConnectionID != nil { connections?.register(self) } }
        let saved = savedConnectionID.flatMap { connections?.saved.connection($0) }
        driverID = saved?.driver ?? settings["driver"] ?? Drivers.standard
        driver = (connections?.registry ?? Drivers.registry).driver(driverID)
        super.init()
        build()
        connectionField.stringValue = savedConnectionID == nil ? settings["url"] ?? "" : ""
        nameSource()
        editor.string = settings["text"] ?? ""
        file = Self.file(in: settings)
        let isUnedited = settings[Self.uneditedKey] != nil
        if let file {
            unedited = try? connections?.queries.text(of: file)
            // With nothing of its own to lose, it shows the file as it is now.
            if isUnedited, let unedited { editor.string = unedited }
        } else if isUnedited {
            unedited = editor.string
        }
        if let (tab, text) = ViewTab.read(settings) { (viewTab, unedited) = (tab, text) }
        wasEdited = isEdited
        showViewBar()
        editor.onEdit = { [weak self] in
            self?.editor.placeholderMayHaveChanged()
            self?.editedStateMayHaveChanged()
            self?.readNamesToType()
        }
        followConnectionLine()
        editor.dialect = driver?.dialect
        apply(appearance)
        if let driver {
            sayStatus("Not connected")
            sayHint(driver)
        } else {
            sayStatus("Unavailable")
            say("This tab was made for “\(driverID)”, which this build of TTYrant has no driver for.")
        }
    }

    /// What to do first in a tab that has run nothing.
    private func sayHint(_ driver: any DatabaseDriver) {
        guard hasPlace else { return say(Self.choosing) }
        if viewTab != nil {
            return say("Write only the view's query. ⌘↩ runs it and shows its rows, and changes no view. ⌘S saves the view.")
        }
        say("⌘↩ runs the selection, or everything. ⌘. cancels. \(driver.name) results stop at \(rowLimit.formatted()) rows unless the query ends in a LIMIT.")
    }

    private static let choosing = "Choose a connection above to run queries on."
    /// Whether there is anywhere to run.
    private var hasPlace: Bool { savedConnectionID != nil || usesURL }

    // MARK: Pane

    func viewDidAttach() {
        guard !hasPlacedDivider, split.bounds.height > 0 else { return }
        hasPlacedDivider = true
        split.setPosition((split.bounds.height * 0.4).rounded(), ofDividerAt: 0)
    }

    func apply(_ appearance: Appearance) {
        rowLimit = appearance.databaseRowLimit
        maxRows = appearance.databaseMaxRows
        showsSystemSchemas = appearance.connectionsShowSystemSchemas
        for picker in pickers { picker.font = appearance.appFont }
        let assistance = EditorAssistance(appearance)
        if editor.assistance != assistance { editor.assistance = assistance }
        let text = NSColor(hex: appearance.textHex) ?? .textColor
        let background = appearance.backgroundColor
        padded.edgeColor = background
        editor.apply(appearance)
        viewStatement.apply(font: appearance.font, text: text, background: editor.backgroundColor)
        grid.apply(font: GridCell.evenDigits(appearance.appFont), text: text, background: background)
        toolbar?.fill = grid.borderFill
        // The theme's text and font, not the system accent.
        exportButton.style(text: text)
        for label in [footer, statusLabel] {
            label.font = appearance.appFont
            label.textColor = text.withAlphaComponent(0.7)
        }
        connectionField.font = appearance.font
        showTarget()
    }

    func terminate() {
        running?.cancel()
        readingView?.cancel()
        readingNames?.task.cancel()
        connection?.cancel()
        dropConnection()
    }

    /// Closes the connection, if there is one, and tells the store.
    private func dropConnection() {
        idleClose?.cancel()
        idleClose = nil
        if let database = reportedDatabase, let savedConnectionID {
            connections?.sessionClosed(savedConnectionID, database: database)
        }
        reportedDatabase = nil
        // Closing rolls it back.
        uncommitted = CatalogChanges()
        guard let old = connection else { return }
        connection = nil
        connectedTo = nil
        Task { await old.close() }
    }

    /// After a run, or a connect: the connection closes once it has been
    /// unused for the store's idle time, unless closing would lose
    /// something: an open transaction, `SET` values, temporary tables.
    private func scheduleIdleClose() {
        idleClose?.cancel()
        // No store, as in a test: the default. A store with none: never.
        let timeout: Duration? = connections.map { $0.idleTimeout } ?? .seconds(Appearance.defaultDatabaseIdleMinutes * 60)
        guard connection != nil, let timeout else { return }
        idleClose = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled, let self, running == nil, let connection = self.connection else { return }
            if let reason = await connection.reasonToStayOpen() {
                guard !Task.isCancelled else { return }
                sayStatus("\(connection.summary) · \(reason), kept open")
                scheduleIdleClose()
                return
            }
            guard !Task.isCancelled, running == nil, self.connection != nil else { return }
            dropConnection()
            sayStatus("Disconnected after \(Self.describe(timeout)) unused; the next run connects again")
        }
    }

    static func describe(_ duration: Duration) -> String {
        let minutes = Int(duration.components.seconds / 60)
        return minutes == 1 ? "a minute" : minutes > 0 ? "\(minutes) minutes" : "\(duration.components.seconds) seconds"
    }

    func releaseOwner() {
        onTitleChange = nil
        onDirectoryChange = nil
        onClose = nil
    }

    // MARK: Running

    @objc private func runOrCancel() {
        if running != nil { cancel() } else { run() }
    }

    func run() { run(editor.selectedRange()) }

    /// Runs the whole text, whatever is selected in it.
    func runAll() { run(NSRange()) }

    private func run(_ selection: NSRange) {
        guard running == nil else { return NSSound.beep() }
        guard hasPlace else {
            say(Self.choosing)
            return NSSound.beep()
        }
        followConnectionLine()
        guard let driver else { return NSSound.beep() }
        guard let (sql, offset) = QueryText.toRun(editor.string, selection: selection) else {
            return NSSound.beep()
        }
        // The last run's error says nothing about this one.
        editor.clearErrorMark()
        running = Task { [weak self] in
            await self?.run(sql, offset: offset, on: driver)
        }
        showRunning(true)
    }

    private func run(_ sql: String, offset: Int, on driver: any DatabaseDriver) async {
        idleClose?.cancel()
        defer {
            running = nil
            querying = false
            showRunning(false)
            scheduleIdleClose()
        }
        let connection: any DatabaseConnection
        do {
            connection = try await connected(driver)
        } catch {
            show(error, sql: sql, offset: offset)
            return
        }
        guard !Task.isCancelled else { return }
        querying = true
        wait(for: "Running…")
        let clock = ContinuousClock()
        let start = clock.now
        let cap = QueryText.rowCap(for: sql, dialect: driver.dialect, rowLimit: rowLimit, maxRows: maxRows)
        shownCap = cap
        var isDone = false
        let changes = CatalogChanges(
            sql: sql, database: driver.databaseField == nil ? ConnectionStore.onlyDatabase : sessionDatabase, driver: driver)
        do {
            let results = try await connection.run(sql, rowLimit: cap.count)
            isDone = true
            uncommitted.merge(changes)
            shownSQL = sql
            show(results, elapsed: clock.now - start)
        } catch {
            elapsed = clock.now - start
            shownSQL = sql
            // Some of a script may have run before the statement that failed.
            if (error as? DatabaseError)?.resultsBefore.isEmpty == false { uncommitted.merge(changes) }
            show(error, sql: sql, offset: offset)
        }
        let schema = await connection.currentSchema()
        shownSchema = schema
        follow(database: await connection.currentDatabase(), schema: schema, driver)
        shownTarget = target
        await tellOfChanges(connection, driver)
        if isDone, self.connection != nil, let key = connectedTo { readNames(driver, key: key) }
        if let savedConnectionID {
            onRan?(savedConnectionID, reportedDatabase ?? nil, QueryText.qualifiers(in: sql, dialect: driver.dialect), schema)
        }
    }

    /// Has the panel read again what the session changed, once that is
    /// committed. After a rollback it reads what it had, which does no harm.
    private func tellOfChanges(_ connection: any DatabaseConnection, _ driver: any DatabaseDriver) async {
        guard !uncommitted.isEmpty else { return }
        // Where DDL is not transactional, it is committed as it runs.
        if driver.capabilities.hasTransactionalDDL, await connection.isInTransaction() { return }
        if let savedConnectionID { connections?.reread(savedConnectionID, uncommitted) }
        uncommitted = CatalogChanges()
        // One being read may have missed it.
        ownNames?.isStale = true
        readingNames?.task.cancel()
        readingNames = nil
    }

    private struct OwnNames {
        /// What they were read with, as `connectedTo` has it.
        var key: String
        /// Where that is, to ask as the user types.
        var target: QueryTarget
        var catalog: [CatalogNode]
        /// The tab has changed something since. They do until read again.
        var isStale = false
    }

    /// Where the names to complete from are.
    private var namesTarget: QueryTarget {
        var target = target
        target.database = knownDatabase
        target.schema = nil
        return target
    }

    /// What the panel has of the database this tab runs on.
    private var panelCatalog: ConnectionStore.Catalog? {
        guard let driver, let savedConnectionID else { return nil }
        return connections?.catalog(savedConnectionID, database: driver.databaseField == nil ? nil : knownDatabase)
    }

    /// The user types in a tab that has no names yet, as after a restart: the
    /// Connections panel opens on its database and reads them, once for each
    /// place it runs on. A run tries again. Only on a saved connection: a URL
    /// may be half typed.
    private func readNamesToType() {
        guard editor.assistance.usesNames, running == nil, let driver,
            let saved = savedConnectionID.flatMap({ connections?.saved.connection($0) })
        else { return }
        let place = namesTarget
        guard ownNames?.target != place, readFor.map({ $0.target != place || $0.connection != saved }) ?? true else { return }
        switch panelCatalog {
        case .loading, .loaded: return
        case .failed, nil: break
        }
        readFor = (place, saved)
        // One the panel failed to read is left as it shows.
        if let onNeedsNames, panelCatalog == nil {
            // Which database it lands on is known once connected; the next
            // key then finds another place, and opens that.
            if driver.databaseField != nil, place.database == nil {
                connections?.connect(saved.id)
            } else {
                onNeedsNames(saved.id, place.database, schema)
            }
            return
        }
        guard let key = try? connectionKey(driver, target) else { return }
        readNames(driver, key: key)
    }

    /// Reads the names to complete from, unless the panel or this tab has
    /// them or is reading them. On a connection of its own, as the tab's may
    /// be in a transaction or run again meanwhile. A failure says nothing:
    /// the next run tries again.
    private func readNames(_ driver: any DatabaseDriver, key: String) {
        switch panelCatalog {
        case .loading, .loaded: return
        case .failed, nil: break
        }
        guard editor.assistance.usesNames, readingNames?.key != key else { return }
        if let ownNames, ownNames.key == key, ownNames.target == namesTarget, !ownNames.isStale { return }
        let place = self.target
        let target = namesTarget
        readingNames?.task.cancel()
        readingNames = (key, Task { [weak self] in
            var catalog: [CatalogNode]?
            if let settings = try? await self?.connectionSettings(driver, place), !Task.isCancelled,
                let opened = try? await driver.open(settings)
            { catalog = try? await ConnectionStore.readCatalog(opened) }
            guard !Task.isCancelled, let self else { return }
            readingNames = nil
            if let catalog {
                ownNames = OwnNames(key: key, target: target, catalog: catalog)
                editor.namesArrived()
            }
        })
    }

    /// After a run: where the session is now, when the SQL moved it, is what
    /// the tab runs on from then on. Nil is not known, and changes nothing.
    private func follow(database now: String?, schema current: String?, _ driver: any DatabaseDriver) {
        if driver.databaseField != nil, let now, now != sessionDatabase {
            sessionDatabase = now
            database = now
            forgetNames()
            // The open connection is the one these settings now ask for.
            if connection != nil {
                connectedTo = try? connectionKey(driver, target)
                if let old = reportedDatabase, let savedConnectionID {
                    connections?.sessionClosed(savedConnectionID, database: old)
                    connections?.sessionOpened(savedConnectionID, database: now)
                    reportedDatabase = .some(now)
                }
            }
            nameSource()
            onTitleChange?()
        }
        if let current, current != sessionSchema {
            sessionSchema = current
            schema = current
        }
        showTarget()
    }

    private static let isRemoved = DatabaseError(
        kind: .connection, message: "This tab's saved connection has been removed.")

    /// What the tab connects with. The schema is not in it: that is set on a
    /// connection that is open.
    private func connectionSettings(
        _ driver: any DatabaseDriver, _ target: QueryTarget
    ) async throws -> ConnectionSettings {
        var settings = ConnectionSettings()
        settings["url"] = target.url
        if let id = target.connection {
            guard let saved = try await connections?.settings(for: id) else { throw Self.isRemoved }
            settings = saved
        }
        if let database = target.database, let field = driver.databaseField { settings[field] = database }
        return settings
    }

    /// Changes when what the tab connects with does, as when its saved
    /// connection is edited. Reads no secrets.
    private func connectionKey(_ driver: any DatabaseDriver, _ target: QueryTarget) throws -> String {
        var settings = ConnectionSettings()
        settings["url"] = target.url
        var revision = 0
        if let id = target.connection {
            guard let connections, let saved = connections.saved.connection(id) else { throw Self.isRemoved }
            settings = ConnectionSettings(saved.values)
            revision = connections.secretRevision(id)
        }
        if let database = target.database, let field = driver.databaseField { settings[field] = database }
        return "\(target.connection ?? "") \(revision) \(settings.values.sorted { $0.key < $1.key })"
    }

    /// A new connection, with the target's schema set on it.
    private static func open(
        _ driver: any DatabaseDriver, _ settings: ConnectionSettings, schema: String?
    ) async throws -> any DatabaseConnection {
        let opened = try await driver.open(settings)
        guard let schema, driver.hasSchemas else { return opened }
        do {
            try await opened.setSchema(schema)
            return opened
        } catch {
            // Not left open in some other schema for the next run to land in.
            await opened.close()
            throw error
        }
    }

    /// Puts up the export wizard for the query whose results are shown.
    private func showExportWizard() {
        guard exportSheet == nil, let window = view.window, let shownSQL else { return NSSound.beep() }
        let target = shownTarget ?? target
        // The driver of where it ran, which the bar may have left for another.
        let savedDriver = target.connection.flatMap { connections?.saved.connection($0) }.flatMap { connections?.driver(of: $0) }
        let urlDriver = target.url.flatMap { (connections?.registry ?? Drivers.registry).driver(forURL: $0) }
        guard let driver = savedDriver ?? urlDriver ?? driver else { return NSSound.beep() }
        let model = ExportWizardModel(
            query: QueryText.exportQuery(shownSQL, dialect: driver.dialect),
            source: connection?.summary ?? title,
            name: QueryText.exportFileName(
                database: target.database ?? connection?.database, schema: shownSchema, sql: shownSQL,
                dialect: driver.dialect),
            driver: driver,
            insertTable: QueryText.firstTable(in: shownSQL, dialect: driver.dialect)
                .map { QueryText.qualified($0.table, schema: $0.schema, in: driver.dialect) } ?? "results",
            connect: { [weak self] in
                guard let self else { throw CancellationError() }
                return try await Self.open(driver, try await connectionSettings(driver, target), schema: target.schema)
            })
        let sheet = ExportWizard.window(model)
        exportSheet = sheet
        model.onClose = { [weak self, weak window] in
            guard let self, let sheet = exportSheet else { return }
            window?.endSheet(sheet)
            exportSheet = nil
        }
        window.beginSheet(sheet)
    }

    func cancel() {
        guard querying else { return NSSound.beep() }
        connection?.cancel()
    }

    /// The open connection, or a new one when there is none or the
    /// connection line has changed since.
    private func connected(_ driver: any DatabaseDriver) async throws -> any DatabaseConnection {
        let target = target
        let key = try connectionKey(driver, target)
        if let connection, connectedTo == key { return connection }
        dropConnection()
        sayStatus("Connecting…")
        wait(for: "Connecting…")
        do {
            let settings = try await connectionSettings(driver, target)
            // The tab may have been closed while macOS asked for the password.
            try Task.checkCancellation()
            let opened = try await Self.open(driver, settings, schema: schema)
            sessionDatabase = opened.database
            sessionSchema = await opened.currentSchema()
            connection = opened
            connectedTo = key
            showTarget()
            if let savedConnectionID {
                reportedDatabase = .some(opened.database)
                connections?.sessionOpened(savedConnectionID, database: opened.database)
            }
            sayStatus(opened.summary)
            // `user@host:port/database, PostgreSQL 18`: the part before the comma names the tab.
            // A tab on a saved connection keeps that connection's name.
            if savedConnectionID == nil {
                source = opened.summary.split(separator: ",").first.map(String.init) ?? "Query"
                onTitleChange?()
            }
            return opened
        } catch {
            sayStatus("Not connected")
            throw error
        }
    }

    private func show(_ results: [QueryResult], elapsed: Duration) {
        self.results = results
        self.elapsed = elapsed
        resultPicker.removeAllItems()
        for (number, result) in results.enumerated() {
            let count = result.rows.count
            let what = result.columns.isEmpty ? result.status : "\(count.formatted()) \(count == 1 ? "row" : "rows")"
            resultPicker.addItem(withTitle: "\(number + 1). \(what)")
        }
        resultPicker.isHidden = results.count < 2
        relayoutBottom()
        // The last result that has rows, as a script usually ends on what it is for.
        let index = results.lastIndex { !$0.columns.isEmpty } ?? results.count - 1
        if index >= 0 { resultPicker.selectItem(at: index) }
        showPickedResult()
    }

    @objc private func showPickedResult() {
        let index = resultPicker.indexOfSelectedItem
        guard results.indices.contains(index) else {
            grid.show(nil)
            say("Nothing came back · \(QueryText.time(elapsed))")
            return
        }
        let result = results[index]
        grid.show(result.columns.isEmpty ? nil : result)
        say(QueryText.footer(result, cap: shownCap, elapsed: elapsed))
    }

    private func show(_ error: any Error, sql: String, offset: Int) {
        guard let error = error as? DatabaseError else {
            say(String(describing: error))
            return
        }
        // What ran before the statement that failed still has its results.
        if !error.resultsBefore.isEmpty {
            show(error.resultsBefore, elapsed: elapsed)
        } else {
            results = []
            resultPicker.isHidden = true
            relayoutBottom()
            grid.show(nil)
        }
        say(QueryText.describe(error, in: sql))
        if error.kind == .connection, connection != nil {
            // Gone or never there: the next run connects afresh.
            dropConnection()
            sayStatus("Not connected")
        }
        // Marked, not selected: a selection would move the cursor, and the
        // next Command-Return would run only what was selected.
        if let position = error.position, let range = QueryText.errorRange(position: position, in: sql, offset: offset) {
            editor.markError(QueryText.errorMark(range, in: editor.string))
        }
    }

    /// The line under the grid.
    private func say(_ text: String) {
        footer.stringValue = text
        relayoutBottom()
    }

    /// Where the tab is connected, at the right of that line.
    private func sayStatus(_ text: String) {
        statusLabel.stringValue = text
        statusLabel.toolTip = text
        relayoutBottom()
    }

    /// The bottom row's height follows what it says.
    private func relayoutBottom() {
        bottomRow?.needsLayout = true
        bottomRow?.superview?.needsLayout = true
        resultsStack?.needsLayout = true
    }

    private func showRunButton(isRunning: Bool) {
        runButton.title = isRunning ? "Cancel" : "Run"
        runButton.image = (isRunning ? Icon.stop : .play).image(size: 14, color: isRunning ? .systemRed : .systemBlue)
    }

    private func showRunning(_ isRunning: Bool) {
        showRunButton(isRunning: isRunning)
        runButton.keyEquivalent = ""
        connectionField.isEnabled = !isRunning
        for picker in pickers { picker.isEnabled = !isRunning }
        showViewBar()
        ticker?.cancel()
        ticker = nil
        if isRunning {
            // Nothing turns for a run that is over within the second.
            ticker = Task { [weak self] in
                try? await Task.sleep(for: .seconds(1))
                while !Task.isCancelled {
                    self?.tick()
                    try? await Task.sleep(for: .seconds(1))
                }
            }
        } else {
            waiting = nil
            spinner.stopAnimation(nil)
            spinner.isHidden = true
            relayoutBottom()
        }
    }

    /// Says what the run waits on now, counted from now.
    private func wait(for label: String) {
        waiting = (label, ContinuousClock.now)
        say(label)
        if !spinner.isHidden { tick() }
    }

    private func tick() {
        guard let waiting else { return }
        if spinner.isHidden {
            spinner.isHidden = false
            spinner.startAnimation(nil)
        }
        let elapsed = ContinuousClock.now - waiting.since
        say(elapsed < .seconds(1) ? waiting.label : "\(waiting.label) \(QueryText.waited(elapsed))")
    }

    // MARK: Where it runs

    private var pickers: [TargetPicker] { [connectionPicker, databasePicker, schemaPicker] }

    /// The database the next run is on, as far as is known.
    private var knownDatabase: String? {
        if let name = database ?? sessionDatabase { return name }
        return savedConnectionID.flatMap { connections?.ownDatabase(of: $0) }.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The title of a tab on a saved connection; one on a URL is named by
    /// what it connects to.
    private func nameSource() {
        guard let savedConnectionID else { return }
        let saved = connections?.saved.connection(savedConnectionID)
        source = saved.map { [$0.name, database].compactMap { $0 }.joined(separator: " · ") } ?? "Query"
    }

    /// The names the editor can offer: those the Connections panel has read
    /// of the database this tab runs on, else those the tab read after a run.
    /// Typing itself never reads any.
    private var completionNames: SQLCompletion.Names {
        guard let driver else { return .init() }
        var names = SQLCompletion.Names(
            hasSchemas: driver.hasSchemas, schema: schema ?? sessionSchema, database: knownDatabase,
            isSystemSchema: driver.isSystemSchema)
        if case .loaded(let nodes)? = panelCatalog {
            names.catalog = nodes
        } else if let ownNames, ownNames.target == namesTarget {
            names.catalog = ownNames.catalog
        }
        return names
    }

    private func forgetNames() {
        listing += 1
        databaseNames = nil
        schemaNames = nil
        databaseProblem = nil
        schemaProblem = nil
    }

    /// Puts what the tab runs on in the bar, with what its menus offer.
    private func showTarget() {
        let saved = connections?.saved.connections ?? []
        let isGone = savedConnectionID.map { id in !saved.contains { $0.id == id } } ?? false
        connectionPicker.show(
            isGone ? nil : savedConnectionID,
            placeholder: isGone ? "A saved connection that is gone" : "Choose a connection",
            choices: saved.map {
                .init(id: $0.id, title: $0.name, icon: .driver($0.driver), color: Icon.driverColor($0.driver))
            },
            note: saved.isEmpty ? "Add one in the Connections panel" : nil)

        // A URL's are not known until it has connected.
        let isKnown = savedConnectionID != nil || database != nil || schema != nil || sessionDatabase != nil
        let isFixed = viewTab?.name != nil
        connectionPicker.isHidden = isFixed
        databasePicker.isHidden = isFixed || !isKnown || driver?.databaseField == nil
        schemaPicker.isHidden = isFixed || !isKnown || driver?.hasSchemas != true
        connectionField.isHidden = !usesURL

        var databases = databaseNames
        if databases == nil, let savedConnectionID, case .connected(_, let listed, _)? = connections?.state(savedConnectionID) {
            databases = listed
        }
        databasePicker.show(
            knownDatabase, placeholder: "Default database", choices: (databases ?? []).map(databasePicker.choice),
            note: databaseProblem ?? (databases == nil ? "Reading…" : nil))

        var schemas = schemaNames
        if schemas == nil, let savedConnectionID, driver?.hasSchemas == true,
            case .loaded(let nodes)? = connections?.catalog(savedConnectionID, database: knownDatabase)
        {
            schemas = nodes.map(\.name)
        }
        let listed = schemas?.filter { showsSystemSchemas || driver?.isSystemSchema($0) != true }
        schemaPicker.show(
            schema ?? sessionSchema, placeholder: "Default schema", choices: (listed ?? []).map(schemaPicker.choice),
            note: schemaProblem ?? (schemas == nil ? "Reading…" : nil))

        bar?.needsLayout = true
        bar?.superview?.needsLayout = true
    }

    /// Asks the server for the databases, on a connection of its own: the
    /// tab's may be in a transaction that has failed, or not open.
    private func readDatabases() {
        showTarget()
        guard let driver, driver.databaseField != nil else { return }
        let listing = listing
        var target = target
        // The connection's own, which is there when the chosen one is not.
        target.database = nil
        Task { [weak self, target] in
            do {
                guard let settings = try await self?.connectionSettings(driver, target) else { return }
                let opened = try await ConnectionStore.connectToBrowse(driver, settings)
                let names = try? await opened.databases()
                await opened.close()
                guard let self, self.listing == listing else { return }
                // Not allowed to list them: the one it is on is still there.
                databaseNames = names ?? [opened.database].compactMap { $0 }
                databaseProblem = nil
            } catch {
                guard let self, self.listing == listing else { return }
                databaseProblem = ConnectionStore.describe(error)
            }
            self?.showTarget()
        }
    }

    /// The same for the database's schemas, and which one the server has
    /// names land in when none was chosen.
    private func readSchemas() {
        showTarget()
        guard let driver, driver.hasSchemas else { return }
        let listing = listing
        let target = target
        Task { [weak self] in
            do {
                guard let settings = try await self?.connectionSettings(driver, target) else { return }
                let opened = try await driver.open(settings)
                do {
                    let current = await opened.currentSchema()
                    let names = try await opened.schemas()
                    await opened.close()
                    guard let self, self.listing == listing else { return }
                    schemaNames = names
                    schemaProblem = nil
                    if connection == nil, schema == nil { sessionSchema = current }
                } catch {
                    await opened.close()
                    throw error
                }
            } catch {
                guard let self, self.listing == listing else { return }
                schemaProblem = ConnectionStore.describe(error)
            }
            self?.showTarget()
        }
    }

    /// Whether the open session may be closed: it has nothing to lose, or the
    /// user says so.
    private func mayLeaveSession() async -> Bool {
        guard let reason = await connection?.reasonToStayOpen() else { return true }
        return confirm(
            "Close this tab's session?",
            "It \(reason.hasPrefix("in ") ? "is " : "")\(reason). Changing where the tab runs closes the session, and that is lost.",
            "Close Session")
    }

    /// Runs a change the bar asked for, with the bar and Run off meanwhile.
    private func change(_ body: @escaping @MainActor (QueryPane) async -> Void) {
        // The menu shows its choice already; the bar shows what is so.
        showTarget()
        guard running == nil else { return NSSound.beep() }
        idleClose?.cancel()
        running = Task { [weak self] in
            guard let self else { return }
            await body(self)
            running = nil
            showRunning(false)
            showTarget()
            scheduleIdleClose()
        }
        showRunning(true)
    }

    /// Another saved connection. It starts on that one's own database and
    /// schema.
    func choose(connection id: String) {
        guard id != savedConnectionID, let saved = connections?.saved.connection(id) else { return showTarget() }
        change { pane in
            guard await pane.mayLeaveSession() else { return }
            pane.dropConnection()
            let isFirst = !pane.hasPlace
            pane.editor.clearErrorMark()
            pane.savedConnectionID = id
            pane.usesURL = false
            pane.connectionField.stringValue = ""
            pane.clearChoices()
            pane.driverID = saved.driver
            pane.driver = pane.connections?.driver(of: saved)
            pane.connections?.register(pane)
            pane.nameSource()
            if isFirst, let driver = pane.driver { pane.sayHint(driver) }
            pane.editor.dialect = pane.driver?.dialect
            pane.sayStatus(pane.driver == nil ? "Unavailable" : "Not connected")
            pane.onTitleChange?()
        }
    }

    /// Another database on the same server, which takes a new connection. It
    /// starts in the schema that database has names land in.
    func choose(database name: String) {
        guard name != knownDatabase else { return showTarget() }
        change { pane in
            guard await pane.mayLeaveSession() else { return }
            pane.dropConnection()
            pane.clearChoices()
            pane.editor.clearErrorMark()
            pane.database = name
            pane.nameSource()
            pane.sayStatus("Not connected")
            pane.onTitleChange?()
            pane.readSchemas()
        }
    }

    /// Another schema, on the connection that is open.
    func choose(schema name: String) {
        guard name != schema else { return showTarget() }
        change { pane in
            if let connection = pane.connection {
                do {
                    try await connection.setSchema(name)
                } catch {
                    pane.say((error as? DatabaseError).map { QueryText.describe($0, in: "") } ?? String(describing: error))
                    return
                }
            }
            pane.editor.clearErrorMark()
            pane.schema = name
            pane.sessionSchema = name
        }
    }

    /// Nothing chosen, and nothing known, of wherever it runs now.
    private func clearChoices() {
        database = nil
        schema = nil
        sessionDatabase = nil
        sessionSchema = nil
        forgetNames()
    }

    // MARK: Disconnecting

    /// Whether its next run is on a saved connection, and on that database of
    /// it when one is given.
    func runs(on connection: String, database: String?) -> Bool {
        savedConnectionID == connection && (database == nil || knownDatabase == database)
    }

    var isExporting: Bool { exportSheet != nil }

    /// What is lost when it closes now, as a sentence; text aside. A server
    /// that does not answer in time is taken to hold nothing.
    func whatClosingLoses() async -> String? {
        if isBusy { return "“\(title)” is running a query." }
        guard let connection else { return nil }
        let answers = AsyncStream<String?> { answers in
            Task {
                answers.yield(await connection.reasonToStayOpen())
                answers.finish()
            }
            Task {
                try? await Task.sleep(for: .seconds(2))
                answers.finish()
            }
        }
        var reason: String?
        for await answer in answers { reason = answer }
        return reason.map { "“\(title)” \($0.hasPrefix("in ") ? "is " : "")\($0)." }
    }

    /// Its file has another name now.
    func fileWasRenamed(to query: SavedQuery) {
        file = query
        onTitleChange?()
    }

    /// Its file is gone for good: the text is the tab's own again.
    func forgetFile() {
        file = nil
        unedited = nil
        wasEdited = isEdited
        onTitleChange?()
    }

    // MARK: Saving

    private func editedStateMayHaveChanged() {
        showViewBar()
        guard isEdited != wasEdited else { return }
        wasEdited = isEdited
        if file != nil || viewTab != nil { onTitleChange?() }
    }

    /// Saves to the tab's file, or asks for one when it has none. False when
    /// it was not saved.
    @discardableResult
    func save(_ prompts: QueryPrompts) -> Bool {
        guard let file, let queries = connections?.queries else { return saveAs(prompts) }
        // Something else wrote the file since this tab read it.
        if queries.exists(file), (try? queries.text(of: file)) != unedited || unedited == nil {
            guard prompts.replace(
                "“\(file.name)” has changed since this tab read it.",
                "Saving replaces what is in the file with what is in this tab.")
            else { return false }
        }
        return write(to: file, prompts)
    }

    /// Asks for a name and saves there; the tab is that query from then on.
    @discardableResult
    func saveAs(_ prompts: QueryPrompts) -> Bool {
        guard let connections else { return false }
        let chosen = prompts.saveAs(destination(connections), connections, view.window) { query in
            !connections.queries.exists(query)
                || prompts.replace(
                    "Replace “\(query.name)”?", "A query with that name is already saved there. Its text would be lost.")
        }
        guard let chosen else { return false }
        return write(to: chosen, prompts)
    }

    /// Before the tab closes: asks what to do with unsaved changes. False
    /// when it should stay open, a save called off or failed among them.
    func offerToSave(_ prompts: QueryPrompts) -> Bool {
        guard isEdited else { return true }
        if let viewTab { return prompts.discardDesign(viewTab.title) }
        return switch prompts.closing(file?.name ?? title, file != nil) {
        case .save: save(prompts)
        case .saveAs: saveAs(prompts)
        case .dontSave: true
        case .cancel: false
        }
    }

    var isSavingView: Bool { viewSheet != nil }

    /// Asks for a new view's name, or shows what changed in one there is, and
    /// saves it once the user says so.
    func saveView() {
        guard let viewTab, let savedConnectionID, let connections, let driver, let window = view.window,
            window.attachedSheet == nil, isEdited, readingView == nil
        else { return NSSound.beep() }
        let query: String
        do {
            query = try QueryText.viewQuery(editor.string, dialect: driver.dialect)
        } catch {
            return refuseView(ConnectionStore.describe(error))
        }
        // A new one goes where the tab runs; one there is stays where it is.
        let isNew = viewTab.name == nil
        let model = ViewSaveModel(
            tab: viewTab, connection: savedConnectionID,
            database: isNew ? (driver.databaseField == nil ? nil : knownDatabase) : viewTab.database,
            schema: isNew ? schema ?? sessionSchema : viewTab.schema, query: query, text: editor.string,
            savedText: unedited ?? "", driver: driver, store: connections)
        viewSheet = DialogSheet.show(
            ViewSaveSheet(model: model), titled: isNew ? "New View" : "Save View", on: window)
        model.onClose = { [weak self] in
            self?.viewSheet?.close()
            self?.viewSheet = nil
        }
        model.onSaved = { [weak self] in self?.viewWasSaved($0) }
        model.readIfNeeded()
    }

    private func viewWasSaved(_ tab: ViewTab) {
        let (name, isNew) = (tab.name ?? "", viewTab?.name == nil)
        unedited = editor.string
        wasEdited = false
        viewTab = tab
        say(isNew ? "The view “\(name)” was created. ⌘S now saves changes to it." : "The view “\(name)” was saved.")
        showViewBar()
        showTarget()
        onTitleChange?()
    }

    /// Reads the view again, or empties the tab of a new one.
    func reloadView() {
        guard let viewTab, readingView == nil, running == nil, viewSheet == nil else { return NSSound.beep() }
        if isEdited, !confirmReload("Discard the changes to “\(viewTab.title)”?") { return }
        guard let name = viewTab.name else { return editor.rewrite(as: "") }
        guard let savedConnectionID, let connections, let driver else { return NSSound.beep() }
        let view = CatalogObject(
            kind: viewTab.isMaterialized ? .materializedView : .view, schema: viewTab.schema, name: name)
        let before = editor.string
        say("Reading the view…")
        readingView = Task { [weak self] in
            let read = await Result { try await connections.withConnection(savedConnectionID, database: viewTab.database) {
                try await $0.viewDefinition(of: view)
            } }
            guard let self, !Task.isCancelled else { return }
            readingView = nil
            defer { showViewBar() }
            switch read {
            case .failure(let error): say(ConnectionStore.describe(error))
            // Typed in meanwhile: that is not to be lost unasked.
            case .success where editor.string != before: say("You changed the query meanwhile, so it was left as it is.")
            case .success(let definition):
                let text = SQLFormatter.format(definition.query, dialect: driver.dialect)
                self.viewTab?.definition = definition
                unedited = text
                editor.rewrite(as: text)
                editedStateMayHaveChanged()
                say("This is the view as it is now.")
            }
        }
        showViewBar()
    }

    /// The bar as the other editors have it. A view there is stays where it
    /// is, so its place is said and not chosen.
    private func showViewBar() {
        viewHead.isHidden = viewTab == nil
        viewReload.isHidden = viewTab == nil
        viewStatement.isHidden = viewTab == nil
        viewStatement.text = viewTab?.head ?? ""
        viewStatement.numbers = editor.lineNumbers
        viewStatement.needsLayout = true
        viewStatement.superview?.needsLayout = true
        editor.placeholder = viewTab == nil ? nil : "SELECT …  (only the view's query)"
        if let viewTab {
            let place = connections.map {
                ViewTab.sentence(database: viewTab.database, schema: viewTab.schema, connection: savedConnectionID, in: $0)
            }
            viewHead.rootView = ViewToolbarHead(
                name: viewTab.name, place: place ?? "", canSave: isEdited && readingView == nil,
                save: { [weak self] in self?.saveView() })
            viewReload.rootView = ViewToolbarReload(
                isNew: viewTab.name == nil,
                canReload: readingView == nil && running == nil && (viewTab.name != nil || isEdited),
                reload: { [weak self] in self?.reloadView() })
        }
        bar?.needsLayout = true
    }

    /// Where Save As starts: beside the tab's file, else with the database it
    /// runs on, as far as that is known.
    private func destination(_ connections: ConnectionStore) -> QueryPrompts.Destination {
        if let file { return .init(connection: file.connection, database: file.database, name: file.name) }
        guard let id = savedConnectionID, connections.saved.connection(id) != nil else {
            return .init(connection: nil, database: nil, name: "")
        }
        return .init(connection: id, database: database ?? connectedDatabase ?? connections.ownDatabase(of: id), name: "")
    }

    private func write(to query: SavedQuery, _ prompts: QueryPrompts) -> Bool {
        let text = editor.string
        do {
            guard let queries = connections?.queries else { throw SavedQueryStore.NoFolder() }
            // The schema of somewhere else would mean nothing there.
            let isHere = query.connection == savedConnectionID && query.database == (knownDatabase ?? ConnectionStore.onlyDatabase)
            try queries.save(text, as: query, schema: isHere ? schema ?? sessionSchema : queries.schema(of: query))
        } catch {
            prompts.failed("“\(query.name)” could not be saved.", error.localizedDescription)
            return false
        }
        file = query
        unedited = text
        wasEdited = false
        onTitleChange?()
        return true
    }

    // MARK: Building

    private func build() {
        connectionField.placeholderString =
            "postgresql://user@host/database, mysql://user@host/database, or blank for PG* and ~/.pgpass"
        connectionField.isBordered = false
        connectionField.isBezeled = true
        connectionField.bezelStyle = .roundedBezel
        connectionField.focusRingType = .none
        connectionField.lineBreakMode = .byTruncatingTail
        connectionField.cell?.isScrollable = true
        connectionField.target = self
        connectionField.action = #selector(connectionEntered)
        connectionField.delegate = self
        connectionPicker.onOpen = { [weak self] in self?.showTarget() }
        connectionPicker.onChoose = { [weak self] in self?.choose(connection: $0) }
        databasePicker.onOpen = { [weak self] in self?.readDatabases() }
        databasePicker.onChoose = { [weak self] in self?.choose(database: $0) }
        schemaPicker.onOpen = { [weak self] in self?.readSchemas() }
        schemaPicker.onChoose = { [weak self] in self?.choose(schema: $0) }

        showRunButton(isRunning: false)
        runButton.imagePosition = .imageLeading
        runButton.bezelStyle = .rounded
        runButton.target = self
        runButton.action = #selector(runOrCancel)
        runButton.setContentHuggingPriority(.required, for: .horizontal)

        let bar = RowView(leading: [viewHead] + pickers, flexible: connectionField, trailing: [runButton, viewReload], spacing: 8)
        self.bar = bar

        editor.onRun = { [weak self] in self?.run() }
        editor.onCancel = { [weak self] in self?.cancel() }
        editor.names = { [weak self] in self?.completionNames ?? .init() }
        editor.fill(editorScroll)

        resultPicker.isHidden = true
        resultPicker.controlSize = .small
        resultPicker.target = self
        resultPicker.action = #selector(showPickedResult)
        resultPicker.setContentHuggingPriority(.required, for: .horizontal)
        footer.maximumNumberOfLines = 6
        footer.isSelectable = true
        footer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusLabel.lineBreakMode = .byTruncatingMiddle
        statusLabel.alignment = .right
        statusLabel.setContentCompressionResistancePriority(.defaultLow - 1, for: .horizontal)
        statusLabel.setContentHuggingPriority(.required, for: .horizontal)

        exportButton.target = grid
        exportButton.action = #selector(ResultGrid.exportResults)
        exportButton.isEnabled = false
        exportButton.setContentHuggingPriority(.required, for: .horizontal)
        grid.onExport = { [weak self] in self?.showExportWizard() }
        grid.onResultChange = { [weak self] hasRows in self?.exportButton.isEnabled = hasRows }

        // Above the grid: what can be done with the results shown.
        let toolbar = ToolbarStrip(
            RowView(leading: [], flexible: NSView(), trailing: [exportButton], spacing: 6), padding: NSSize(width: 8, height: 2))
        toolbar.fill = grid.borderFill
        self.toolbar = toolbar
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.isHidden = true
        spinner.sizeToFit()
        let bottom = RowView(leading: [resultPicker, spinner], flexible: footer, trailing: [statusLabel], spacing: 10)

        let table = StackedView(top: toolbar, bottom: nil, gap: 0, rest: grid.scrollView)
        // The grid runs to the pane's edges; the rows around it keep the padding.
        let results = StackedView(top: table, bottom: ToolbarStrip(bottom, padding: NSSize(width: PaddedView.padding, height: 6)), gap: 0)
        bottomRow = bottom
        resultsStack = results
        split.isVertical = false
        split.dividerStyle = .thin
        split.addSubview(StackedView(top: viewStatement, bottom: nil, gap: 0, rest: editorScroll))
        split.addSubview(results)
        split.autosaveName = nil
        // As the designer's and the function editor's: 26 is their icon buttons' height.
        let barStrip = ToolbarStrip(bar, padding: NSSize(width: 8, height: 6), rowHeight: 26, hasLine: true)
        let content = StackedView(
            top: barStrip, bottom: nil, gap: 0,
            rest: split)
        padded.contentInset = 0
        padded.content = content
    }

    /// Return in the connection line: connect now, to see that it works.
    /// The driver for what the connection line says: the one whose URL it
    /// is, `mysql://` being MySQL's, or for text that is no driver's URL
    /// (blank, a `key=value` string), the tab's own.
    private func lineDriver() -> (any DatabaseDriver)? {
        guard savedConnectionID == nil else { return driver }
        return (connections?.registry ?? Drivers.registry).driver(forURL: connectionField.stringValue) ?? driver
    }

    /// A tab on no saved connection talks to whichever database its
    /// connection line is for.
    private func followConnectionLine() {
        guard let chosen = lineDriver(), chosen.id != driverID else { return }
        dropConnection()
        driverID = chosen.id
        driver = chosen
        editor.dialect = chosen.dialect
        showTarget()
    }

    @objc private func connectionEntered() {
        guard running == nil else { return }
        followConnectionLine()
        guard let driver else { return }
        running = Task { [weak self] in
            guard let self else { return }
            defer {
                running = nil
                scheduleIdleClose()
                showRunning(false)
            }
            do {
                _ = try await connected(driver)
                say("Connected.")
            } catch {
                say((error as? DatabaseError).map { QueryText.describe($0, in: "") }
                    ?? String(describing: error))
            }
            editor.window?.makeFirstResponder(editor)
        }
        showRunning(true)
    }
}

extension QueryPane: NSTextFieldDelegate {
    /// What was chosen was on the server the URL named before.
    func controlTextDidChange(_ notification: Notification) {
        guard notification.object as? NSTextField === connectionField else { return }
        clearChoices()
        showTarget()
    }
}

/// Where a query tab runs.
struct QueryTarget: Equatable {
    /// A saved connection's id, or nil when the URL says where.
    var connection: String?
    var url: String?
    var database: String?
    var schema: String?
}

/// One of the menus in a query tab's bar. It shows what is so, and its choices
/// are asked for as it opens.
final class TargetPicker: NSPopUpButton, NSMenuDelegate {
    struct Choice: Equatable {
        var id: String
        var title: String
        var icon: Icon
        var color: NSColor
    }

    private static let widest: CGFloat = 240
    private static let iconSize: CGFloat = 16
    /// What stands for a choice that has no icon of its own.
    private let icon: Icon
    private let color: NSColor

    var onOpen: (() -> Void)?
    var onChoose: ((String) -> Void)?
    private var shown: (current: Choice, choices: [Choice], note: String?)?

    init(label: String, icon: Icon, color: NSColor) {
        self.icon = icon
        self.color = color
        super.init(frame: .zero, pullsDown: false)
        autoenablesItems = false
        menu?.delegate = self
        target = self
        action = #selector(chosen)
        toolTip = label
        setAccessibilityLabel(label)
        (cell as? NSPopUpButtonCell)?.lineBreakMode = .byTruncatingTail
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// A choice that is its own name, with the menu's icon.
    func choice(_ name: String) -> Choice { Choice(id: name, title: name, icon: icon, color: color) }

    /// Shows a choice by its id, listed or not, or the placeholder for none.
    /// The note is a line that cannot be chosen, such as why there are no more.
    func show(_ id: String?, placeholder: String, choices: [Choice], note: String? = nil) {
        let current =
            id.map { id in choices.first { $0.id == id } ?? choice(id) }
            ?? Choice(id: "", title: placeholder, icon: icon, color: color)
        if let shown, shown.current == current, shown.choices == choices, shown.note == note {
            // A choice just made may have been turned down.
            select(itemArray.first { $0.representedObject as? String == current.id })
            return
        }
        shown = (current, choices, note)
        removeAllItems()
        // Items and not titles: adding a title twice moves the first.
        func add(_ choice: Choice) {
            let item = NSMenuItem(title: choice.title, action: nil, keyEquivalent: "")
            item.representedObject = choice.id
            item.image = choice.icon.image(size: Self.iconSize, color: choice.color)
            menu?.addItem(item)
            if choice == current { select(item) }
        }
        if !choices.contains(current) {
            add(current)
            if id == nil { lastItem?.isEnabled = false }
        }
        choices.forEach(add)
        if let note {
            menu?.addItem(.separator())
            let item = NSMenuItem(title: note, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu?.addItem(item)
        }
        toolTip = "\(accessibilityLabel() ?? ""): \(current.title)"
        invalidateIntrinsicContentSize()
    }

    /// As wide as what it shows, not as its longest choice.
    override var intrinsicContentSize: NSSize {
        var size = super.intrinsicContentSize
        let title = (titleOfSelectedItem ?? "") as NSString
        let text = title.size(withAttributes: [.font: font ?? .systemFont(ofSize: NSFont.systemFontSize)]).width
        size.width = min(text.rounded(.up) + 40 + Self.iconSize + 6, Self.widest)
        return size
    }

    override var fittingSize: NSSize { intrinsicContentSize }

    func menuNeedsUpdate(_ menu: NSMenu) { onOpen?() }

    @objc private func chosen() {
        guard let id = selectedItem?.representedObject as? String else { return }
        onChoose?(id)
    }
}

/// Lays out by frame, top to bottom: a view at its fitting height, then
/// `rest` filling what is left, or `top` filling it above `bottom` at its
/// fitting height.
final class StackedView: NSView {
    private let top: NSView
    private let bottom: NSView?
    private let rest: NSView?
    private let gap: CGFloat

    init(top: NSView, bottom: NSView?, gap: CGFloat, rest: NSView? = nil) {
        self.top = top
        self.bottom = bottom
        self.rest = rest
        self.gap = gap
        super.init(frame: .zero)
        for view in [top, bottom, rest].compactMap({ $0 }) { addSubview(view) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        let width = bounds.width
        if let rest {
            let height = Self.height(of: top, width: width)
            top.frame = NSRect(x: 0, y: 0, width: width, height: height)
            rest.frame = NSRect(x: 0, y: height + gap, width: width, height: max(bounds.height - height - gap, 0))
        } else if let bottom {
            let height = min(Self.height(of: bottom, width: width), bounds.height)
            bottom.frame = NSRect(x: 0, y: bounds.height - height, width: width, height: height)
            top.frame = NSRect(x: 0, y: 0, width: width, height: max(bounds.height - height - gap, 0))
        }
    }
}

extension StackedView {
    fileprivate static func height(of view: NSView, width: CGFloat) -> CGFloat {
        view.isHidden ? 0 : (view as? RowView)?.height(forWidth: width) ?? view.fittingSize.height
    }
}

/// Lets clicks through to the editor it is on.
private final class PlaceholderLabel: NSTextField {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityElement() -> Bool { false }
}

/// The start of a statement, over the editor that has the rest of it: in line
/// with its text, dimmed, and not to be edited.
final class StatementHead: NSView {
    private static let top: CGFloat = 6
    private let label = NSTextField(labelWithString: "")
    /// Those beside the editor, which move its text aside.
    weak var numbers: LineNumbers?

    var text: String {
        get { label.stringValue }
        set {
            label.stringValue = newValue
            label.toolTip = newValue
        }
    }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        // A long one still shows its name's end and the AS.
        label.lineBreakMode = .byTruncatingMiddle
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func apply(font: NSFont, text: NSColor, background: NSColor) {
        label.font = font
        label.textColor = text.withAlphaComponent(0.5)
        layer?.backgroundColor = background.cgColor
        superview?.needsLayout = true
    }

    override var fittingSize: NSSize { NSSize(width: 0, height: label.fittingSize.height + Self.top) }

    override func layout() {
        super.layout()
        // Where the editor's text starts, less what a label adds to its own.
        let right = PaddedView.padding + 2 + 5 - 2
        let left = right + (numbers?.ruleThickness ?? 0)
        label.frame = NSRect(x: left, y: 0, width: max(bounds.width - left - right, 0), height: bounds.height - Self.top)
    }
}

/// Lays out by frame, left to right: views at their fitting size, one in
/// the middle taking the width left and wrapping in it, then more at their
/// fitting size, the last of them given at most half the row.
final class RowView: NSView {
    private let leading: [NSView]
    private let flexible: NSView
    private let trailing: [NSView]
    private let spacing: CGFloat

    init(leading: [NSView], flexible: NSView, trailing: [NSView], spacing: CGFloat) {
        self.leading = leading
        self.flexible = flexible
        self.trailing = trailing
        self.spacing = spacing
        super.init(frame: .zero)
        for view in leading + [flexible] + trailing { addSubview(view) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }

    private struct Placement {
        var view: NSView
        var x: CGFloat
        var size: NSSize
    }

    /// The width to cut views down to so that they fit: the widest give way
    /// first, and a short one keeps its room. No limit when they all fit.
    static func widest(_ widths: [CGFloat], in room: CGFloat) -> CGFloat {
        var left = room
        for (index, width) in widths.sorted().enumerated() {
            let share = left / CGFloat(widths.count - index)
            if width > share { return share.rounded(.down) }
            left -= width
        }
        return .greatestFiniteMagnitude
    }

    private func place(width: CGFloat) -> [Placement] {
        var placements: [Placement] = []
        var right = width
        for view in trailing.reversed() where !view.isHidden {
            var size = view.fittingSize
            size.width = min(size.width, width / 2)
            right -= size.width
            placements.append(Placement(view: view, x: right, size: size))
            right -= spacing
        }
        var x: CGFloat = 0
        let shown = leading.filter { !$0.isHidden }
        let room = max(right - spacing * CGFloat(max(shown.count - 1, 0)), 0)
        let widest = Self.widest(shown.map(\.fittingSize.width), in: room)
        for view in shown {
            var size = view.fittingSize
            size.width = min(size.width, widest)
            placements.append(Placement(view: view, x: x, size: size))
            x += size.width + spacing
        }
        let flexibleWidth = max(right - x, 0)
        var size = flexible.fittingSize
        if let field = flexible as? NSTextField {
            size = field.sizeThatFits(NSSize(width: flexibleWidth, height: .greatestFiniteMagnitude))
        }
        size.width = flexibleWidth
        placements.append(Placement(view: flexible, x: x, size: size))
        return placements
    }

    func height(forWidth width: CGFloat) -> CGFloat {
        place(width: width).map(\.size.height).max() ?? 0
    }

    override func layout() {
        super.layout()
        let placements = place(width: bounds.width)
        let height = placements.map(\.size.height).max() ?? 0
        for placement in placements {
            // Centered on the row when one line high, else from the top.
            let y = placement.size.height < height && height < 40 ? ((height - placement.size.height) / 2).rounded() : 0
            placement.view.frame = NSRect(origin: NSPoint(x: placement.x, y: y), size: placement.size)
        }
    }
}

/// How the query editor helps with what is typed, from the settings.
struct EditorAssistance: Equatable {
    var completes = true
    /// Schemas, tables, columns and the user's functions among them.
    var completesObjects = true
    var hintsParameters = true

    /// Whether anything needs the names in the database.
    var usesNames: Bool { completesObjects || hintsParameters }
}

extension EditorAssistance {
    init(_ appearance: Appearance) {
        completes = appearance.databaseCompletes
        completesObjects = completes && appearance.databaseCompletesObjects
        hintsParameters = completes && appearance.databaseHintsParameters
    }
}

/// The query editor: plain text, with Command-Return to run and
/// Command-Period or Escape to cancel. It offers to finish what is typed.
final class QueryTextView: NSTextView {
    var onRun: (() -> Void)?
    var onCancel: (() -> Void)?
    var onEdit: (() -> Void)?
    /// How the text is colored; nil leaves it plain.
    var dialect: SQLDialect? {
        didSet {
            closeCompletions()
            highlight()
        }
    }
    var colors: SQLColors? {
        didSet {
            closeCompletions()
            highlight()
        }
    }
    private(set) var lineNumbers: LineNumbers?
    override var string: String { didSet { lineNumbers?.textChanged() } }
    override var font: NSFont? { didSet { lineNumbers?.textChanged() } }
    /// Whether each `{$name}` is colored, in a macro's query.
    var marksMacroValues = false
    var assistance = EditorAssistance() {
        didSet {
            closeCompletions()
            updateHint()
        }
    }
    /// Shown while there is no text. It is a view of its own: a text view that
    /// draws for itself gets AppKit's older text system, where undoing and
    /// moving by line differ.
    var placeholder: String? {
        didSet {
            guard placeholder != oldValue else { return }
            placeholderLabel.stringValue = placeholder ?? ""
            if placeholderLabel.superview == nil { addSubview(placeholderLabel) }
            setAccessibilityPlaceholderValue(placeholder)
            placeholderMayHaveChanged()
        }
    }
    private let placeholderLabel = PlaceholderLabel(labelWithString: "")

    /// Shows it, or hides it, once there is no text, or some.
    func placeholderMayHaveChanged() {
        placeholderLabel.isHidden = placeholder == nil || !string.isEmpty
        guard !placeholderLabel.isHidden else { return }
        placeholderLabel.font = font
        placeholderLabel.textColor = (textColor ?? .textColor).withAlphaComponent(0.4)
        placeholderLabel.sizeToFit()
        // A label's text starts 2 points in.
        placeholderLabel.setFrameOrigin(NSPoint(
            x: textContainerInset.width + (textContainer?.lineFragmentPadding ?? 0) - 2, y: textContainerInset.height))
    }

    /// The names to complete from, asked for each time.
    var names: (() -> SQLCompletion.Names)?

    private(set) lazy var completions: CompletionPopup = {
        let popup = CompletionPopup()
        popup.onAccept = { [weak self] in self?.acceptCompletion() }
        return popup
    }()
    let parameterHint = ParameterHintPopup()
    /// Where the call opens whose hint was dismissed: it stays away until the
    /// cursor has left the call.
    private var dismissedHint: Int?
    /// Between a change being allowed and made, when the cursor moves with it.
    private var isEditing = false
    /// While text goes in, which scrolls to the cursor after the change is made.
    private var isInserting = false
    /// The text as of the last change that was told of.
    private var told: String?
    /// Where the name starts whose completions were dismissed: they stay
    /// away until another is typed.
    private var dismissed: Int?
    /// The parentheses that accepting a function wrote. Typing the closing
    /// one steps over it, once, as the user was not the one to write it, and
    /// deleting the opening one takes it along.
    private var filledIn: [(open: Int, close: Int, isPassed: Bool)] = []
    /// The list was asked for, and shows with nothing typed.
    private var isAsked = false
    /// What was selected before the move to the start of a line being made.
    private var movingToLineStart: NSRange?

    /// For an editor beside fields that write into it: undoing here is not to
    /// undo what was typed in a field, whose own text would not follow.
    var ownUndoManager: UndoManager?
    override var undoManager: UndoManager? { ownUndoManager ?? super.undoManager }
    /// The Edit menu's. The window has these too, but undoes only what is in
    /// its own manager.
    @objc func undo(_ sender: Any?) { undoManager?.undo() }
    @objc func redo(_ sender: Any?) { undoManager?.redo() }

    /// Makes the text another, as one edit to undo, of no more than differs.
    func rewrite(as new: String) {
        let (old, new) = (Array(string.unicodeScalars), Array(new.unicodeScalars))
        guard old != new else { return }
        let most = min(old.count, new.count)
        var (start, end) = (0, 0)
        while start < most, old[start] == new[start] { start += 1 }
        while end < most - start, old[old.count - 1 - end] == new[new.count - 1 - end] { end += 1 }
        func text(_ scalars: ArraySlice<UnicodeScalar>) -> String {
            var text = String.UnicodeScalarView()
            text.append(contentsOf: scalars)
            return String(text)
        }
        let range = NSRange(location: text(old[..<start]).utf16.count, length: text(old[start..<(old.count - end)]).utf16.count)
        let replacement = text(new[start..<(new.count - end)])
        guard shouldChangeText(in: range, replacementString: replacement) else { return }
        textStorage?.replaceCharacters(in: range, with: replacement)
        didChangeText()
    }

    override func shouldChangeText(in affectedCharRange: NSRange, replacementString: String?) -> Bool {
        isEditing = super.shouldChangeText(in: affectedCharRange, replacementString: replacementString)
        if isEditing, let replacementString { moveFilledIn(affectedCharRange, by: replacementString.utf16.count - affectedCharRange.length) }
        return isEditing
    }

    override func didChangeText() {
        super.didChangeText()
        isEditing = false
        told = string
        lineNumbers?.textChanged()
        highlight()
        onEdit?()
        if completions.isOpen { updateCompletions() }
        updateHint()
    }

    /// Undo and redo can change the text without saying so.
    @objc private func undidOrRedid(_ notification: Notification) {
        guard let undoManager, notification.object as? UndoManager === undoManager, string != told else { return }
        didChangeText()
    }

    // MARK: Setting up

    /// Makes it a plain SQL editor that scrolls in `scroll`. One only to
    /// read has no line numbers, and the background of its pane.
    func fill(_ scroll: NSScrollView, isToRead: Bool = false) {
        isRichText = false
        allowsUndo = true
        for name in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
            // Once, for a view put in another scroll view.
            NotificationCenter.default.removeObserver(self, name: name, object: nil)
            NotificationCenter.default.addObserver(self, selector: #selector(undidOrRedid), name: name, object: nil)
        }
        usesFindBar = true
        isIncrementalSearchingEnabled = true
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isContinuousSpellCheckingEnabled = false
        isGrammarCheckingEnabled = false
        smartInsertDeleteEnabled = false
        textContainerInset = NSSize(width: PaddedView.padding + 2, height: 4)
        scrollSideways(in: scroll)
        scroll.documentView = self
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        lineNumbers = isToRead ? nil : LineNumbers(for: self, in: scroll)
    }

    override func setFrameSize(_ size: NSSize) { super.setFrameSize(filling(size)) }

    /// The theme's font and colors, for it and what it scrolls in.
    func apply(_ appearance: Appearance) {
        let text = NSColor(hex: appearance.textHex) ?? .textColor
        font = appearance.font
        textColor = text
        colors = SQLColors(appearance)
        backgroundColor = appearance.backgroundColor
        insertionPointColor = NSColor(hex: appearance.cursorHex ?? appearance.textHex) ?? text
        enclosingScrollView?.backgroundColor = appearance.backgroundColor
        if let lineNumbers { standOut(from: appearance.backgroundColor, text: text, numbers: lineNumbers) }
        placeholderMayHaveChanged()
    }

    // MARK: Completing

    /// Keeps them where they are in the text through a change to it, and
    /// forgets those the change takes away.
    private func moveFilledIn(_ range: NSRange, by change: Int) {
        filledIn = filledIn.compactMap { pair in
            func moved(_ at: Int) -> Int? {
                NSMaxRange(range) <= at ? at + change : range.location > at ? at : nil
            }
            guard let open = moved(pair.open), let close = moved(pair.close) else { return nil }
            return (open, close, pair.isPassed)
        }
    }

    /// Moves past a closing parenthesis that was filled in, when that is the
    /// one being typed.
    private func stepOverFilledIn() -> Bool {
        let cursor = selectedRange()
        let text = string as NSString
        guard let dialect, cursor.length == 0, !hasMarkedText(), cursor.location < text.length,
            text.character(at: cursor.location) == 41,
            let index = filledIn.firstIndex(where: { $0.close == cursor.location && !$0.isPassed })
        else { return false }
        let start = filledIn[index].open + 1
        let inside = text.substring(with: NSRange(location: start, length: cursor.location - start))
        guard SQLCompletion.closesWhatIsAround(inside, dialect: dialect) else { return false }
        filledIn[index].isPassed = true
        setSelectedRange(NSRange(location: cursor.location + 1, length: 0))
        return true
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        if string as? String == ")", replacementRange.location == NSNotFound, stepOverFilledIn() { return }
        isInserting = true
        super.insertText(string, replacementRange: replacementRange)
        isInserting = false
        keepByItsWord(completions)
        // After the completions, which it keeps clear of.
        defer { updateHint() }
        guard !completions.isOpen, let text = (string as? NSAttributedString)?.string ?? string as? String,
            text.count == 1, let typed = text.first
        else { return }
        if typed.isLetter || typed.isNumber || typed == "_" || typed == "." {
            updateCompletions()
        } else {
            dismissed = nil
        }
    }

    /// Return starts the new line with the spaces and tabs of this one, up to
    /// the cursor when that is among them.
    override func insertNewline(_ sender: Any?) {
        let cursor = selectedRange().location
        let text = string as NSString
        guard cursor <= text.length, !hasMarkedText() else { return super.insertNewline(sender) }
        var end = text.lineRange(for: NSRange(location: cursor, length: 0)).location
        let start = end
        while end < cursor, [32, 9].contains(text.character(at: end)) { end += 1 }
        guard end > start else { return super.insertNewline(sender) }
        dismissed = nil
        // One change, undone by itself.
        breakUndoCoalescing()
        insertText("\n" + text.substring(with: NSRange(location: start, length: end - start)), replacementRange: selectedRange())
        breakUndoCoalescing()
    }

    /// The spaces that count as one indent, where no tab says so.
    private static let indentWidth = 4

    /// Shift-Tab takes one indent off the cursor's line, or off each line
    /// with something selected.
    override func insertBacktab(_ sender: Any?) {
        guard !hasMarkedText() else { return }
        let text = string as NSString
        let selected = selectedRange()
        var ranges: [NSRange] = []
        var line = text.lineRange(for: NSRange(location: selected.location, length: 0))
        while true {
            let length = Self.firstIndent(of: line, in: text)
            if length > 0 { ranges.append(NSRange(location: line.location, length: length)) }
            let next = NSMaxRange(line)
            guard next < NSMaxRange(selected), next > line.location else { break }
            line = text.lineRange(for: NSRange(location: next, length: 0))
        }
        guard !ranges.isEmpty else { return }
        closeCompletions()
        // One change, undone by itself.
        breakUndoCoalescing()
        let pairs = filledIn
        guard shouldChangeText(inRanges: ranges.map { NSValue(range: $0) }, replacementStrings: ranges.map { _ in "" }) else { return }
        filledIn = pairs
        textStorage?.beginEditing()
        for range in ranges.reversed() {
            textStorage?.replaceCharacters(in: range, with: "")
            moveFilledIn(range, by: -range.length)
        }
        textStorage?.endEditing()
        func moved(_ at: Int) -> Int {
            at - ranges.reduce(0) { $0 + max(0, min(at, NSMaxRange($1)) - $1.location) }
        }
        let start = moved(selected.location)
        setSelectedRange(NSRange(location: start, length: moved(NSMaxRange(selected)) - start))
        didChangeText()
        breakUndoCoalescing()
    }

    /// How long the first indent of a line is: a tab with the few spaces
    /// before it, or as many spaces as one takes, or those there are.
    private static func firstIndent(of line: NSRange, in text: NSString) -> Int {
        var length = 0
        while length < min(line.length, indentWidth) {
            switch text.character(at: line.location + length) {
            case 9: return length + 1
            case 32: length += 1
            default: return length
            }
        }
        return length
    }

    // MARK: Moving to the start of a line

    // Command-Left is one of these, and the Edit menu's item the other.
    override func moveToLeftEndOfLine(_ sender: Any?) {
        moveToLineStart { super.moveToLeftEndOfLine(sender) }
    }

    override func moveToBeginningOfLine(_ sender: Any?) {
        moveToLineStart { super.moveToBeginningOfLine(sender) }
    }

    override func moveToLeftEndOfLineAndModifySelection(_ sender: Any?) {
        moveToLineStart { super.moveToLeftEndOfLineAndModifySelection(sender) }
    }

    override func moveToBeginningOfLineAndModifySelection(_ sender: Any?) {
        moveToLineStart { super.moveToBeginningOfLineAndModifySelection(sender) }
    }

    /// Stops at the first character after the indentation, or at the start of
    /// the line when it is there already. `move` goes to the start of the row,
    /// which is where it stays in the later rows of a line that wraps.
    private func moveToLineStart(_ move: () -> Void) {
        movingToLineStart = selectedRange()
        defer { movingToLineStart = nil }
        move()
    }

    /// Where a move to the start of a line goes instead. It is changed on its
    /// way, as a selection set after it would forget which end was moving.
    private func stoppingAtText(_ ranges: [NSValue]) -> [NSValue] {
        guard let old = movingToLineStart, ranges.count == 1, let new = ranges.first?.rangeValue, !hasMarkedText(),
            let text = textStart(ofLineAt: new.location), old.location != text
        else { return ranges }
        if new.length == 0 { return [NSValue(range: NSRange(location: text, length: 0))] }
        // A selection made from inside the indentation has no text to stop at.
        guard NSMaxRange(new) > text else { return ranges }
        return [NSValue(range: NSRange(location: text, length: NSMaxRange(new) - text))]
    }

    /// Where the text begins in the line that starts at `start`. Nil when no
    /// line does, or it has no indentation, or nothing else.
    private func textStart(ofLineAt start: Int) -> Int? {
        let line = lineOfText(at: start)
        guard line.location == start else { return nil }
        let text = string as NSString
        var at = start
        while at < NSMaxRange(line), [32, 9].contains(text.character(at: at)) { at += 1 }
        return at > start && at < NSMaxRange(line) ? at : nil
    }

    // MARK: Deleting

    override func deleteBackward(_ sender: Any?) {
        let selected = selectedRange()
        let range = selected.length > 0 ? selected : NSRange(location: selected.location - 1, length: 1)
        if !deleteWithClosing(range) { super.deleteBackward(sender) }
    }

    override func deleteForward(_ sender: Any?) {
        let selected = selectedRange()
        let range = selected.length > 0 ? selected : NSRange(location: selected.location, length: 1)
        if !deleteWithClosing(range) { super.deleteForward(sender) }
    }

    override func deleteToBeginningOfLine(_ sender: Any?) {
        if !deleteWholeLine() { super.deleteToBeginningOfLine(sender) }
    }

    /// Option-Delete stops at a dot or any other mark, so that a table goes
    /// and its schema stays. A mark goes by itself.
    override func deleteWordBackward(_ sender: Any?) {
        let selected = selectedRange()
        guard selected.length == 0, selected.location > 0, !hasMarkedText() else { return super.deleteWordBackward(sender) }
        let start = Self.wordStart(before: selected.location, in: string as NSString)
        let range = NSRange(location: start, length: selected.location - start)
        guard !deleteWithClosing(range), shouldChangeText(in: range, replacementString: "") else { return }
        textStorage?.replaceCharacters(in: range, with: "")
        didChangeText()
    }

    /// Where what Option-Delete takes begins: the spaces before the cursor,
    /// and then a name or one mark. The start of a line is a stop too.
    static func wordStart(before cursor: Int, in text: NSString) -> Int {
        var at = cursor
        func previous() -> NSRange { text.rangeOfComposedCharacterSequence(at: at - 1) }
        func isOne(_ range: NSRange, _ set: CharacterSet) -> Bool {
            text.substring(with: range).unicodeScalars.contains(where: set.contains)
        }
        while at > 0, isOne(previous(), .whitespaces) { at = previous().location }
        guard at > 0 else { return 0 }
        if isOne(previous(), .newlines) { return at < cursor ? at : previous().location }
        let name = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_"))
        guard isOne(previous(), name) else { return previous().location }
        while at > 0, isOne(previous(), name) { at = previous().location }
        return at
    }

    /// Deletes an opening parenthesis with its closing one, when that was
    /// filled in or nothing is between them. False when `range` is no such
    /// parenthesis, with nothing done.
    private func deleteWithClosing(_ range: NSRange) -> Bool {
        let text = string as NSString
        guard range.length == 1, range.location >= 0, NSMaxRange(range) <= text.length, !hasMarkedText(),
            text.character(at: range.location) == 40
        else { return false }
        let open = range.location
        let isEmpty = open + 1 < text.length && text.character(at: open + 1) == 41
        guard let close = filledIn.first(where: { $0.open == open })?.close ?? (isEmpty ? open + 1 : nil) else { return false }
        // One change, so that one undo brings both back.
        let whole = NSRange(location: open, length: close - open + 1)
        let inside = text.substring(with: NSRange(location: open + 1, length: close - open - 1))
        let nested = filledIn.filter { $0.open > open && $0.close < close }
        breakUndoCoalescing()
        guard shouldChangeText(in: whole, replacementString: inside) else { return true }
        textStorage?.replaceCharacters(in: whole, with: inside)
        filledIn += nested.map { ($0.open - 1, $0.close - 1, $0.isPassed) }
        setSelectedRange(NSRange(location: open, length: 0))
        didChangeText()
        breakUndoCoalescing()
        return true
    }

    /// Option-Escape or F5: the list, even with nothing typed.
    override func complete(_ sender: Any?) {
        dismissed = nil
        isAsked = true
        updateCompletions()
        if !completions.isOpen { NSSound.beep() }
        updateHint()
    }

    /// There are more names than when the last key was pressed. The list
    /// waits for the next one, not to move under the user's hand.
    func namesArrived() { updateHint() }

    /// Shows what the call at the cursor takes, or nothing outside of one.
    private func updateHint() {
        let cursor = selectedRange()
        guard assistance.hintsParameters, let dialect, let colors, let window, window.firstResponder === self,
            !hasMarkedText(), cursor.length == 0, let names = names?(),
            let hint = SQLParameterHint.at(cursor.location, in: string, dialect: dialect, names: names)
        else {
            dismissedHint = nil
            return parameterHint.close()
        }
        guard hint.open != dismissedHint else { return parameterHint.close() }
        dismissedHint = nil
        let editor = window.convertToScreen(convert(visibleRect, to: nil))
        func isInView(_ rect: NSRect) -> Bool {
            rect.midY > editor.minY && rect.midY < editor.maxY && rect.minX >= editor.minX - 1 && rect.minX <= editor.maxX + 1
        }
        let caret = caretRect(cursor.location)
        let place: ParameterHintPopup.Place
        let line = lineOfText(at: cursor.location)
        if hint.open >= line.location {
            // By the parenthesis, or the cursor when that has scrolled away.
            guard let anchor = [caretRect(hint.open), caret].first(where: isInView) else { return parameterHint.close() }
            place = .above(anchor)
        } else {
            guard isInView(caret) else { return parameterHint.close() }
            place = .beside(.init(start: line.location, cursor: caret, end: endOfText(around: line), editor: editor))
        }
        parameterHint.show(
            hint, at: place, avoiding: completions.frame, of: window,
            font: font ?? .monospacedSystemFont(ofSize: 12, weight: .regular), background: backgroundColor, colors: colors)
    }

    /// Where the cursor would be, on the screen.
    private func caretRect(_ location: Int) -> NSRect {
        firstRect(forCharacterRange: NSRange(location: location, length: 0), actualRange: nil)
    }

    /// The line that `location` is in, without its line break.
    private func lineOfText(at location: Int) -> NSRange {
        var start = 0
        var end = 0
        (string as NSString).getLineStart(&start, end: nil, contentsEnd: &end, for: NSRange(location: location, length: 0))
        return NSRange(location: start, length: end - start)
    }

    /// How far right the text goes in a line and the ones directly above and
    /// below, on the screen. A line that wraps fills the editor in all of its
    /// rows but the last, and only the line above has its last one here.
    private func endOfText(around line: NSRange) -> CGFloat {
        func end(_ line: NSRange) -> CGFloat {
            let end = caretRect(NSMaxRange(line))
            return abs(end.midY - caretRect(line.location).midY) < end.height / 2 ? end.maxX : .infinity
        }
        var farthest = end(line)
        if line.location > 0 {
            farthest = max(farthest, caretRect(NSMaxRange(lineOfText(at: line.location - 1))).maxX)
        }
        var next = 0
        (string as NSString).getLineStart(nil, end: &next, contentsEnd: nil, for: line)
        if next > NSMaxRange(line) { farthest = max(farthest, end(lineOfText(at: next))) }
        return farthest
    }

    /// Shows what fits at the cursor now, or nothing.
    private func updateCompletions() {
        let cursor = selectedRange()
        var names = names?() ?? .init()
        if !assistance.completesObjects {
            names.catalog = []
            names.triggerColumns = []
        }
        guard isEditable, assistance.completes, let dialect, let colors, let window, window.firstResponder === self, !hasMarkedText(),
            cursor.length == 0, !(marksMacroValues && MacroPlaceholder.isBeingWritten(at: cursor.location, of: string)),
            let found = SQLCompletion.at(cursor.location, in: string, dialect: dialect, names: names, isAsked: isAsked),
            found.range.location != dismissed
        else { return closeCompletions() }
        dismissed = nil
        let start = firstRect(forCharacterRange: NSRange(location: found.range.location, length: 0), actualRange: nil)
        completions.show(
            found, at: start, of: window, font: font ?? .monospacedSystemFont(ofSize: 12, weight: .regular),
            background: backgroundColor, colors: colors)
    }

    func closeCompletions() {
        isAsked = false
        completions.close()
    }

    private func dismissCompletions() {
        dismissed = completions.completion?.range.location
        closeCompletions()
    }

    private func acceptCompletion() {
        guard let completion = completions.completion, let item = completions.selected else { return }
        closeCompletions()
        guard NSMaxRange(completion.range) <= (string as NSString).length else { return }
        // Undone by itself, leaving what was typed.
        breakUndoCoalescing()
        insertText(item.text, replacementRange: completion.range)
        if item.caretFromEnd > 0 {
            let close = selectedRange().location - item.caretFromEnd
            filledIn.append((close - 1, close, false))
            setSelectedRange(NSRange(location: close, length: 0))
        }
        breakUndoCoalescing()
    }

    override func doCommand(by selector: Selector) {
        // Command-Period stops the query, whatever is showing.
        if selector == #selector(cancelOperation(_:)), !completions.isOpen, parameterHint.isOpen,
            NSApp?.currentEvent?.modifierFlags.contains(.command) != true
        {
            dismissedHint = parameterHint.hint?.open
            return parameterHint.close()
        }
        guard completions.isOpen else { return super.doCommand(by: selector) }
        switch selector {
        case #selector(moveUp(_:)): completions.move(by: -1)
        case #selector(moveDown(_:)): completions.move(by: 1)
        case #selector(cancelOperation(_:)): dismissCompletions()
        case #selector(insertNewline(_:)), #selector(insertTab(_:)):
            // With the word written out already, Return is a new line.
            if let item = completions.selected, completions.completion?.isWritten(item) == true {
                closeCompletions()
                if selector == #selector(insertNewline(_:)) { super.doCommand(by: selector) }
                return
            }
            acceptCompletion()
        default: super.doCommand(by: selector)
        }
    }

    override func setSelectedRanges(
        _ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting stillSelectingFlag: Bool
    ) {
        super.setSelectedRanges(stoppingAtText(ranges), affinity: affinity, stillSelecting: stillSelectingFlag)
        // The cursor went elsewhere.
        guard !isEditing else { return }
        closeCompletions()
        if !stillSelectingFlag { updateHint() }
    }

    override func resignFirstResponder() -> Bool {
        closeCompletions()
        parameterHint.close()
        return super.resignFirstResponder()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        closeCompletions()
        parameterHint.close()
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        center.removeObserver(self, name: NSWindow.didResizeNotification, object: nil)
        center.removeObserver(self, name: NSView.boundsDidChangeNotification, object: nil)
        guard let newWindow else { return }
        center.addObserver(self, selector: #selector(windowLeft), name: NSWindow.didResignKeyNotification, object: newWindow)
        center.addObserver(self, selector: #selector(viewMovedAway), name: NSWindow.didResizeNotification, object: newWindow)
        if let clip = enclosingScrollView?.contentView {
            clip.postsBoundsChangedNotifications = true
            center.addObserver(self, selector: #selector(viewMovedAway), name: NSView.boundsDidChangeNotification, object: clip)
        }
    }

    /// The list would no longer be by its word. Typing scrolls too, and then
    /// shows it again where the word is.
    @objc private func viewMovedAway() {
        guard !isEditing, !isInserting else { return }
        closeCompletions()
        // It follows its line instead.
        if parameterHint.isOpen { updateHint() }
    }

    @objc private func windowLeft() {
        closeCompletions()
        parameterHint.close()
    }

    // MARK: Marking and coloring

    /// Underlines where an error points, in red, until the text changes, it
    /// runs again or the tab runs somewhere else.
    /// The cursor and the selection stay where they are.
    func markError(_ range: NSRange) {
        guard let storage = textStorage, NSMaxRange(range) <= storage.length, range.length > 0 else { return }
        storage.addAttributes(
            [.underlineStyle: NSUnderlineStyle.thick.rawValue, .underlineColor: NSColor.systemRed], range: range)
        scrollRangeToVisible(range)
    }

    func clearErrorMark() {
        guard let storage = textStorage else { return }
        let whole = NSRange(location: 0, length: storage.length)
        storage.removeAttribute(.underlineStyle, range: whole)
        storage.removeAttribute(.underlineColor, range: whole)
    }

    /// Colors all of it again, and drops an error's mark. Attributes are set
    /// on the storage directly, so they are no step to undo.
    func highlight() {
        guard let storage = textStorage, let colors else { return }
        let whole = NSRange(location: 0, length: storage.length)
        storage.beginEditing()
        clearErrorMark()
        storage.addAttribute(.foregroundColor, value: colors.text, range: whole)
        if let dialect {
            for token in SQLTokenizer.tokens(in: storage.string, dialect: dialect, opensBodies: true) {
                storage.addAttribute(.foregroundColor, value: colors.color(token.kind), range: token.range)
            }
        }
        if marksMacroValues {
            for place in MacroPlaceholder.all(in: storage.string) {
                storage.addAttribute(.foregroundColor, value: colors.parameter, range: place.range)
            }
        }
        storage.endEditing()
        typingAttributes[.foregroundColor] = colors.text
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if window?.firstResponder === self, modifiers == .command, event.keyCode == 36 || event.keyCode == 76 {
            closeCompletions()
            parameterHint.close()
            onRun?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    /// Escape and Command-Period.
    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }
}

/// The rows of one result, in a table that builds only the rows on screen.
@MainActor
final class ResultGrid: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    let scrollView = NSScrollView()
    /// Export Results was asked for.
    var onExport: (() -> Void)?
    /// The grid now shows rows, or no longer does.
    var onResultChange: ((Bool) -> Void)?
    /// The lines between cells, as one solid color.
    private(set) var borderFill = NSColor.separatorColor
    private var hasRows: Bool { !(result?.rows.isEmpty ?? true) }
    private var popover: NSPopover?
    private let table = ResultTableView()
    private var result: QueryResult?
    private var font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    private var textColor = NSColor.textColor
    private var rowColor = NSColor.clear
    private var stripeColor = NSColor.clear
    private var borderColor = NSColor.separatorColor
    private static let cellID = NSUserInterfaceItemIdentifier("cell")
    private static let rowID = NSUserInterfaceItemIdentifier("row")

    override init() {
        super.init()
        table.dataSource = self
        table.delegate = self
        table.allowsMultipleSelection = true
        table.allowsColumnReordering = false
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.gridStyleMask = []
        table.intercellSpacing = NSSize(width: 0, height: 0)
        table.style = .plain
        table.rows = { [weak self] indexes in
            guard let rows = self?.result?.rows else { return [] }
            return indexes.compactMap { rows.indices.contains($0) ? rows[$0] : nil }
        }
        table.target = self
        table.doubleAction = #selector(viewClickedValue)
        table.menu = NSMenu()
        table.menu?.delegate = self
        scrollView.documentView = table
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
    }

    func apply(font: NSFont, text: NSColor, background: NSColor) {
        self.font = font
        textColor = text
        table.backgroundColor = background
        borderColor = text.withAlphaComponent(0.08)
        borderFill = background.blended(withFraction: 0.11, of: text) ?? background
        rowColor = background.blended(withFraction: 0.03, of: text) ?? background
        stripeColor = background.blended(withFraction: 0.06, of: text) ?? background
        scrollView.backgroundColor = background
        table.rowHeight = GridCell.rowHeight(for: font)
        show(result)
    }

    /// Shows a result's rows, or an empty grid for nil.
    func show(_ result: QueryResult?) {
        self.result = result
        for column in table.tableColumns { table.removeTableColumn(column) }
        let sample = result?.rows.prefix(200) ?? []
        let headerFont = GridHeaderCell.font(for: font)
        let width = { (text: String, font: NSFont) in (text as NSString).size(withAttributes: [.font: font]).width }
        for (index, column) in (result?.columns ?? []).enumerated() {
            let item = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("\(index)"))
            let header = GridHeaderCell(textCell: column.name)
            header.font = headerFont
            header.textColor = textColor
            item.headerCell = header
            item.headerToolTip = column.typeName
            let widest = sample.reduce(width(column.name, headerFont)) { max($0, width(QueryText.cell($1[index] ?? "NULL"), font)) }
            item.width = min(max((widest + GridCell.padding.width * 2 + 2).rounded(.up), 48), 360)
            item.minWidth = 24
            table.addTableColumn(item)
        }
        table.reloadData()
        table.scrollRowToVisible(0)
        popover?.close()
        onResultChange?(hasRows)
    }

    // MARK: Viewing a value

    @objc private func viewClickedValue() {
        viewValue(row: table.clickedRow, column: table.clickedColumn)
    }

    /// Shows a cell's whole value, JSON laid out, in a popover by the cell.
    func viewValue(row: Int, column: Int) {
        guard let result, result.rows.indices.contains(row), result.columns.indices.contains(column),
            result.rows[row].indices.contains(column)
        else { return }
        let info = result.columns[column]
        let value = result.rows[row][column]
        var text = value ?? "NULL"
        if value != nil, CatalogIcon.valueKind(info.typeName) == .document { text = QueryText.prettyJSON(text) }

        let textView = NSTextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.usesFindBar = true
        textView.font = NSFont.monospacedSystemFont(ofSize: font.pointSize, weight: .regular)
        textView.textColor = value == nil ? .secondaryLabelColor : .labelColor
        textView.backgroundColor = .clear
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 4, height: 6)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.string = text
        let scroll = NSScrollView()
        scroll.documentView = textView
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder

        let characters = value.map { "\($0.count) characters" } ?? "NULL"
        let heading = NSTextField(labelWithString: "\(info.name) · \(info.typeName) · \(characters)")
        heading.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
        heading.textColor = .secondaryLabelColor
        heading.lineBreakMode = .byTruncatingMiddle
        let stack = StackedView(top: heading, bottom: nil, gap: 6, rest: scroll)
        let box = InsetView(stack, by: 10)
        let controller = NSViewController()
        controller.view = box
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).count
        let height = min(max(CGFloat(lines) * GridCell.lineHeight(for: textView.font!) + 60, 120), 420)
        controller.preferredContentSize = NSSize(width: 520, height: height)

        popover?.close()
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = controller
        self.popover = popover
        table.scrollColumnToVisible(column)
        popover.show(relativeTo: table.frameOfCell(atColumn: column, row: row), of: table, preferredEdge: .maxY)
        box.window?.makeFirstResponder(textView)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let row = table.clickedRow, column = table.clickedColumn
        if row >= 0, column >= 0 {
            menu.addItem(item("View Value", #selector(viewClickedValue)))
            menu.addItem(item("Copy Value", #selector(copyClickedValue)))
            menu.addItem(.separator())
        }
        if hasRows {
            menu.addItem(item("Export Results…", #selector(exportResults)))
        }
    }

    private func item(_ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    @objc private func copyClickedValue() {
        let row = table.clickedRow, column = table.clickedColumn
        guard let rows = result?.rows, rows.indices.contains(row), rows[row].indices.contains(column) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(rows[row][column] ?? "", forType: .string)
    }

    // MARK: Export

    /// Opens the export wizard, which the pane puts up.
    @objc func exportResults() {
        guard hasRows, let onExport else { return NSSound.beep() }
        onExport()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { result?.rows.count ?? 0 }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let tableColumn, let column = Int(tableColumn.identifier.rawValue), let rows = result?.rows,
            rows.indices.contains(row), rows[row].indices.contains(column)
        else { return nil }
        let cell = tableView.makeView(withIdentifier: Self.cellID, owner: nil) as? GridCell ?? GridCell()
        cell.identifier = Self.cellID
        if let value = rows[row][column] {
            cell.show(QueryText.cell(value), font: font, color: textColor)
        } else {
            cell.show("NULL", font: font, color: textColor.withAlphaComponent(0.4))
        }
        return cell
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let view = tableView.makeView(withIdentifier: Self.rowID, owner: nil) as? GridRowView ?? GridRowView()
        view.identifier = Self.rowID
        view.fill = row % 2 == 1 ? stripeColor : rowColor
        view.border = borderColor
        view.needsDisplay = true
        return view
    }
}

/// A button of the result toolbar: an icon in the theme's text, with a
/// patch behind it under the pointer, as in a panel's header. What it does is
/// in its tooltip. Drawn here, as AppKit's toolbar buttons tint their icon
/// with the system accent.
final class ToolbarButton: NSButton {
    private let icon: Icon
    private var text = NSColor.textColor
    private var isHovered = false { didSet { needsDisplay = true } }
    private static let side: CGFloat = 24

    init(icon: Icon, help: String) {
        self.icon = icon
        super.init(frame: .zero)
        title = ""
        isBordered = false
        imagePosition = .imageOnly
        setButtonType(.momentaryChange)
        toolTip = help
        setAccessibilityLabel(help)
        render()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func style(text: NSColor) {
        self.text = text
        render()
    }

    override var isEnabled: Bool { didSet { render() } }

    private func render() {
        image = icon.image(size: 16, color: text.withAlphaComponent(isEnabled ? 0.8 : 0.35))
        needsDisplay = true
    }

    override var intrinsicContentSize: NSSize { NSSize(width: Self.side, height: Self.side) }
    override var fittingSize: NSSize { intrinsicContentSize }

    override func draw(_ dirtyRect: NSRect) {
        if isEnabled, isHighlighted || isHovered {
            text.withAlphaComponent(isHighlighted ? 0.2 : 0.1).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 5, yRadius: 5).fill()
        }
        super.draw(dirtyRect)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackHover()
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
}

/// A row padded inside its own edges, on a solid color or none: the
/// strip of buttons above the result grid, and the pane's other rows.
final class ToolbarStrip: NSView {
    private let row: RowView
    private let padding: NSSize
    /// The least height of its row, to match a bar with taller buttons.
    private let rowHeight: CGFloat
    var fill = NSColor.clear { didSet { needsDisplay = true } }
    /// A line under it, as `Divider` draws one, to set it apart from what is below.
    private let hasLine: Bool
    private var lineHeight: CGFloat { hasLine ? 1 : 0 }

    init(
        _ row: RowView, padding: NSSize = NSSize(width: 8, height: 5), rowHeight: CGFloat = 0, hasLine: Bool = false
    ) {
        self.row = row
        self.padding = padding
        self.rowHeight = rowHeight
        self.hasLine = hasLine
        super.init(frame: .zero)
        addSubview(row)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }

    override var fittingSize: NSSize {
        let inner = row.height(forWidth: max(bounds.width - padding.width * 2, 0))
        return NSSize(width: bounds.width, height: max(inner, rowHeight) + padding.height * 2 + lineHeight)
    }

    override func layout() {
        super.layout()
        row.frame = bounds.insetBy(dx: padding.width, dy: padding.height)
        row.frame.size.height -= lineHeight
        // A shorter row goes in the middle.
        let inner = row.height(forWidth: row.frame.width)
        if inner < rowHeight { row.frame = row.frame.insetBy(dx: 0, dy: ((row.frame.height - inner) / 2).rounded(.down)) }
    }

    override func draw(_ dirtyRect: NSRect) {
        fill.setFill()
        bounds.fill()
        guard hasLine else { return }
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1).fill(using: .sourceOver)
    }
}

/// One view kept a fixed distance inside its own edges.
private final class InsetView: NSView {
    private let inset: CGFloat
    init(_ content: NSView, by inset: CGFloat) {
        self.inset = inset
        super.init(frame: .zero)
        addSubview(content)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layout() {
        super.layout()
        subviews.first?.frame = bounds.insetBy(dx: inset, dy: inset)
    }
}

/// One cell of the result grid: a single line of text, inset evenly on every side.
final class GridCell: NSView {
    static let padding = NSSize(width: 6, height: 12)
    private var text = NSAttributedString()
    private var lineHeight: CGFloat = 0

    /// A line of the font, the padding above and below it, and the border under the row.
    static func rowHeight(for font: NSFont) -> CGFloat {
        lineHeight(for: font) + padding.height * 2 + 1
    }

    private static var lineHeights: [NSFont: CGFloat] = [:]

    static func lineHeight(for font: NSFont) -> CGFloat {
        if let known = lineHeights[font] { return known }
        let height = NSLayoutManager().defaultLineHeight(for: font).rounded(.up)
        lineHeights[font] = height
        return height
    }

    /// The font with digits of one width, so numbers line up down a column.
    static func evenDigits(_ font: NSFont) -> NSFont {
        let even = font.fontDescriptor.addingAttributes([
            .featureSettings: [[NSFontDescriptor.FeatureKey.typeIdentifier: kNumberSpacingType,
                                NSFontDescriptor.FeatureKey.selectorIdentifier: kMonospacedNumbersSelector]]
        ])
        return NSFont(descriptor: even, size: font.pointSize) ?? font
    }

    override var isFlipped: Bool { true }

    func show(_ string: String, font: NSFont, color: NSColor) {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        text = NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style])
        lineHeight = Self.lineHeight(for: font)
        setAccessibilityLabel(string)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let rect = NSRect(x: Self.padding.width, y: Self.padding.height,
                          width: max(bounds.width - Self.padding.width * 2, 0), height: lineHeight)
        text.draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
}

/// A column header of the result grid: its title inset like the cells below it, in the grid's font.
/// It keeps its font and color in the cell's own `font` and `textColor`, never in Swift stored
/// properties: AppKit copies cells with `NSCopyObject`, which does not retain those, and a
/// copy drawn later (the header redraws when the app goes to the background) crashed.
final class GridHeaderCell: NSTableHeaderCell {
    static func font(for font: NSFont) -> NSFont {
        NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
    }

    override func drawInterior(withFrame cellFrame: NSRect, in controlView: NSView) {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let titleFont = font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        let title = NSAttributedString(
            string: stringValue,
            attributes: [.font: titleFont, .foregroundColor: textColor ?? .headerTextColor, .paragraphStyle: style])
        let lineHeight = GridCell.lineHeight(for: titleFont)
        let rect = NSRect(x: cellFrame.minX + GridCell.padding.width, y: (cellFrame.midY - lineHeight / 2).rounded(),
                          width: max(cellFrame.width - GridCell.padding.width * 2, 0), height: lineHeight)
        title.draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }
}

/// A row of the result grid: its stripe, and a border under it and after each column.
final class GridRowView: NSTableRowView {
    var fill = NSColor.clear
    var border = NSColor.separatorColor

    override func drawBackground(in dirtyRect: NSRect) {
        fill.setFill()
        bounds.fill()
        border.setFill()
        NSRect(x: 0, y: isFlipped ? bounds.maxY - 1 : 0, width: bounds.width, height: 1).fill()
        guard let table = superview as? NSTableView else { return }
        for index in table.tableColumns.indices {
            let edge = table.rect(ofColumn: index).maxX
            NSRect(x: edge - 1, y: 0, width: 1, height: bounds.height).fill()
        }
    }
}

/// Command-C copies the selected rows, whole, as tab-separated text.
final class ResultTableView: NSTableView {
    var rows: ((IndexSet) -> [[String?]])?

    @objc func copy(_ sender: Any?) {
        guard let rows = rows?(selectedRowIndexes), !rows.isEmpty else { return NSSound.beep() }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(QueryText.tabSeparated(rows), forType: .string)
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(copy(_:)) { return !selectedRowIndexes.isEmpty }
        return super.validateUserInterfaceItem(item)
    }
}

extension QueryPane: SavedConnectionUser {
    var connectedDatabase: String? { reportedDatabase ?? nil }

    /// Turned off in the Connections panel: stop, and close.
    func letGoOfConnection() {
        guard connection != nil else { return }
        connection?.cancel()
        running?.cancel()
        dropConnection()
        sayStatus("Disconnected from the Connections panel; the next run connects again")
    }
}
