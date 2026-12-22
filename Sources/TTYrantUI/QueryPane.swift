import AppKit
import DatabaseDriver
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
    /// The saved connection it runs on, by id, or nil when the connection
    /// line says where.
    let savedConnectionID: String?
    /// The database on that connection's server, when it is not the one
    /// the connection names.
    private let database: String?
    private weak var connections: ConnectionStore?
    /// The database the store was told this tab is connected to, while it is.
    private var reportedDatabase: String??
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
    private var exportSheet: NSWindow?
    /// Rows shown when a query ends in no LIMIT, and at most, from the settings.
    private var rowLimit = Appearance.defaultDatabaseRowLimit
    private var maxRows = Appearance.defaultDatabaseMaxRows
    /// The row cap the shown results ran with.
    private var shownCap = RowCap(count: Appearance.defaultDatabaseRowLimit, reason: .query)

    /// The saved query it is, or nil for a tab never saved.
    private(set) var file: SavedQuery?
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
    var title: String { file.map { (isEdited ? "• " : "") + $0.name } ?? source }
    var onTitleChange: (() -> Void)?
    var onDirectoryChange: (() -> Void)?
    var onClose: (() -> Void)?
    /// A run on a saved connection reached the database: the connection's
    /// id, the database, the names the SQL wrote before a dot, and the
    /// schema unqualified names land in, when known.
    var onRan: ((String, String?, [String], String?) -> Void)?

    private let padded = PaddedView()
    private let connectionField = NSTextField()
    private let runButton = NSButton()
    private let editor = QueryTextView()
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
        return settings
    }

    private var connectionToSave: [String: String] {
        if let savedConnectionID {
            var settings = ["driver": driverID, "connection": savedConnectionID]
            if let database { settings["database"] = database }
            return settings
        }
        var connection = ConnectionSettings()
        connection["url"] = connectionField.stringValue
        // The driver the line is for, which may not have run yet: its own
        // scrubbing knows where its URLs keep a password.
        let saving = lineDriver()
        let kept = saving?.savable(connection) ?? connection
        var settings = ["driver": saving?.id ?? driverID]
        if let url = kept["url"] { settings["url"] = url }
        return settings
    }

    /// A tab from saved settings, or a blank one from none. With a
    /// `connection` it runs on that saved connection, which `connections`
    /// has; its driver is the saved connection's.
    init(settings: [String: String], appearance: Appearance, connections: ConnectionStore? = nil) {
        savedConnectionID = settings["connection"]
        database = savedConnectionID == nil ? nil : settings["database"]
        self.connections = connections
        defer { if savedConnectionID != nil { connections?.register(self) } }
        let saved = savedConnectionID.flatMap { connections?.saved.connection($0) }
        driverID = saved?.driver ?? settings["driver"] ?? Drivers.standard
        driver = (connections?.registry ?? Drivers.registry).driver(driverID)
        super.init()
        build()
        if savedConnectionID != nil {
            let name = [saved?.name, database].compactMap { $0 }.joined(separator: " · ")
            connectionField.stringValue = saved == nil ? "A saved connection that is gone" : name
            connectionField.isEditable = false
            connectionField.isSelectable = false
            source = saved == nil ? "Query" : name
        } else {
            connectionField.stringValue = settings["url"] ?? ""
        }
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
        wasEdited = isEdited
        editor.onEdit = { [weak self] in self?.editedStateMayHaveChanged() }
        followConnectionLine()
        editor.dialect = driver?.dialect
        apply(appearance)
        if let driver {
            sayStatus("Not connected")
            say("⌘↩ runs the selection, or everything. ⌘. cancels. \(driver.name) results stop at \(rowLimit.formatted()) rows unless the query ends in a LIMIT.")
        } else {
            sayStatus("Unavailable")
            say("This tab was made for “\(driverID)”, which this build of TTYrant has no driver for.")
        }
    }

    // MARK: Pane

    func viewDidAttach() {
        guard !hasPlacedDivider, split.bounds.height > 0 else { return }
        hasPlacedDivider = true
        split.setPosition((split.bounds.height * 0.4).rounded(), ofDividerAt: 0)
    }

    func apply(_ appearance: Appearance) {
        rowLimit = appearance.databaseRowLimit
        maxRows = appearance.databaseMaxRows
        let text = NSColor(hex: appearance.textHex) ?? .textColor
        let background = appearance.backgroundColor
        padded.edgeColor = background
        editor.font = appearance.font
        editor.textColor = text
        editor.colors = SQLColors(appearance)
        editor.backgroundColor = background
        editor.insertionPointColor = NSColor(hex: appearance.cursorHex ?? appearance.textHex) ?? text
        editorScroll.backgroundColor = background
        grid.apply(font: GridCell.evenDigits(appearance.appFont), text: text, background: background)
        toolbar?.fill = grid.borderFill
        // The theme's text and font, not the system accent.
        exportButton.style(text: text)
        for label in [footer, statusLabel] {
            label.font = appearance.appFont
            label.textColor = text.withAlphaComponent(0.7)
        }
        connectionField.font = appearance.font
    }

    func terminate() {
        running?.cancel()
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

    func run() {
        guard running == nil else { return NSSound.beep() }
        followConnectionLine()
        guard let driver else { return NSSound.beep() }
        guard let (sql, offset) = QueryText.toRun(editor.string, selection: editor.selectedRange()) else {
            return NSSound.beep()
        }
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
        do {
            let results = try await connection.run(sql, rowLimit: cap.count)
            shownSQL = sql
            show(results, elapsed: clock.now - start)
        } catch {
            elapsed = clock.now - start
            shownSQL = sql
            show(error, sql: sql, offset: offset)
        }
        let schema = await connection.currentSchema()
        shownSchema = schema
        if let savedConnectionID {
            onRan?(savedConnectionID, reportedDatabase ?? nil, QueryText.qualifiers(in: sql, dialect: driver.dialect), schema)
        }
    }

    /// What the tab connects with, and a key that changes when that does.
    private func connectionSettings(_ driver: any DatabaseDriver) throws -> (ConnectionSettings, String) {
        let target = connectionField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        var settings = ConnectionSettings()
        settings["url"] = target
        if let savedConnectionID {
            guard let saved = connections?.settings(for: savedConnectionID) else {
                throw DatabaseError(kind: .connection, message: "This tab's saved connection has been removed.")
            }
            settings = saved
            if let database, let field = driver.databaseField { settings[field] = database }
        }
        // Editing a saved connection changes what this tab connects with.
        let key = savedConnectionID.map { "\($0) \(settings.values.sorted { $0.key < $1.key })" } ?? target
        return (settings, key)
    }

    /// Puts up the export wizard for the query whose results are shown.
    private func showExportWizard() {
        guard exportSheet == nil, let window = view.window, let driver, let shownSQL else { return NSSound.beep() }
        let model = ExportWizardModel(
            query: QueryText.exportQuery(shownSQL, dialect: driver.dialect),
            source: connection?.summary ?? title,
            name: QueryText.exportFileName(
                database: connection?.database ?? database, schema: shownSchema, sql: shownSQL, dialect: driver.dialect),
            connect: { [weak self] in
                guard let self else { throw CancellationError() }
                return try await driver.connect(try connectionSettings(driver).0)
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
        let (settings, key) = try connectionSettings(driver)
        if let connection, connectedTo == key { return connection }
        dropConnection()
        sayStatus("Connecting…")
        wait(for: "Connecting…")
        do {
            let opened = try await driver.connect(settings)
            connection = opened
            connectedTo = key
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

    private func showRunning(_ isRunning: Bool) {
        runButton.title = isRunning ? "Cancel" : "Run"
        runButton.keyEquivalent = ""
        connectionField.isEnabled = !isRunning || savedConnectionID != nil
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

    // MARK: Saving

    private func editedStateMayHaveChanged() {
        guard isEdited != wasEdited else { return }
        wasEdited = isEdited
        if file != nil { onTitleChange?() }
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
        guard let chosen = prompts.saveAs(destination(connections), connections) else { return false }
        if connections.queries.exists(chosen) {
            guard prompts.replace(
                "Replace “\(chosen.name)”?", "A query with that name is already saved there. Its text would be lost.")
            else { return false }
        }
        return write(to: chosen, prompts)
    }

    /// Before the tab closes: asks what to do with unsaved changes. False
    /// when it should stay open, a save called off or failed among them.
    func offerToSave(_ prompts: QueryPrompts) -> Bool {
        guard isEdited else { return true }
        return switch prompts.closing(file?.name ?? title, file != nil) {
        case .save: save(prompts)
        case .saveAs: saveAs(prompts)
        case .dontSave: true
        case .cancel: false
        }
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
            try queries.save(text, as: query)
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

        runButton.title = "Run"
        runButton.bezelStyle = .rounded
        runButton.target = self
        runButton.action = #selector(runOrCancel)
        runButton.setContentHuggingPriority(.required, for: .horizontal)

        let bar = RowView(leading: [], flexible: connectionField, trailing: [runButton], spacing: 8)

        editor.onRun = { [weak self] in self?.run() }
        editor.onCancel = { [weak self] in self?.cancel() }
        editor.isRichText = false
        editor.allowsUndo = true
        editor.usesFindBar = true
        editor.isIncrementalSearchingEnabled = true
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isContinuousSpellCheckingEnabled = false
        editor.isGrammarCheckingEnabled = false
        editor.smartInsertDeleteEnabled = false
        editor.textContainerInset = NSSize(width: PaddedView.padding + 2, height: 4)
        editor.isVerticallyResizable = true
        editor.isHorizontallyResizable = false
        editor.autoresizingMask = [.width]
        editor.textContainer?.widthTracksTextView = true
        editor.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        editorScroll.documentView = editor
        editorScroll.hasVerticalScroller = true
        editorScroll.autohidesScrollers = true
        editorScroll.borderType = .noBorder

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
        split.addSubview(editorScroll)
        split.addSubview(results)
        split.autosaveName = nil
        let content = StackedView(
            top: ToolbarStrip(bar, padding: NSSize(width: PaddedView.padding, height: PaddedView.padding)), bottom: nil, gap: 0,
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
        (view as? RowView)?.height(forWidth: width) ?? view.fittingSize.height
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

    private func place(width: CGFloat) -> [Placement] {
        var placements: [Placement] = []
        var x: CGFloat = 0
        for view in leading where !view.isHidden {
            let size = view.fittingSize
            placements.append(Placement(view: view, x: x, size: size))
            x += size.width + spacing
        }
        var right = width
        for view in trailing.reversed() where !view.isHidden {
            var size = view.fittingSize
            size.width = min(size.width, width / 2)
            right -= size.width
            placements.append(Placement(view: view, x: right, size: size))
            right -= spacing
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

/// The query editor: plain text, with Command-Return to run and
/// Command-Period or Escape to cancel.
final class QueryTextView: NSTextView {
    var onRun: (() -> Void)?
    var onCancel: (() -> Void)?
    var onEdit: (() -> Void)?
    /// How the text is colored; nil leaves it plain.
    var dialect: SQLDialect? {
        didSet { highlight() }
    }
    var colors: SQLColors? {
        didSet { highlight() }
    }

    override func didChangeText() {
        super.didChangeText()
        highlight()
        onEdit?()
    }

    /// Underlines where an error points, in red, until the text changes.
    /// The cursor and the selection stay where they are.
    func markError(_ range: NSRange) {
        guard let storage = textStorage, NSMaxRange(range) <= storage.length, range.length > 0 else { return }
        storage.addAttributes(
            [.underlineStyle: NSUnderlineStyle.thick.rawValue, .underlineColor: NSColor.systemRed], range: range)
        scrollRangeToVisible(range)
    }

    /// Colors all of it again, and drops an error's mark. Attributes are set
    /// on the storage directly, so they are no step to undo.
    func highlight() {
        guard let storage = textStorage, let colors else { return }
        let whole = NSRange(location: 0, length: storage.length)
        storage.beginEditing()
        storage.removeAttribute(.underlineStyle, range: whole)
        storage.removeAttribute(.underlineColor, range: whole)
        storage.addAttribute(.foregroundColor, value: colors.text, range: whole)
        if let dialect {
            for token in SQLTokenizer.tokens(in: storage.string, dialect: dialect, opensBodies: true) {
                storage.addAttribute(.foregroundColor, value: colors.color(token.kind), range: token.range)
            }
        }
        storage.endEditing()
        typingAttributes[.foregroundColor] = colors.text
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if window?.firstResponder === self, modifiers == .command, event.keyCode == 36 || event.keyCode == 76 {
            onRun?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    /// Escape and Command-Period. No word completion: the tab offers none.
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
    var fill = NSColor.clear { didSet { needsDisplay = true } }

    init(_ row: RowView, padding: NSSize = NSSize(width: 8, height: 5)) {
        self.row = row
        self.padding = padding
        super.init(frame: .zero)
        addSubview(row)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }

    override var fittingSize: NSSize {
        let inner = row.height(forWidth: max(bounds.width - padding.width * 2, 0))
        return NSSize(width: bounds.width, height: inner + padding.height * 2)
    }

    override func layout() {
        super.layout()
        row.frame = bounds.insetBy(dx: padding.width, dy: padding.height)
    }

    override func draw(_ dirtyRect: NSRect) {
        fill.setFill()
        bounds.fill()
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
