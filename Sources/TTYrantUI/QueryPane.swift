import AppKit
import DatabaseDriver
import SwiftUI
import MySQLDriver
import PostgresDriver
import SQLServerDriver
import TTYrantKit

/// The databases this build can talk to.
enum Drivers {
    static let registry = DriverRegistry([PostgresDriver(), MySQLDriver(), SQLServerDriver()])
    /// What a new query tab uses, and one whose connection line is no
    /// other driver's URL.
    static let standard = "postgres"
}

/// A query tab: a connection, an editor above, results below. It runs what
/// is typed and shows what comes back; rows changed in the grid are saved only
/// through a review of the SQL.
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
    private var sessionDatabase: String? { didSet { onStatusChange?() } }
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
    /// What the tab was saved on and the server does not have for the user.
    private enum Missing { case database, schema }
    private var missing: Missing?
    /// Whether to look, when the tab shows, if the server still has them:
    /// until it has connected there, or runs somewhere else.
    private var looksForPlace = false
    private var checkingPlace: Task<Void, Never>?
    /// One that a run stopped, and that may still hold a connection.
    private var endingCheck: Task<Void, Never>?
    /// What the last look connected with, unless it is worth another. One
    /// that failed is not: it would ask for the password again, or have a
    /// wrong one refused until the server locks the login.
    private var lookedWith: String?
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
    private var connection: (any DatabaseConnection)? { didSet { onStatusChange?() } }
    /// Whether that connection had a transaction open after the last run.
    private(set) var isInTransaction = false {
        didSet {
            guard isInTransaction != oldValue else { return }
            onStatusChange?()
            // Its tab is marked while it is.
            onTitleChange?()
        }
    }
    /// What the status bar says while there is no connection.
    private var whyNotConnected = "Not connected" { didSet { onStatusChange?() } }
    /// Why an unused connection was not closed, until the next run.
    private var keptOpen: String? { didSet { onStatusChange?() } }
    /// What the connection line said when the connection was made.
    private var connectedTo: String?
    private var running: Task<Void, Never>?
    /// True while a query, not a connection, is under way: only that can be canceled.
    private var querying = false
    /// `running` is waiting for a connection, which can take a minute or more.
    private var isConnecting = false
    /// `running` is finding what to send in the tab's text. Nothing has been sent.
    private var isReading = false
    /// It stopped a look at the server, which is due again if nothing is sent.
    private var stoppedLook = false
    private var results: [QueryResult] = []
    private var elapsed: Duration = .zero
    /// What the server said in all of `results`.
    private var said: [ServerMessage] = []
    /// What the line under the grid says of the last run's error, until a result is picked, or of a plan.
    private var runLine: [QueryText.Part]?
    private var hasPlan = false
    private var runMessages = RunMessages()
    /// Whether the last run has anything to read besides its rows and counts.
    private var runHasMessages = false
    /// An error since then that is not of a run, such as of a schema that could not be set.
    private var problem: String?
    /// How the last run ended, and what the line under the grid said of it
    /// then, for the card under the tab. Set only where a run ends: the line
    /// changes again when another of its results is picked. Nil once the
    /// tab runs somewhere else, where nothing has run yet.
    private var lastRun: (text: String, outcome: TabCard.Run)?
    /// The SQL whose results are shown, for an export to run again.
    private var shownSQL: String?
    /// The schema unqualified names landed in when it ran, if known.
    private var shownSchema: String?
    /// Where it ran, which the bar may since have left.
    private var shownTarget: QueryTarget?
    private var exportSheet: NSWindow?
    /// Whether the rows of a result can be changed, and what was changed in them.
    private enum RowState {
        case editable(RowEdits)
        /// Why not, to go after `Read-only: `.
        case readOnly(String)
    }
    /// For each result that was asked about, by its place in `results`.
    private var rowStates: [Int: RowState] = [:]
    /// What the connection the results came from was made with.
    private var rowsKey: String?
    /// The result whose rows the grid shows: the picker may be on another already.
    private var shownIndex = -1
    private var rowSheet: DialogSheet?
    /// What the sheet shows. Tests answer it.
    private(set) var rowReview: RowSaveReview?
    /// Rows shown when a query ends in no LIMIT, and at most, from the settings.
    private var rowLimit = Appearance.defaultDatabaseRowLimit
    private var maxRows = Appearance.defaultDatabaseMaxRows
    /// The row cap the shown results ran with.
    private var shownCap = RowCap(count: Appearance.defaultDatabaseRowLimit, reason: .query)

    /// The saved query it is, or nil for a tab never saved.
    private(set) var file: SavedQuery? { didSet { knownEdited = nil } }
    /// The file from elsewhere on the disk that it has open instead, if any.
    private(set) var openedFile: SQLFile? { didSet { knownEdited = nil } }
    private var hasFile: Bool { file != nil || openedFile != nil }
    /// What a file must not be larger than to be opened, from the settings.
    private var maxFileMegabytes = Appearance.defaultDatabaseMaxFileMegabytes
    /// The view whose query it holds, made or still to be made, or nil for
    /// a tab of any other query.
    private(set) var viewTab: ViewTab?
    private var viewSheet: DialogSheet?
    /// Run or Explain in a view's tab: its query, and whether it is only explained. The rows and the plan have a tab of their own.
    var onRunView: ((_ query: String, _ explains: Bool) -> Void)?
    /// In a view's tab: the one its query last ran in.
    weak var viewRunTab: QueryPane?
    /// In that tab: what was put there to run.
    private var viewRun: ViewRun?
    /// In a view's tab: what saving would change, under the editor. A new view has nothing to compare with.
    private var viewChanges: NSHostingView<DefinitionChanges>?
    private var appearance = Appearance()

    /// The text there is nothing to save of: what the file has, or what the
    /// app put in a new tab. Nil when the file is gone or the text is all the
    /// user's.
    private var unedited: String? { didSet { knownEdited = nil } }
    /// The state the title was last told with.
    private var wasEdited = false

    /// Closing the tab would lose text: it differs from its file's, or was
    /// typed into a tab never saved.
    var isEdited: Bool {
        if let knownEdited, knownEdited.version == editor.version { return knownEdited.isEdited }
        let isEdited = findWhetherEdited()
        knownEdited = (editor.version, isEdited)
        return isEdited
    }
    /// The answer for one version of the text. It is asked for all the time,
    /// by every title and every save of the state, and a text can be long.
    private var knownEdited: (version: Int, isEdited: Bool)?

    private func findWhetherEdited() -> Bool {
        if !hasFile, editor.string.allSatisfy(\.isWhitespace) { return false }
        guard let unedited, let storage = editor.textStorage, storage.length == unedited.utf16.count else { return true }
        return !storage.mutableString.isEqual(to: unedited)
    }

    /// The text as the state saves it: the same string until it changes, as
    /// comparing one with itself takes no time however long it is.
    private var textToSave: String {
        if let savedText, savedText.version == editor.version { return savedText.text }
        var text = editor.string
        text.makeContiguousUTF8()
        savedText = (editor.version, text)
        return text
    }
    private var savedText: (version: Int, text: String)?

    /// What the tab runs on, its title until it has a file.
    private var source = "Query"
    /// The file's name, with a dot before it while there are changes to save.
    var title: String { (viewTab?.title ?? file?.name ?? openedFile?.name).map { (isEdited ? "• " : "") + $0 } ?? source }
    var onTitleChange: (() -> Void)?
    var onDirectoryChange: (() -> Void)?
    /// What the window's status bar says of the tab is something else now.
    var onStatusChange: (() -> Void)?
    var onClose: (() -> Void)?
    /// A run or a plan on a saved connection reached the database: the connection's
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
    private let explainButton = NSButton()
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
    private let sql = SQLEditing()
    private var editor: CodeTextView { sql.editor }
    /// Only in a view's tab: the start of the statement its text is the rest of.
    private let viewStatement = StatementHead()
    private let editorScroll = NSScrollView()
    let grid = ResultGrid()
    /// In the grid's place after Explain, until the next run.
    let planPane = PlanPane()
    /// The same for what the server said, when a result is only that.
    let messages = MessageText()
    /// A plan is being made: Cancel stops its task, not the tab's session.
    private var isPlanning = false
    /// Works out the advice on the plan that shows.
    private(set) var advising: Task<Void, Never>?
    /// What the advice's own connection is to, as the tab may have moved since.
    private var advisedPlace: (connection: String?, database: String?)?
    /// Another number each time the advice being worked out is no longer wanted.
    private var adviceRound = 0
    private var resultsTable: StackedView?
    let resultPicker = NSPopUpButton()
    let footer = StatusText()
    /// What a run is waiting on, `Connecting…` or `Running…`, and since when.
    private var waiting: (label: String, since: ContinuousClock.Instant)? {
        didSet {
            if oldValue == nil { waitStart = .now }
            onStatusChange?()
        }
    }
    /// Since when the tab has waited, on one thing after another.
    private var waitStart = ContinuousClock.now
    /// A shorter wait is not shown in the status bar, and while a script is read leaves the line under the grid as it is.
    private static let quietWait = Duration.milliseconds(200)
    /// What the line under the grid says.
    private var line: (parts: [QueryText.Part], leadsToMessages: Bool) = ([], false)
    /// Shows the rows of a run or its messages, when it has both.
    let viewSwitch = NSSegmentedControl(labels: ["Results", "Messages"], trackingMode: .selectOne, target: nil, action: nil)
    private let exportButton = ToolbarButton(icon: .export, help: "Export Results…")
    private let addRowButton = ToolbarButton(icon: .add, help: "Add a row")
    private let deleteRowButton = ToolbarButton(icon: .delete, help: "Delete the selected rows, or keep them (⌘⌫)")
    private let discardRowsButton = ToolbarButton(icon: .reset, help: "Discard all changes to these rows")
    private let saveRowsButton = ToolbarButton(icon: .save, help: "Review and save the changes to these rows (⌘S)")
    private var rowButtons: [ToolbarButton] { [addRowButton, deleteRowButton, discardRowsButton, saveRowsButton] }
    /// Why the rows are read-only, or how many are changed.
    let rowNote = NSTextField(labelWithString: "")
    private var toolbar: ToolbarStrip?
    private let split = NSSplitView()
    private var hasPlacedDivider = false
    private var bar: RowView?
    private var bottomRow: RowView?
    private var barStrip: ToolbarStrip?
    private var footerStrip: ToolbarStrip?
    private var resultsStack: StackedView?

    var view: NSView { padded }
    var keyView: NSView { editor }
    var showsFocus: Bool {
        get { padded.showsFocus }
        set { padded.showsFocus = newValue }
    }
    var currentDirectory: String? { nil }
    /// What the card under its tab says: where it runs, and what it waits
    /// on or what its last run came to.
    var card: TabCard {
        let saved = savedConnectionID.flatMap { connections?.saved.connection($0) }
        let place = [saved?.name ?? (usesURL ? source : nil), knownDatabase].compactMap { $0 }.joined(separator: " · ")
        return .query(
            title: title, kind: viewTab == nil ? "Query" : "View", place: place,
            waiting: waiting.map { ($0.label, ContinuousClock.now - $0.since) }, lastRun: lastRun)
    }
    /// Where it is connected, for the window's status bar.
    var status: QueryStatus {
        guard let connection else { return QueryStatus(place: whyNotConnected) }
        let place = connection.place.map {
            [sessionDatabase, $0.login, $0.product].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        }
        // An open transaction has a mark of its own there.
        let note = isInTransaction ? nil : keptOpen.map { "\($0), kept open" }
        return QueryStatus(
            place: [place ?? connection.summary, note].compactMap { $0 }.joined(separator: " · "), isConnected: true,
            isInTransaction: isInTransaction)
    }
    /// Whether it waits on a server, which the status bar counts the seconds of.
    var isWaiting: Bool { waiting != nil }
    /// How long until `runSummary` has something else to show; nil when it waits on nothing.
    var untilNextSummary: TimeInterval? {
        guard let waiting else { return nil }
        let now = ContinuousClock.now
        let quiet = Self.quietWait - (now - waitStart)
        if quiet > .zero { return quiet / .seconds(1) }
        return CommandStatus.untilNextSecond(after: (now - waiting.since) / .seconds(1))
    }
    /// What it waits on, and for how long from the first second on. Sooner than a terminal's command, and not later when
    /// what it waits on changes.
    var runSummary: CommandStatus.Summary? {
        guard let waiting else { return nil }
        let now = ContinuousClock.now
        return Self.summary(of: waiting.label, after: now - waiting.since, waited: now - waitStart)
    }
    /// `elapsed` is how long it has waited on this, `waited` how long in all.
    static func summary(of label: String, after elapsed: Duration, waited: Duration) -> CommandStatus.Summary? {
        guard waited >= quietWait else { return nil }
        let seconds = TimeInterval(elapsed.components.seconds)
        let label = label.trimmingCharacters(in: CharacterSet(charactersIn: "…"))
        guard seconds >= 1 else { return .init(kind: .running, text: label) }
        return .init(kind: .running, text: "\(label) · \(CommandStatus.duration(seconds))")
    }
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

    private static func settings(for file: SQLFile) -> [String: String] {
        var settings = ["openedPath": file.url.path, "openedEncoding": file.encoding.rawValue]
        settings["openedDigest"] = file.digest
        return settings
    }

    private static func openedFile(in settings: [String: String]) -> SQLFile? {
        guard let path = settings["openedPath"] else { return nil }
        // Without being told what it is, `URL` looks at the disk, which may not answer.
        return SQLFile(
            url: URL(fileURLWithPath: path, isDirectory: false), encoding: settings["openedEncoding"].flatMap(SQLFile.Encoding.init) ?? .utf8,
            digest: settings["openedDigest"])
    }

    var savedSettings: [String: String]? {
        var settings = connectionToSave
        settings["text"] = textToSave
        if let file { settings.merge(Self.settings(for: file)) { $1 } }
        if let openedFile { settings.merge(Self.settings(for: openedFile)) { $1 } }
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
    var settingsForAnotherTab: [String: String]? { hasPlace ? settings(forAnotherTabAt: target) : nil }

    /// The same for where the plan that shows was made, as the tab may have moved since.
    private(set) var settingsOfPlan: [String: String]?

    private func settings(forAnotherTabAt target: QueryTarget) -> [String: String] {
        var settings = ["driver": driverID]
        settings["connection"] = target.connection
        settings["url"] = target.url
        settings["database"] = target.database
        settings["schema"] = target.schema
        return settings
    }

    /// A tab from saved settings, or a blank one from none. With a
    /// `connection` it runs on that saved connection, which `connections`
    /// has; its driver is the saved connection's. `checksPlace` is for
    /// settings from an earlier time: their database or schema may be gone.
    init(
        settings: [String: String], appearance: Appearance, connections: ConnectionStore? = nil, checksPlace: Bool = false
    ) {
        savedConnectionID = settings["connection"]
        usesURL = savedConnectionID == nil && settings["url"]?.isEmpty == false
        database = settings["database"]
        schema = settings["schema"]
        self.connections = connections
        defer { if savedConnectionID != nil { connections?.register(self) } }
        let saved = savedConnectionID.flatMap { connections?.saved.connection($0) }
        driverID = saved?.driver ?? settings["driver"] ?? Drivers.standard
        driver = (connections?.registry ?? Drivers.registry).driver(driverID)
        if driver?.capabilities.canSetSchema == false { schema = nil }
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
        } else if let opened = Self.openedFile(in: settings) {
            openedFile = opened
            // Until the file is read, what it had when the tab was saved.
            if isUnedited { unedited = editor.string }
        } else if isUnedited {
            unedited = editor.string
        }
        if let (tab, text) = ViewTab.read(settings) { (viewTab, unedited) = (tab, text) }
        if let openedFile { readAgain(openedFile, isUnedited: isUnedited, megabytes: appearance.databaseMaxFileMegabytes) }
        knownEdited = nil
        wasEdited = isEdited
        if viewTab != nil { arrangeForView() }
        showViewBar()
        editor.onEdit = { [weak self] in
            self?.editedStateMayHaveChanged()
            self?.messages.forgetPlaces()
            self?.readNamesToType()
        }
        followConnectionLine()
        sql.dialect = driver?.dialect
        // A view's tab stays where the view is: there is nothing to choose.
        looksForPlace = checksPlace && savedConnectionID != nil && viewTab?.name == nil && (database ?? schema) != nil
        apply(appearance)
        if let driver {
            sayHint(driver)
        } else {
            whyNotConnected = "Unavailable"
            say("This tab was made for “\(driverID)”, which this build of TTYrant has no driver for.")
        }
    }

    /// What to do first in a tab that has run nothing.
    private func sayHint(_ driver: any DatabaseDriver) {
        guard hasPlace else { return say(Self.choosing) }
        if viewTab != nil {
            return say("Write only the view's query. ⌘↩ runs it in a query tab, and changes no view. ⌘S saves the view.")
        }
        say("⌘↩ runs the selection, or the statement at the cursor. ⌘. cancels. \(driver.name) results stop at \(rowLimit.formatted()) rows unless the query \(driver.dialect.limitsWithTop ? "has a TOP" : "ends in a LIMIT").")
    }

    private static let choosing = "Choose a connection above to run queries on."
    /// Whether there is anywhere to run.
    private var hasPlace: Bool { savedConnectionID != nil || usesURL }

    // MARK: Pane

    func viewDidAttach() {
        // Before the guard: at launch the view has no height yet.
        checkPlace()
        placeDivider()
    }

    private func placeDivider() {
        guard !hasPlacedDivider, split.subviews.count > 1, split.bounds.height > 0 else { return }
        hasPlacedDivider = true
        // A definition has more of the height than its changes, as a function's.
        split.setPosition((split.bounds.height * (viewTab == nil ? 0.4 : 0.62)).rounded(), ofDividerAt: 0)
    }

    func apply(_ appearance: Appearance) {
        self.appearance = appearance
        if !appearance.databaseAdvisesOnPlans { stopAdvising() }
        rowLimit = appearance.databaseRowLimit
        maxRows = appearance.databaseMaxRows
        maxFileMegabytes = appearance.databaseMaxFileMegabytes
        showsSystemSchemas = appearance.connectionsShowSystemSchemas
        for picker in pickers { picker.font = appearance.appFont }
        let assistance = EditorAssistance(appearance)
        if sql.assistance != assistance { sql.assistance = assistance }
        let text = NSColor(hex: appearance.textHex) ?? .textColor
        let background = appearance.backgroundColor
        padded.edgeColor = background
        editor.apply(appearance)
        viewStatement.apply(font: appearance.font, text: text, background: editor.backgroundColor)
        grid.apply(font: GridCell.evenDigits(appearance.appFont), text: text, background: background)
        planPane.apply(font: GridCell.evenDigits(appearance.appFont), text: text, background: background, fill: grid.borderFill)
        messages.apply(font: appearance.appFont, text: text, background: background)
        toolbar?.fill = grid.borderFill
        // The theme's text and font, not the system accent.
        for button in rowButtons + [exportButton] { button.style(text: text) }
        rowNote.font = appearance.appFont
        rowNote.textColor = text.withAlphaComponent(0.7)
        footer.apply(font: appearance.appFont, text: text.withAlphaComponent(0.7))
        connectionField.font = appearance.font
        showTarget()
        showViewChanges()
    }

    func terminate() {
        if isReading { stopReading(isClosing: true) }
        running?.cancel()
        readingView?.cancel()
        readingNames?.task.cancel()
        checkingPlace?.cancel()
        connection?.cancel()
        dropConnection()
        stopAdvising()
    }

    /// Closes the connection, if there is one, and tells the store. What is
    /// returned ends once it is closed.
    @discardableResult
    private func dropConnection() -> Task<Void, Never>? {
        idleClose?.cancel()
        idleClose = nil
        if let database = reportedDatabase, let savedConnectionID {
            connections?.sessionClosed(savedConnectionID, database: database)
        }
        reportedDatabase = nil
        // Closing rolls it back.
        uncommitted = CatalogChanges()
        isInTransaction = false
        keptOpen = nil
        whyNotConnected = "Not connected"
        guard let old = connection else { return nil }
        connection = nil
        connectedTo = nil
        return Task { await old.close() }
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
                keptOpen = reason
                scheduleIdleClose()
                return
            }
            guard !Task.isCancelled, running == nil, self.connection != nil else { return }
            dropConnection()
            whyNotConnected = "Disconnected after \(Self.describe(timeout)) unused; the next run connects again"
        }
    }

    static func describe(_ duration: Duration) -> String {
        let minutes = Int(duration.components.seconds / 60)
        return minutes == 1 ? "a minute" : minutes > 0 ? "\(minutes) minutes" : "\(duration.components.seconds) seconds"
    }

    func releaseOwner() {
        onTitleChange = nil
        onDirectoryChange = nil
        onStatusChange = nil
        onClose = nil
    }

    // MARK: Running

    @objc private func runOrCancel() {
        if running != nil { cancel() } else { run() }
    }

    /// Runs the selection, or the statement at the cursor when there is none.
    func run() { run(all: false) }

    /// Runs the whole text, whatever is selected in it.
    func runAll() { run(all: true) }

    private func run(all: Bool) {
        guard running == nil else { return NSSound.beep() }
        guard hasPlace else {
            say(Self.choosing)
            return NSSound.beep()
        }
        if viewTab != nil { return runView(explains: false) }
        // The tab itself follows the line once it connects, as its session may have something to lose.
        guard let driver = lineDriver() else { return }
        read(all: all, on: driver, unclear: "Nothing ran") { await $0.run($1, on: driver) }
    }

    /// Hands the view's query on, as it is in the editor, to be run in a tab of its own.
    private func runView(explains: Bool) {
        guard let driver, readingView == nil else { return NSSound.beep() }
        do {
            let query = try QueryText.viewQuery(editor.string, dialect: driver.dialect)
            sayHint(driver)
            onRunView?(query, explains)
        } catch {
            refuse(ConnectionStore.describe(error))
            NSSound.beep()
        }
    }

    /// What a view's tab gave this one to run, and where.
    private struct ViewRun {
        let text: String
        let target: QueryTarget
        let schema: String?
    }

    /// Whether a view's query can run here again: nothing of the user's is in the way, and it is still where the view's tab is.
    func canRunAgain(for view: QueryPane) -> Bool {
        guard let viewRun else { return false }
        return !isBusy && file == nil && tablesWithUnsavedRows.isEmpty && editor.string == viewRun.text && viewRun.target == view.target
            && target == viewRun.target
    }

    /// Runs a view's query, or explains it. The text is the app's until it is edited.
    func run(_ query: String, of view: QueryPane, explains: Bool) {
        unedited = query
        editor.rewrite(as: query)
        editedStateMayHaveChanged()
        viewRun = ViewRun(text: query, target: view.target, schema: view.viewTab?.schema)
        if explains { explainStatement(all: true) } else { runAll() }
    }

    /// Finds what to send in the text as it is now, and goes on with it. The tab is busy from here on.
    private func read(
        all: Bool, on driver: any DatabaseDriver, unclear: String,
        then goOn: @escaping @MainActor (QueryPane, QueryReading.Chosen) async -> Void
    ) {
        // Here and not once the text is read: from a task, the dialog would hold up all else on the main queue, and it
        // would come while the user types. The grid is held meanwhile, so there are no later changes to ask about.
        guard mayDiscardRows() else { return }
        let reading = QueryReading(
            text: textToSave, version: editor.version, selection: editor.selectedRange(), isAll: all, dialect: driver.dialect,
            rowLimit: rowLimit, maxRows: maxRows)
        let before = line
        idleClose?.cancel()
        isReading = true
        stoppedLook = checkingPlace != nil
        makeWayForRun()
        running = Task { [weak self] in
            let found = await reading.find()
            // Canceled, the tab is free already, and may be at another run.
            guard !Task.isCancelled, let self else { return }
            guard let chosen = take(found, of: reading, unclear: unclear, lineBefore: before) else { return endReading() }
            isReading = false
            await goOn(self, chosen)
        }
        let start = ContinuousClock.now
        waiting = ("Reading the script…", start)
        showRunning(true)
        // Not emptied at once: there may be nothing to run, and the line would flash.
        Task { [weak self] in
            try? await Task.sleep(until: start + Self.quietWait, clock: .continuous)
            guard let self, waiting?.since == start else { return }
            say("")
        }
    }

    /// What was found, once it may run. Nil, with the line as it was or with why not, when it may not.
    private func take(
        _ found: QueryReading.Found, of reading: QueryReading, unclear: String,
        lineBefore: (parts: [QueryText.Part], leadsToMessages: Bool)
    ) -> QueryReading.Chosen? {
        func stop(_ why: String? = nil) -> QueryReading.Chosen? {
            waiting = nil
            if let why { refuse(why) } else { show(lineBefore.parts, leadsToMessages: lineBefore.leadsToMessages) }
            NSSound.beep()
            return nil
        }
        switch found {
        case .nothing: return stop()
        case .unclear: return stop("\(unclear): where the routine at or above the cursor ends is not clear. Select the statement.")
        case .partOfBatch: return stop("\(unclear). Please highlight the query to run.")
        case .chosen(let chosen):
            clearMessages()
            if let flashed = chosen.flashed, editor.version == reading.version { editor.flash(flashed) }
            ranVersion = reading.version
            return chosen
        }
    }

    /// At once: what is still being read is dropped when it comes.
    private func stopReading(isClosing: Bool = false) {
        running?.cancel()
        endReading(isClosing: isClosing)
        say("Canceled.")
    }

    /// Nothing is sent after all. What was put off meanwhile is done now, unless the connection is to close.
    private func endReading(isClosing: Bool = false) {
        isReading = false
        endRowTask()
        guard !isClosing else { return }
        // Another result may have been picked. With `askFirst`, it is asked about once the user goes to change it.
        if grid.askFirst == nil { askAboutPicked() }
        guard stoppedLook else { return }
        lookedWith = nil
        checkPlace()
    }

    // MARK: Explaining

    /// Whether the tab's database makes plans, as far as its driver says.
    var canExplain: Bool { lineDriver()?.capabilities.planning != nil }

    /// Shows how the server would run the selection, or the statement at the
    /// cursor when there is none, without running it.
    @objc func explain() { explainStatement(all: false) }

    private func explainStatement(all: Bool) {
        guard running == nil else { return NSSound.beep() }
        guard hasPlace else {
            say(Self.choosing)
            return NSSound.beep()
        }
        if viewTab != nil { return runView(explains: true) }
        // The tab itself follows the line once it connects, as its session may have something to lose.
        guard let driver = lineDriver() else { return }
        read(all: all, on: driver, unclear: "Nothing to explain") { await $0.explain($1.sql, after: $1.before, on: driver) }
    }

    /// Connects the tab as a run does. The plan is made on a connection of
    /// its own that can change nothing, as the store's `look` does: the tab's
    /// session is left as it is for the next run, and is not seen.
    private func explain(_ sql: String, after before: String, on driver: any DatabaseDriver) async {
        idleClose?.cancel()
        var mayBeGone = false
        defer {
            running = nil
            isPlanning = false
            showRunning(false)
            scheduleIdleClose()
            if mayBeGone { checkPlace() }
        }
        let connection: any DatabaseConnection
        do {
            connection = try await connected(driver)
        } catch {
            mayBeGone = showNotConnected(error, sql: sql, after: before)
            return
        }
        // As after a run, the Connections panel opens on where the tab is. Not when it was turned off there meanwhile.
        defer {
            if self.connection != nil, let savedConnectionID { onRan?(savedConnectionID, reportedDatabase ?? nil, [], sessionSchema) }
        }
        // Only from here on: until then, Cancel stops the connecting.
        isPlanning = true
        wait(for: "Planning…")
        let target = target, place = settings(forAnotherTabAt: target)
        // Every schema the session looks in, not only the first, unless the
        // tab was pointed at another schema since. Not asked for long: a
        // session that is gone does not answer.
        var schemas = target.schema.map { [$0] } ?? []
        if driver.hasSchemas, let path = await answer(within: .seconds(2), { await connection.schemaPath() }) ?? nil,
            target.schema == nil || target.schema == sessionSchema {
            schemas = path
        }
        if !driver.capabilities.canSetSchema { schemas = [] }
        do {
            await checkHasEnded()
            try Task.checkCancellation()
            let opened = try await driver.open(try await connectionSettings(driver, target))
            let plan: QueryPlan
            do {
                try await opened.restrict(to: ReadLimits())
                if driver.hasSchemas, !schemas.isEmpty { try await opened.setSchemas(schemas) }
                plan = try await opened.plan(sql, values: [])
                try Task.checkCancellation()
            } catch {
                await opened.close()
                throw error
            }
            waiting = nil
            show(plan)
            settingsOfPlan = place
            advisedPlace = (target.connection, opened.database)
            // Apart from the plan, which shows at once and stays if this is stopped.
            advising = Task { [weak self, adviceRound, isWanted = appearance.databaseAdvisesOnPlans] in
                let advice = isWanted ? await opened.advice(on: plan) : [:]
                await opened.close()
                guard let self, self.adviceRound == adviceRound else { return }
                planPane.add(advice)
            }
            // Asked after, and not for long: a session that is gone does not answer.
            if let unseen = await reasonToStayOpen(within: .seconds(2)), !Task.isCancelled {
                note(plan, unseen: unseen)
            }
        } catch {
            waiting = nil
            showPlan(nil)
            if Task.isCancelled || error is CancellationError || (error as? DatabaseError)?.kind == .canceled { return say("Canceled.") }
            guard let error = error as? DatabaseError else { return showProblem(error) }
            show([], error: error, sql: sql, after: before, elapsed: .zero)
            mark(error, in: sql, after: before)
            // What the tab's session has and the plan's connection lacks may be why.
            if let unseen = await reasonToStayOpen(within: .seconds(2)), !Task.isCancelled {
                show([], error: error, sql: sql, after: before, note: PlanText.unseenNote(unseen), elapsed: .zero)
            }
        }
    }

    /// Why the tab's session is not as good as a new one, or nil when it is,
    /// there is none, or it does not answer in time.
    private func reasonToStayOpen(within limit: Duration) async -> String? {
        guard let connection else { return nil }
        return await answer(within: limit) { await connection.reasonToStayOpen() } ?? nil
    }

    /// What a session says, or nil when it does not say in time.
    private func answer<T: Sendable>(within limit: Duration, _ ask: @escaping @Sendable () async -> T) async -> T? {
        let answers = AsyncStream<T> { answers in
            Task {
                answers.yield(await ask())
                answers.finish()
            }
            Task {
                try? await Task.sleep(for: limit)
                answers.finish()
            }
        }
        var last: T?
        for await answer in answers { last = answer }
        return last
    }

    private func show(_ plan: QueryPlan) {
        results = []
        rowStates = [:]
        showPlan(plan)
        note(plan, unseen: nil)
        showPickedRows()
    }

    /// Says what a plan is not, and has the rest of it with the messages.
    private func note(_ plan: QueryPlan, unseen: String?) {
        showMessages(RunMessages(note: unseen.map(PlanText.unseenNote)), areAny: unseen != nil)
        runLine = PlanText.footer(plan, unseen: unseen)
        placeResults()
        sayResults()
    }

    /// Puts a plan in the grid's place, or the results back for nil.
    private func showPlan(_ plan: QueryPlan?) {
        stopAdvising()
        planPane.show(plan)
        settingsOfPlan = nil
        hasPlan = plan != nil
        placeResults()
    }

    /// Leaves the plan that shows without advice. What is returned ends once the advice's connection is closed.
    /// Not canceled here: the driver asks the server to stop on the thread that cancels, and a link that is gone holds
    /// that up for seconds. Nothing else runs on that connection that a late stop could reach.
    @discardableResult
    private func stopAdvising() -> Task<Void, Never>? {
        guard let advising else { return nil }
        self.advising = nil
        advisedPlace = nil
        adviceRound += 1
        Task.detached { advising.cancel() }
        return advising
    }

    private var hasMessages: Bool { runHasMessages || problem != nil }

    /// Whether there are messages and rows or a plan, so that there is something to switch to.
    private var hasBoth: Bool { hasMessages && (hasPlan || results.contains { !$0.columns.isEmpty }) }

    /// Puts the last run's messages there, and picks its rows or its plan, or the messages when it has neither.
    private func showMessages(_ messages: RunMessages, areAny: Bool) {
        said = results.flatMap(\.messages)
        problem = nil
        runHasMessages = areAny
        runMessages = areAny ? messages : RunMessages()
        self.messages.show(runMessages, hasPlaces: editor.version == ranVersion)
        viewSwitch.selectedSegment = !hasMessages || hasBoth ? 0 : 1
    }

    /// Shows an error that is not of a run, in full, after the messages there are. The rows stay where they are.
    private func showProblem(_ text: String) {
        waiting = nil
        problem = text
        messages.show(runMessages.adding(problem: text), hasPlaces: messages.hasPlaces)
        viewSwitch.selectedSegment = 1
        placeResults()
        messages.scrollToEnd()
        show([.init(kind: .error, text: text)], leadsToMessages: false)
    }

    private func showProblem(_ error: any Error) {
        if error is CancellationError || (error as? DatabaseError)?.kind == .canceled {
            waiting = nil
            return say("Canceled.")
        }
        showProblem((error as? DatabaseError).map { QueryText.describe($0, in: "") } ?? String(describing: error))
    }

    /// Takes it away again, once what failed has worked.
    private func clearProblem() {
        guard problem != nil else { return }
        problem = nil
        messages.show(runMessages, hasPlaces: messages.hasPlaces)
        viewSwitch.selectedSegment = !hasMessages || hasBoth ? 0 : 1
        placeResults()
    }

    /// Takes all that the last run said away, as it says nothing about the one that starts. Its rows or plan stay until
    /// there are new ones.
    private func clearMessages() {
        editor.setProblems([], from: Self.running)
        (said, runLine, problem) = ([], nil, nil)
        (runHasMessages, runMessages) = (false, RunMessages())
        messages.show(runMessages, hasPlaces: false)
        // With no rows or plan to go back to, an empty grid would only flash before the new messages.
        if hasPlan || results.contains(where: { !$0.columns.isEmpty }) { viewSwitch.selectedSegment = 0 }
        placeResults()
    }

    /// Goes to the place of an error among the messages, and marks it.
    private func open(_ line: RunMessages.Line) {
        guard let place = line.place, messages.hasPlaces, NSMaxRange(place) <= editor.string.utf16.count else { return }
        let mark = QueryText.errorMark(place, in: editor.string)
        editor.setProblems([CodeProblem(range: mark, message: line.text, version: editor.version)], from: Self.running)
        // The cursor only: with a selection, the next Command-Return would run just that.
        editor.setSelectedRange(NSRange(location: place.location, length: 0))
        editor.scrollRangeToVisible(mark)
        editor.window?.makeFirstResponder(editor)
    }

    private func openMessages() {
        viewSwitch.selectedSegment = 1
        viewSwitched()
    }

    @objc private func viewSwitched() {
        placeResults()
        // While something runs, the line is about that.
        if waiting == nil { sayResults() }
    }

    /// The rows or the plan, or the messages, as the switch says.
    private func placeResults() {
        placeGrid(beside: viewSwitch.selectedSegment == 1 ? messages.scrollView : hasPlan ? planPane : nil)
    }

    /// One at a time is shown: the grid with its buttons, or `other` in its place.
    private func placeGrid(beside other: NSView?) {
        planPane.isHidden = other !== planPane
        messages.scrollView.isHidden = other !== messages.scrollView
        grid.scrollView.isHidden = other != nil
        viewSwitch.isHidden = !hasBoth
        exportButton.isHidden = other != nil
        showRowBar()
        toolbar?.isHidden = other != nil && viewSwitch.isHidden
        toolbar?.needsLayout = true
        resultPicker.isHidden = results.count < 2 || other != nil
        resultsTable?.needsLayout = true
        relayoutBottom()
    }

    /// Says why the tab could not connect to run or explain something. Returns
    /// whether its database or schema may be gone, to look once it is free.
    /// After a cancel nothing was sent, and the rows or the plan there stay.
    private func showNotConnected(_ error: any Error, sql: String, after before: String) -> Bool {
        if error is CancellationError || (error as? DatabaseError)?.kind == .canceled {
            waiting = nil
            say("Canceled.")
            return false
        }
        show(error, sql: sql, after: before)
        guard let error = error as? DatabaseError, !Task.isCancelled, error.refusesOnlyDatabase || error.kind == .query else { return false }
        // It signed in, so looking again does no harm.
        lookedWith = nil
        return true
    }

    private func run(_ chosen: QueryReading.Chosen, on driver: any DatabaseDriver) async {
        let (sql, before) = (chosen.sql, chosen.before)
        idleClose?.cancel()
        keptOpen = nil
        var mayBeGone = false
        defer {
            running = nil
            querying = false
            showRunning(false)
            scheduleIdleClose()
            if mayBeGone { checkPlace() }
        }
        let connection: any DatabaseConnection
        do {
            connection = try await connected(driver)
        } catch {
            noteFailedRun(error, sql: sql, after: before)
            mayBeGone = showNotConnected(error, sql: sql, after: before)
            return
        }
        guard !Task.isCancelled else { return }
        querying = true
        wait(for: "Running…")
        let clock = ContinuousClock()
        let start = clock.now
        shownCap = chosen.cap
        var isDone = false
        // Some of a script may have run before the statement that failed.
        var mayHaveChanged = false
        let traces = QueryTraces.read(
            sql, database: driver.databaseField == nil ? ConnectionStore.onlyDatabase : sessionDatabase, driver: driver)
        do {
            let results = try await connection.run(sql, rowLimit: chosen.cap.count)
            isDone = true
            mayHaveChanged = true
            shownSQL = sql
            show(results, sql: sql, after: before, elapsed: clock.now - start)
        } catch {
            elapsed = clock.now - start
            shownSQL = sql
            mayHaveChanged = (error as? DatabaseError)?.resultsBefore.isEmpty == false
            noteFailedRun(error, sql: sql, after: before)
            show(error, sql: sql, after: before)
        }
        // Before anything else, as it looks at what the session is set to.
        if self.connection != nil, !Task.isCancelled { await seeWhetherEditable(connection) }
        let isOpen = await connection.isInTransaction()
        // It may have been closed meanwhile, from the Connections panel.
        isInTransaction = isOpen && self.connection != nil
        let schema = await connection.currentSchema()
        shownSchema = schema
        follow(database: await connection.currentDatabase(), schema: schema, driver)
        shownTarget = target
        rowsKey = connectedTo
        let read = await traces.value
        // A session that is gone took what it had not committed with it.
        if mayHaveChanged, self.connection != nil {
            uncommitted.merge(read.changes)
        } else if mayHaveChanged, let savedConnectionID {
            // What was committed is there, and to read once too often does no harm.
            connections?.reread(savedConnectionID, read.changes)
        }
        await tellOfChanges(connection, driver)
        if isDone, self.connection != nil, let key = connectedTo { readNames(driver, key: key) }
        if let savedConnectionID {
            onRan?(savedConnectionID, reportedDatabase ?? nil, read.qualifiers, schema)
        }
        // The results are shown since long before this after a large script: another may have been picked.
        if self.connection != nil, !Task.isCancelled { await seeWhetherEditable(connection) }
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
        guard sql.assistance.usesNames, running == nil, missing != .database, let driver, driver.capabilities.hasCatalog,
            let saved = savedConnectionID.flatMap({ connections?.saved.connection($0) })
        else { return }
        let place = namesTarget
        guard ownNames?.target != place, readFor.map({ $0.target != place || $0.connection != saved }) ?? true else { return }
        switch panelCatalog {
        case .loading, .loaded: return
        case .failed, .unavailable, nil: break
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
        guard driver.capabilities.hasCatalog else { return }
        switch panelCatalog {
        case .loading, .loaded: return
        case .failed, .unavailable, nil: break
        }
        guard sql.assistance.usesNames, readingNames?.key != key else { return }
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
                sql.namesArrived()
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
            // Kept only where another session can be put in it.
            schema = driver.capabilities.canSetSchema ? current : nil
            if !viewSchemaNotice.isEmpty, waiting == nil, lastRun != nil { sayResults() }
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
        guard let schema, driver.hasSchemas, driver.capabilities.canSetSchema else { return opened }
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
        if isReading { return stopReading() }
        // A plan's connection takes a stop only while a statement runs on
        // it; its task takes one at any time.
        if isPlanning { return running?.cancel() ?? () }
        if isConnecting { return stopConnecting() }
        guard querying else { return NSSound.beep() }
        connection?.cancel()
    }

    /// Not over at once: a driver may finish the try it is at.
    private func stopConnecting() {
        running?.cancel()
        wait(for: "Canceling…")
    }

    /// The open connection, or a new one when there is none or the
    /// connection line has changed since. Asks first when the old one has
    /// something to lose; a no is a cancel, and leaves it open.
    private func connected(_ driver: any DatabaseDriver) async throws -> any DatabaseConnection {
        let target = target
        let key = try connectionKey(driver, target)
        if let connection, connectedTo == key { return connection }
        wait(for: "Connecting…")
        isConnecting = true
        defer { isConnecting = false }
        // Not asked for long: a session that is gone does not answer.
        guard await mayLeaveSession(within: .seconds(2)) else { throw CancellationError() }
        try Task.checkCancellation()
        dropConnection()
        use(driver)
        do {
            await checkHasEnded()
            let settings = try await connectionSettings(driver, target)
            // The tab may have been closed while macOS asked for the password.
            try Task.checkCancellation()
            let opened = try await Self.open(driver, settings, schema: schema)
            // For some drivers a query of its own.
            let opensOn = await opened.currentSchema()
            // It may have been let in just as it was canceled. Nothing is waited for from here on.
            if Task.isCancelled {
                await opened.close()
                throw CancellationError()
            }
            sessionDatabase = opened.database
            sessionSchema = opensOn
            connection = opened
            connectedTo = key
            stopPlaceCheck()
            missing = nil
            showTarget()
            if let savedConnectionID {
                reportedDatabase = .some(opened.database)
                connections?.sessionOpened(savedConnectionID, database: opened.database)
            }
            // `user@host:port/database, PostgreSQL 18`: the part before the comma names the tab.
            // A tab on a saved connection keeps that connection's name.
            if savedConnectionID == nil {
                source = opened.summary.split(separator: ",").first.map(String.init) ?? "Query"
                onTitleChange?()
            }
            return opened
        } catch {
            throw Task.isCancelled ? CancellationError() : error
        }
    }

    private func show(_ results: [QueryResult], error: DatabaseError? = nil, sql: String, after before: String, note: String? = nil, elapsed: Duration) {
        waiting = nil
        self.results = results
        rowStates = [:]
        self.elapsed = elapsed
        hasPlan = false
        // An error is there in full, as the line under the grid has only its start. A plain stop has no more to say.
        let isWorthReading = error.map { $0.kind != .canceled || $0.rolledBackBefore } ?? false
        showMessages(
            RunMessages(results, error: error, sql: sql, after: before, note: note),
            areAny: isWorthReading || results.contains { !$0.messages.isEmpty })
        runLine = error.map { QueryText.footer($0, in: sql, after: before, messages: said) }
        // All at once: `addItem(withTitle:)` looks through the ones there are, which takes seconds for a loop's results.
        resultPicker.menu?.items = results.enumerated().map { number, result in
            NSMenuItem(title: "\(number + 1). \(QueryText.count(result))", action: nil, keyEquivalent: "")
        }
        // The last result that has rows, as a script usually ends on what it is for.
        let index = results.lastIndex { !$0.columns.isEmpty } ?? results.count - 1
        if index >= 0 { resultPicker.selectItem(at: index) }
        showPickedRows()
        showPlan(nil)
        sayResults()
        if error == nil { lastRun = (footer.stringValue, .finished) }
    }

    @objc private func resultPicked() {
        grid.commitTyping()
        runLine = nil
        showPickedRows()
        // While something runs, the line is about that.
        if waiting == nil { sayResults() }
        askAboutPicked()
    }

    /// Whether the rows of the picked result can be changed, unless that is known or something runs.
    private func askAboutPicked() {
        guard running == nil, rowStates[pickedIndex] == nil, pickedResult?.columns.isEmpty == false else { return }
        guard let connection, connectedTo == rowsKey else { return setRows(.readOnly(Self.isOld)) }
        idleClose?.cancel()
        running = Task { [weak self] in
            await self?.seeWhetherEditable(connection)
            self?.endRowTask()
        }
        querying = true
        showRunning(true)
    }

    // MARK: Changing rows

    private static let isOld = "run the query again to edit these rows"

    private var pickedIndex: Int { resultPicker.indexOfSelectedItem }

    /// The changes to the rows shown, when they can be changed.
    private var pickedEdits: RowEdits? { if case .editable(let edits)? = rowStates[pickedIndex] { edits } else { nil } }

    /// All that were changed and not saved, those of results not shown too.
    private var unsavedRows: [RowEdits] {
        rowStates.sorted { $0.key < $1.key }.compactMap { if case .editable(let edits) = $1, !edits.isEmpty { edits } else { nil } }
    }

    /// The tables with changed rows that are not saved, each once.
    var tablesWithUnsavedRows: [String] {
        grid.commitTyping()
        return Self.tables(unsavedRows)
    }

    /// Those of them whose changes may be saved after all.
    var tablesMaybeSaved: [String] { Self.tables(unsavedRows.filter { $0.lock != nil }) }

    private static func tables(_ rows: [RowEdits]) -> [String] {
        rows.map(\.table.table.name).reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
    }

    /// Whether Save is for the changed rows, and not for the query's text.
    var savesRows: Bool { grid.hasKeyboard && !tablesWithUnsavedRows.isEmpty }

    var isReviewingRows: Bool { rowSheet != nil }

    /// Whether changed rows may go. True when there are none, or the user says so.
    private func mayDiscardRows() -> Bool {
        grid.commitTyping()
        return unsavedRows.isEmpty || confirm(Self.discarding(unsavedRows), Self.fate(of: unsavedRows), "Discard")
    }

    private static func discarding(_ rows: [RowEdits]) -> String {
        let count = rows.map(\.count).reduce(0, +)
        let names = tables(rows).map { "“\($0)”" }.formatted(.list(type: .and).locale(Locale(identifier: "en_US")))
        return "Discard the changes to \(count == 1 ? "a row" : "\(count.formatted()) rows") of \(names)?"
    }

    private static func fate(of rows: [RowEdits]) -> String { RowEdits.fate(mayBeSaved: rows.contains { $0.lock != nil }) }

    private func setRows(_ state: RowState, of index: Int? = nil) {
        let index = index ?? pickedIndex
        rowStates[index] = state
        guard index == pickedIndex else { return }
        grid.allow(pickedEdits)
        showRowBar()
    }

    /// Asks once a run is over, or only says what the query's text says, where
    /// to ask would take the warnings and counts the user may want of it next.
    private func seeWhetherEditable(_ connection: any DatabaseConnection) async {
        guard driver?.capabilities.editabilityClearsWarnings == true else { return await askWhetherEditable(connection) }
        guard let driver, let result = pickedResult, !result.columns.isEmpty, rowStates[pickedIndex] == nil else { return }
        guard let sql = result.source?.sql else { return setRows(.readOnly("it is not known where these rows are from")) }
        do {
            _ = try EditableQuery.table(in: sql, dialect: driver.dialect)
        } catch let refusal as EditableQuery.Refusal {
            // What is in double quotes goes by the session: only the server can tell.
            if !sql.contains("\"") { return setRows(.readOnly(refusal.reason)) }
        } catch {}
        grid.askFirst = { [weak self] in self?.askNow(then: $0) }
        showRowBar()
    }

    /// The user goes to change a row for the first time: asks, then goes on with it.
    private func askNow(then goOn: @escaping () -> Void) {
        guard running == nil else { return NSSound.beep() }
        guard let connection, connectedTo == rowsKey else {
            setRows(.readOnly(Self.isOld))
            return goOn()
        }
        idleClose?.cancel()
        running = Task { [weak self] in
            await self?.askWhetherEditable(connection)
            self?.endRowTask()
            // Answered, also when it was already: going on is not to ask again.
            self?.grid.askFirst = nil
            self?.showRowBar()
            goOn()
        }
        querying = true
        showRunning(true)
    }

    /// Asks the server whether the rows shown can be changed, and those of
    /// another result when that is picked meanwhile.
    private func askWhetherEditable(_ connection: any DatabaseConnection) async {
        while let result = pickedResult, !result.columns.isEmpty, rowStates[pickedIndex] == nil {
            let index = pickedIndex
            let state: RowState
            do {
                switch try await connection.editability(of: result) {
                case .editable(let table): state = .editable(RowEdits(result, table))
                case .readOnly(let reason): state = .readOnly(reason)
                }
            } catch {
                state = .readOnly(Self.isOld)
            }
            setRows(state, of: index)
        }
    }

    private func endRowTask() {
        running = nil
        querying = false
        showRunning(false)
        scheduleIdleClose()
    }

    /// The tab runs somewhere else from here on.
    private func forgetRows() {
        guard !results.isEmpty else { return }
        for index in results.indices { rowStates[index] = .readOnly(Self.isOld) }
        grid.allow(nil)
        showRowBar()
    }

    private func showRowBar() {
        let isShown = !grid.scrollView.isHidden && pickedResult?.columns.isEmpty == false
        let edits = pickedEdits
        let isAsked = grid.askFirst == nil
        for button in rowButtons { button.isHidden = !isShown || edits == nil && isAsked }
        rowNote.isHidden = !isShown
        let changed = edits?.count ?? 0
        let isFree = running == nil && edits?.lock == nil
        addRowButton.isEnabled = isFree
        deleteRowButton.isEnabled = isFree && !grid.selectedRows.isEmpty
        discardRowsButton.isEnabled = running == nil && changed > 0
        saveRowsButton.isEnabled = isFree && changed > 0
        switch rowStates[pickedIndex] {
        case .readOnly(let reason): rowNote.stringValue = "Read-only: \(reason)"
        case .editable(let edits) where edits.lock != nil: rowNote.stringValue = "Read-only: \(edits.lock ?? "")"
        case .editable where changed > 0:
            rowNote.stringValue = changed == 1 ? "1 unsaved row" : "\(changed.formatted()) unsaved rows"
        case .editable, nil: rowNote.stringValue = ""
        }
        rowNote.toolTip = rowNote.stringValue.isEmpty ? nil : rowNote.stringValue
        toolbar?.needsLayout = true
    }

    @objc func discardRows() {
        grid.commitTyping()
        guard running == nil, let edits = pickedEdits, !edits.isEmpty, let result = pickedResult else { return NSSound.beep() }
        guard confirm(Self.discarding([edits]), Self.fate(of: [edits]), "Discard") else { return }
        // What may be saved already cannot be told from what is not.
        setRows(edits.lock == nil ? .editable(RowEdits(result, edits.table)) : .readOnly(Self.isOld))
    }

    /// Shows the statements that save the changed rows. Nothing is saved
    /// until the user says so there.
    @objc func reviewRows() {
        grid.commitTyping()
        guard running == nil, rowSheet == nil, let window = view.window, window.attachedSheet == nil, let driver,
            let edits = pickedEdits, !edits.isEmpty, edits.lock == nil
        else { return NSSound.beep() }
        guard isWhereRowsAre(driver) else {
            refuse("The tab no longer runs where these rows are from. Go back there to save them.")
            return NSSound.beep()
        }
        let (changes, rows) = edits.changes
        let index = pickedIndex
        idleClose?.cancel()
        running = Task { [weak self] in
            guard let self else { return }
            var made: (script: RowScript, isInTransaction: Bool, place: String)?
            do {
                let connection = try await connected(driver)
                querying = true
                made = (
                    try await connection.script(for: changes, in: edits.table), await connection.isInTransaction(),
                    connection.summary
                )
                waiting = nil
                clearProblem()
                sayResults()
            } catch {
                rowsFailed(error, rows)
                showProblem((error as? RowSaveError)?.error ?? error)
            }
            endRowTask()
            // Not when another result was picked meanwhile: the sheet is about the one shown.
            if let made, !Task.isCancelled, index == pickedIndex { review(made.script, made.isInTransaction, made.place, rows, on: driver, window) }
        }
        showRunning(true)
    }

    private func isWhereRowsAre(_ driver: any DatabaseDriver) -> Bool {
        rowsKey != nil && lineDriver()?.id == driver.id && (try? connectionKey(driver, target)) == rowsKey
    }

    private func review(
        _ script: RowScript, _ isInTransaction: Bool, _ place: String, _ rows: [Int], on driver: any DatabaseDriver, _ window: NSWindow
    ) {
        let review = RowSaveReview(place: place, script: script, isInTransaction: isInTransaction, dialect: driver.dialect)
        review.perform = { [weak self] in
            guard let self else { throw CancellationError() }
            return try await save(script, on: driver)
        }
        review.stop = { [weak self] in self?.running?.cancel() }
        review.onFailed = { [weak self] in self?.rowsFailed($0, rows) }
        review.onSaved = { [weak self] in self?.rowsWereSaved($0, on: driver) }
        review.onClose = { [weak self] in
            self?.rowSheet?.close()
            self?.rowSheet = nil
            self?.rowReview = nil
        }
        rowSheet = DialogSheet.show(RowSaveSheet(model: review), titled: "Save Rows", on: window)
        rowReview = rowSheet == nil ? nil : review
    }

    /// Saves as the tab's own run, so that nothing else runs meanwhile.
    private func save(_ script: RowScript, on driver: any DatabaseDriver) async throws -> SavedRows {
        // The saved connection can be edited in another window meanwhile.
        guard running == nil, isWhereRowsAre(driver) else {
            throw DatabaseError(kind: .query, message: "The tab's connection has changed since the query ran. Run it again.")
        }
        idleClose?.cancel()
        let saving = Task { [weak self] () throws -> SavedRows in
            guard let self else { throw CancellationError() }
            let connection = try await connected(driver)
            querying = true
            return try await connection.save(script)
        }
        running = Task { [weak self] in
            await withTaskCancellationHandler { _ = await saving.result } onCancel: { saving.cancel() }
            self?.waiting = nil
            self?.endRowTask()
        }
        showRunning(true)
        let ending = running
        let result = await saving.result
        await ending?.value
        return try result.get()
    }

    /// Selects the row that could not be saved. The changes stay.
    private func rowsFailed(_ error: any Error, _ rows: [Int]) {
        guard let error = error as? RowSaveError ?? (error as? DatabaseError).map({ RowSaveError($0) }) else { return }
        if let change = error.change, rows.indices.contains(change) { grid.select([rows[change]]) }
        if error.endedTransaction {
            uncommitted = CatalogChanges()
            isInTransaction = false
        }
        if error.mayBeSaved, var edits = pickedEdits {
            // Saved a second time, a new row would be there twice.
            edits.lock = "these changes may be saved already; run the query again"
            setRows(.editable(edits))
        }
        if error.error.kind == .connection {
            dropConnection()
        }
        // Connecting again emptied the line.
        if error.error.kind == .canceled { say("Canceled. Nothing was saved.") } else { sayResults() }
    }

    /// Runs the query again, for the rows as the server has them now.
    private func rowsWereSaved(_ saved: SavedRows, on driver: any DatabaseDriver) {
        let index = pickedIndex
        let count = saved.keys.count
        let keys = saved.keys.compactMap { $0 }
        let done = "Saved \(count == 1 ? "1 row" : "\(count.formatted()) rows")"
        let sql = pickedResult?.source?.sql
        let table = pickedEdits?.table.table
        setRows(.readOnly(Self.isOld))
        guard let sql, let table, let connection, running == nil else { return say(done) }
        idleClose?.cancel()
        running = Task { [weak self] in
            guard let self else { return }
            defer { endRowTask() }
            querying = true
            wait(for: "Running…")
            let wasInTransaction = await connection.isInTransaction()
            do {
                let cap = QueryText.rowCap(for: sql, dialect: driver.dialect, rowLimit: rowLimit, maxRows: maxRows)
                guard let fresh = try await connection.runAgain(sql, rowLimit: cap.count).last(where: { !$0.columns.isEmpty }) else {
                    return say(done)
                }
                let isOpen = await connection.isInTransaction()
                let saved = done + (isOpen ? " in the open transaction" : "")
                // The session may look for the name in another schema than when the query first ran.
                let rows: EditableRows
                switch try await connection.editability(of: fresh) {
                case .editable(let found) where found.table == table: rows = found
                case .editable: return showProblem("\(saved). They were not read again: the query now reads another table.")
                case .readOnly(let reason): return showProblem("\(saved). They were not read again: \(reason).")
                }
                waiting = nil
                results[index] = fresh
                rowStates[index] = .editable(RowEdits(fresh, rows))
                resultPicker.item(at: index)?.title = "\(index + 1). \(QueryText.count(fresh))"
                if results.count == 1 { shownCap = cap }
                // The line of the last run was of the rows before.
                runLine = nil
                showPickedRows()
                await askWhetherEditable(connection)
                guard index == pickedIndex else { return say(done) }
                let found = pickedEdits?.find(keys)
                if let found, !found.rows.isEmpty { grid.select(found.rows) }
                say([
                    saved,
                    found.flatMap { $0.missing == 0 ? nil : "\($0.missing.formatted()) not in this result" }, QueryText.count(fresh),
                ].compactMap { $0 }.joined(separator: " · "))
            } catch {
                let isLost = (error as? DatabaseError)?.kind == .connection
                let isOpen = isLost ? false : await connection.isInTransaction()
                let why = ConnectionStore.describe(error)
                if wasInTransaction, !isOpen {
                    // They were only part of it.
                    uncommitted = CatalogChanges()
                    isInTransaction = false
                    showProblem("The open transaction was rolled back, with the rows just saved in it: \(why)")
                } else {
                    showProblem("\(done)\(isOpen ? " in the open transaction" : ""), but they could not be read again: \(why)")
                }
                if isLost { dropConnection() }
            }
        }
        showRunning(true)
    }

    private var pickedResult: QueryResult? {
        let index = resultPicker.indexOfSelectedItem
        return results.indices.contains(index) ? results[index] : nil
    }

    private func showPickedRows() {
        shownIndex = pickedIndex
        grid.show(pickedResult.flatMap { $0.columns.isEmpty ? nil : $0 }, edits: pickedEdits)
        showRowBar()
    }

    /// Says what the run came to: its error, or the result that is shown.
    private func sayResults() {
        if let runLine { return show(viewSchemaNotice + runLine, leadsToMessages: true) }
        guard let result = pickedResult else {
            return show(viewSchemaNotice + [.init(text: "Nothing came back · \(QueryText.time(elapsed))")], leadsToMessages: false)
        }
        show(viewSchemaNotice + QueryText.footer(result, cap: shownCap, elapsed: elapsed, messages: said), leadsToMessages: true)
    }

    /// Where a view would find other tables than the run of its query did.
    private var viewSchemaNotice: [QueryText.Part] {
        guard let viewRun, editor.string == viewRun.text, let driver,
            let warning = ViewTab.schemaWarning(viewRun.schema, session: sessionSchema, driver)
        else { return [] }
        return [.init(kind: .notice, text: warning)]
    }

    /// What the card says a run that failed came to. Not for a plan, which is no run.
    private func noteFailedRun(_ error: any Error, sql: String, after before: String) {
        let error = Self.databaseError(error)
        lastRun = (QueryText.describe(error, in: sql, after: before), error.kind == .canceled ? .canceled : .failed)
    }

    private static func databaseError(_ error: any Error) -> DatabaseError {
        // Stopping a query is the user's doing, not a failure.
        error as? DatabaseError
            ?? DatabaseError(kind: error is CancellationError ? .canceled : .query, message: String(describing: error))
    }

    private func show(_ error: any Error, sql: String, after before: String) {
        let error = Self.databaseError(error)
        // What ran before the statement that failed still has its results.
        show(error.resultsBefore, error: error, sql: sql, after: before, elapsed: elapsed)
        if error.kind == .connection, connection != nil {
            // Gone or never there: the next run connects afresh.
            dropConnection()
        }
        mark(error, in: sql, after: before)
    }

    /// Marks where in the editor an error is, when the server says.
    private func mark(_ error: DatabaseError, in sql: String, after before: String) {
        // Marked, not selected: a selection would move the cursor, and the
        // next Command-Return would run only what was selected. Not in a
        // text that was edited since it ran: where the error is in that one
        // is not known.
        if let position = error.position, editor.version == ranVersion,
            let range = QueryText.errorRange(position: position, in: sql, offset: before.utf16.count) {
            let mark = QueryText.errorMark(range, in: editor.string, dialect: self.sql.dialect)
            editor.setProblems([CodeProblem(range: mark, message: error.message, version: ranVersion)], from: Self.running)
            editor.scrollRangeToVisible(mark)
        }
    }

    /// Whose problems in the editor are the ones a run came back with.
    private static let running = "run"
    /// The version of the text that last ran.
    private var ranVersion = 0

    /// Takes the mark of the last run's error off the text.
    private func clearErrorMark() {
        editor.setProblems([], from: Self.running)
        clearProblem()
    }

    /// The line under the grid.
    private func say(_ text: String) { show([.init(text: text)], leadsToMessages: false) }

    /// The same in red, for why a key did nothing.
    private func refuse(_ text: String) { show([.init(kind: .error, text: text)], leadsToMessages: false) }

    /// `leadsToMessages` for a line about what they are of: a click on any other would only lose it.
    private func show(_ parts: [QueryText.Part], leadsToMessages: Bool) {
        line = (parts, leadsToMessages)
        footer.show(parts)
        footer.onClick = leadsToMessages && hasBoth && viewSwitch.selectedSegment == 0 ? { [weak self] in self?.openMessages() } : nil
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
        explainButton.isEnabled = !isRunning
        explainButton.isHidden = !canExplain
        connectionField.isEnabled = !isRunning
        enablePickers(!isRunning)
        showViewBar()
        // What is changed while the rows are saved or read again would be lost.
        grid.isHeld = isRunning
        showRowBar()
        if !isRunning { waiting = nil }
    }

    /// Has the status bar say what the run waits on now, counted from now. The line under the grid is empty meanwhile.
    private func wait(for label: String) {
        waiting = (label, ContinuousClock.now)
        say("")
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

    private func enablePickers(_ areEnabled: Bool) {
        for picker in pickers { picker.isEnabled = areEnabled }
        // Without its database there are no schemas to choose from.
        if missing == .database { schemaPicker.isEnabled = false }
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
            note: databaseProblem ?? (databases == nil ? "Reading…" : nil), isMissing: missing == .database)

        var schemas = schemaNames
        if schemas == nil, let savedConnectionID, driver?.hasSchemas == true,
            case .loaded(let nodes)? = connections?.catalog(savedConnectionID, database: knownDatabase)
        {
            schemas = nodes.map(\.name)
        }
        let listed = schemas?.filter { showsSystemSchemas || driver?.isSystemSchema($0) != true }
        schemaPicker.show(
            schema ?? sessionSchema, placeholder: "Default schema", choices: (listed ?? []).map(schemaPicker.choice),
            note: schemaProblem ?? (schemas == nil ? "Reading…" : nil), isMissing: missing == .schema)
        enablePickers(running == nil)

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
                let names = try await ConnectionStore.listDatabases(opened)
                await opened.close()
                guard let self, self.listing == listing else { return }
                databaseNames = names
                databaseProblem = nil
                if missing == .database, let database, names.contains(database) {
                    clearMissing()
                    // Its schema may be gone all the same.
                    checkPlace()
                }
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
                    if missing == .schema, let schema, names.contains(schema) { clearMissing() }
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

    // MARK: Whether where it runs is still there

    private enum PlaceCheck {
        /// Both are there; the schemas, when it read them.
        case there([String]?)
        case noDatabase(others: [String])
        case noSchema(others: [String])
        /// The server did not say.
        case unknown
    }

    /// Looks whether the server still has the database and schema the tab was
    /// saved on. It moves the tab nowhere: its text could then run where it
    /// was not meant to.
    private func checkPlace() {
        guard looksForPlace, checkingPlace == nil, running == nil, connection == nil, let driver else { return }
        let target = target
        guard let key = try? connectionKey(driver, target), key != lookedWith else { return }
        lookedWith = key
        checkingPlace = Task { [weak self] in
            guard let found = await self?.look(for: target, driver), !Task.isCancelled, let self else { return }
            checkingPlace = nil
            // Not when the saved connection was edited meanwhile: that is another server's answer.
            guard running == nil, connection == nil, self.target == target, (try? connectionKey(driver, target)) == key else {
                return
            }
            show(found)
        }
    }

    private func show(_ found: PlaceCheck) {
        switch found {
        case .there(let schemas):
            if let schemas { schemaNames = schemas }
            clearMissing()
        case .noDatabase(let others):
            databaseNames = others
            mark(.database, "There is no database “\(database ?? "")” here that you may use. Choose another one above.")
        case .noSchema(let others):
            schemaNames = others
            mark(.schema, "There is no schema “\(schema ?? "")” here that you may use. Choose another one above.")
        case .unknown:
            return
        }
        showTarget()
    }

    private func mark(_ found: Missing, _ text: String) {
        // It may be back when the tab next shows.
        lookedWith = nil
        guard missing != found else { return }
        missing = found
        show([.init(kind: .error, text: text)], leadsToMessages: false)
    }

    private func look(for target: QueryTarget, _ driver: any DatabaseDriver) async -> PlaceCheck {
        do {
            var settings = try await connectionSettings(driver, target)
            // The tab may have been closed while macOS asked for the password.
            try Task.checkCancellation()
            // Without a schema to look for, the server's list is asked first:
            // to connect to a paused Azure database wakes it, which costs money.
            var others: [String]?
            if !driver.capabilities.canSetSchema, let field = driver.databaseField, let database = target.database,
                let server = driver.serverDatabase
            {
                settings[field] = server
                let names = try await Self.databases(of: driver.open(settings))
                if names.contains(database) { return .there(nil) }
                others = names
                settings[field] = database
                try Task.checkCancellation()
            }
            let opened: any DatabaseConnection
            do {
                opened = try await driver.open(settings)
            } catch let error as DatabaseError where error.refusesOnlyDatabase && target.database != nil {
                if let others { return .noDatabase(others: others) }
                var own = target
                own.database = nil
                let ownSettings = try await connectionSettings(driver, own)
                try Task.checkCancellation()
                return .noDatabase(others: try await Self.databases(of: ConnectionStore.connectToBrowse(driver, ownSettings)))
            }
            let found = await Result { try await Self.look(for: target.schema, driver, opened) }
            await opened.close()
            return try found.get()
        } catch {
            return .unknown
        }
    }

    /// The databases a connection lists, which is closed then.
    private static func databases(of opened: any DatabaseConnection) async throws -> [String] {
        let names = await Result { try await opened.databases() }
        await opened.close()
        return try names.get()
    }

    private static func look(
        for schema: String?, _ driver: any DatabaseDriver, _ opened: any DatabaseConnection
    ) async throws -> PlaceCheck {
        guard driver.hasSchemas, driver.capabilities.canSetSchema else { return .there(nil) }
        let names = try await opened.schemas()
        guard let schema, !names.contains(schema) else { return .there(names) }
        do {
            // The list leaves some out, such as that of temporary tables.
            try await opened.setSchema(schema)
            return .there(names)
        } catch let error as DatabaseError where error.kind == .query {
            return .noSchema(others: names)
        }
    }

    /// Stops a look before something is run: the login may be allowed only
    /// one connection.
    private func makeWayForRun() {
        guard let checkingPlace else { return }
        checkingPlace.cancel()
        endingCheck = checkingPlace
        self.checkingPlace = nil
    }

    private func checkHasEnded() async {
        await endingCheck?.value
        endingCheck = nil
    }

    private func stopPlaceCheck() {
        checkingPlace?.cancel()
        checkingPlace = nil
        looksForPlace = false
    }

    private func clearMissing() {
        guard missing != nil else { return }
        missing = nil
        if let driver { sayHint(driver) }
    }

    /// The tab runs somewhere else now.
    private func forgetMissing() {
        stopPlaceCheck()
        clearMissing()
    }

    var isCheckingPlace: Bool { checkingPlace != nil }
    /// Whether the server does not have where it runs for the user.
    var isPlaceMissing: Bool { missing != nil }

    /// Whether the open session may be closed: it has nothing to lose, or the
    /// user says so. One that does not answer within the limit, when there is
    /// one, is taken to have nothing.
    private func mayLeaveSession(within limit: Duration? = nil) async -> Bool {
        let found = if let limit { await reasonToStayOpen(within: limit) } else { await connection?.reasonToStayOpen() }
        // Canceled meanwhile, there is nothing to ask about anymore.
        guard let reason = found, !Task.isCancelled else { return true }
        return await withCheckedContinuation { done in
            // Not from the main queue, which the dialog would hold up.
            RunLoop.main.perform {
                MainActor.assumeIsolated {
                    // Disconnected meanwhile, it has nothing left to lose.
                    guard self.connection != nil else { return done.resume(returning: true) }
                    done.resume(
                        returning: self.confirm(
                            "Close this tab's session?",
                            "It \(reason.hasPrefix("in ") ? "is " : "")\(reason). Changing where the tab runs closes the session, and that is lost.",
                            "Close Session"))
                }
            }
        }
    }

    /// Runs a change the bar asked for, with the bar and Run off meanwhile. Changed rows are asked about first, as they
    /// are of where the tab runs now.
    private func change(_ body: @escaping @MainActor (QueryPane) async -> Void) {
        // The menu shows its choice already; the bar shows what is so.
        showTarget()
        guard running == nil else { return NSSound.beep() }
        // Here and not in the task, where the dialog would hold up all else on the main queue. That goes on meanwhile, so
        // the tab may be busy after it.
        guard mayDiscardRows(), running == nil else { return }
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
            pane.forgetRows()
            let saysHint = !pane.hasPlace || pane.isPlaceMissing
            pane.clearErrorMark()
            pane.savedConnectionID = id
            pane.usesURL = false
            pane.connectionField.stringValue = ""
            pane.clearChoices()
            pane.driverID = saved.driver
            pane.driver = pane.connections?.driver(of: saved)
            pane.connections?.register(pane)
            pane.nameSource()
            if saysHint, let driver = pane.driver { pane.sayHint(driver) }
            pane.sql.dialect = pane.driver?.dialect
            if pane.driver == nil { pane.whyNotConnected = "Unavailable" }
            pane.onTitleChange?()
            // A view's tab runs nothing that would tell it.
            if pane.viewTab != nil { pane.readSchemas() }
        }
    }

    /// Another database on the same server, which takes a new connection. It
    /// starts in the schema that database has names land in.
    func choose(database name: String) {
        guard name != knownDatabase else { return showTarget() }
        change { pane in
            guard await pane.mayLeaveSession() else { return }
            pane.dropConnection()
            pane.forgetRows()
            pane.clearChoices()
            pane.clearErrorMark()
            pane.database = name
            pane.nameSource()
            pane.onTitleChange?()
            pane.readSchemas()
        }
    }

    /// Another schema, on the connection that is open.
    func choose(schema name: String) {
        guard name != schema, driver?.capabilities.canSetSchema != false else { return showTarget() }
        change { pane in
            if let connection = pane.connection {
                do {
                    try await connection.setSchema(name)
                } catch {
                    pane.showProblem(error)
                    return
                }
            }
            pane.forgetRows()
            pane.clearErrorMark()
            pane.forgetMissing()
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
        // Where a new view was to go is not there, or is another.
        if viewTab?.name == nil { viewTab?.schema = nil }
        lastRun = nil
        forgetNames()
        forgetMissing()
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
        return await reasonToStayOpen(within: .seconds(2)).map { "“\(title)” \($0.hasPrefix("in ") ? "is " : "")\($0)." }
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
        if hasFile || viewTab != nil { onTitleChange?() }
    }

    /// Whether a file can be opened in it: not in the editor of a view.
    var opensFiles: Bool { viewTab == nil }

    /// Puts a file's text in the tab, in place of what it has, and runs none
    /// of it. The tab is that file from then on. A file that cannot be read
    /// changes nothing, and neither does calling it off when asked about
    /// unsaved text. False then.
    @discardableResult
    func open(_ url: URL, _ prompts: QueryPrompts) -> Bool {
        guard opensFiles else { return false }
        do {
            var (opened, text) = try SQLFile.read(url, megabytes: maxFileMegabytes)
            if isEdited {
                guard offerToSaveText(prompts) else { return false }
                // That may have been saved to this same file.
                (opened, text) = try SQLFile.read(url, megabytes: maxFileMegabytes)
            }
            show(text, of: opened)
            return true
        } catch {
            prompts.failed("“\(url.lastPathComponent)” could not be opened.", error.localizedDescription)
            return false
        }
    }

    /// The read of a restored tab's file, for tests to wait on.
    private(set) var readingFile: Task<Void, Never>?

    /// Reads the file of a restored tab, on a thread of its own: every tab
    /// is made while the app launches, and a mount that stopped answering
    /// would hold all of it. Nothing is taken from the file once the tab has
    /// other text or another file.
    private func readAgain(_ opened: SQLFile, isUnedited: Bool, megabytes: Int) {
        let version = editor.version
        readingFile = Task { [weak self] in
            let read = await withCheckedContinuation { done in
                Thread.detachNewThread { done.resume(returning: try? SQLFile.read(opened.url, megabytes: megabytes)) }
            }
            guard let self, editor.version == version, openedFile == opened else { return }
            // By the digests: two texts with accents written in different ways count as the same.
            if let read, isUnedited, read.file.digest != opened.digest {
                show(read.text, of: read.file)
            } else if let read, isUnedited || read.file.digest == opened.digest {
                (openedFile, unedited) = read
            } else if isUnedited {
                // Gone, or too large now: the text here is all there is.
                unedited = nil
            }
            // With edits and another file than it was, it still knows the
            // old one, so that saving asks.
            editedStateMayHaveChanged()
        }
    }

    private func show(_ text: String, of opened: SQLFile) {
        clearErrorMark()
        editor.closeCompletions()
        editor.string = text
        // What was typed before is at places this text does not have.
        editor.undoManager?.removeAllActions()
        editor.setSelectedRange(NSRange())
        editor.scrollRangeToVisible(NSRange())
        messages.forgetPlaces()
        (file, openedFile, unedited) = (nil, opened, text)
        wasEdited = false
        onTitleChange?()
    }

    /// Saves to the tab's file, or asks for one when it has none. False when
    /// it was not saved.
    @discardableResult
    func save(_ prompts: QueryPrompts) -> Bool {
        if let openedFile { return write(to: openedFile, prompts) }
        guard let file, let queries = connections?.queries else { return saveAs(prompts) }
        // Something else wrote the file since this tab read it.
        if queries.exists(file), (try? queries.text(of: file)) != unedited || unedited == nil {
            guard mayReplaceChanged(file.name, prompts) else { return false }
        }
        return write(to: file, prompts)
    }

    private func mayReplaceChanged(_ name: String, _ prompts: QueryPrompts) -> Bool {
        prompts.replace(
            "“\(name)” has changed since this tab read it.",
            "Saving replaces what is in the file with what is in this tab.")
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
        grid.commitTyping()
        if !unsavedRows.isEmpty, !prompts.discardRows(Self.discarding(unsavedRows), Self.fate(of: unsavedRows)) { return false }
        guard isEdited else { return true }
        if let viewTab { return prompts.discardDesign(viewTab.title) }
        return offerToSaveText(prompts)
    }

    private func offerToSaveText(_ prompts: QueryPrompts) -> Bool {
        switch prompts.closing(file?.name ?? openedFile?.name ?? title, hasFile) {
        case .save: save(prompts)
        case .saveAs: saveAs(prompts)
        case .dontSave: true
        case .cancel: false
        }
    }

    var isSavingView: Bool { viewSheet != nil }

    /// Shows the statement, and asks for a new view's name, and saves it once the user says so.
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
            schema: isNew ? schema ?? (driver.capabilities.canSetSchema ? nil : viewTab.schema) ?? sessionSchema : viewTab.schema,
            query: query, text: editor.string,
            driver: driver, store: connections)
        viewSheet = DialogSheet.show(
            ViewSaveSheet(model: model), titled: isNew ? "New View" : "Save View", on: window)
        model.onClose = { [weak self] in
            self?.viewSheet?.close()
            self?.viewSheet = nil
        }
        model.onSaved = { [weak self] in self?.viewWasSaved($0) }
        let version = editor.version
        model.onFailed = { [weak self] error in
            self?.clearErrorMark()
            guard let self, editor.version == version, let position = error.position,
                let mark = QueryText.mark(position, of: query, in: editor.string)
            else { return }
            editor.setProblems([CodeProblem(range: mark, message: error.message, version: version)], from: Self.running)
            editor.scrollRangeToVisible(mark)
        }
        model.readIfNeeded()
    }

    private func viewWasSaved(_ tab: ViewTab) {
        let (name, isNew) = (tab.name ?? "", viewTab?.name == nil)
        clearErrorMark()
        unedited = editor.string
        wasEdited = false
        viewTab = tab
        say(isNew ? "The view “\(name)” was created. ⌘S now saves changes to it." : "The view “\(name)” was saved.")
        showViewBar()
        showTarget()
        onTitleChange?()
    }

    /// The view has another name now, and is read again under that one. Edits
    /// made while the statement ran are kept: saving them reads it first.
    func viewWasRenamed(to name: String) {
        let wasEdited = isEdited
        readingView?.cancel()
        readingView = nil
        viewTab?.name = name
        // It has the old name.
        viewTab?.definition = nil
        if wasEdited { say("The view was renamed to “\(name)” during these changes.") } else { reloadView() }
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
            case .failure(let error): showProblem(ConnectionStore.describe(error))
            // Typed in meanwhile: that is not to be lost unasked.
            case .success where editor.string != before: say("You changed the query meanwhile, so it was left as it is.")
            case .success(let definition):
                let text = definition.text(driver.dialect)
                clearProblem()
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
        showViewChanges()
    }

    /// A view's tab has no results: only the editor, what saving would change, and the line under both.
    private func arrangeForView() {
        guard let barStrip, let footerStrip else { return }
        for part in split.subviews.dropFirst() { part.removeFromSuperview() }
        let content = StackedView(top: StackedView(top: barStrip, bottom: nil, gap: 0, rest: split), bottom: footerStrip, gap: 0)
        resultsStack = content
        padded.content = content
    }

    /// What saving would change, as it is typed. Nothing for a view that is not made yet.
    private func showViewChanges() {
        guard viewTab?.name != nil else { return }
        let colors = EditorColors(appearance)
        let changes = DefinitionChanges(
            original: unedited ?? "", text: editor.string, dialect: driver?.dialect, font: appearance.appFont, codeFont: appearance.font,
            textColor: colors.text, background: appearance.backgroundColor, sqlColors: colors)
        if let viewChanges { return viewChanges.rootView = changes }
        let view = NSHostingView(rootView: changes)
        // The divider says how large it is, not what is in it.
        view.sizingOptions = []
        viewChanges = view
        split.addSubview(view)
        split.adjustSubviews()
        placeDivider()
    }

    /// Where Save As starts: beside the tab's file, else with the database it
    /// runs on, as far as that is known.
    private func destination(_ connections: ConnectionStore) -> QueryPrompts.Destination {
        if let file { return .init(connection: file.connection, database: file.database, name: file.name) }
        let name = openedFile?.url.deletingPathExtension().lastPathComponent ?? ""
        guard let id = savedConnectionID, connections.saved.connection(id) != nil else {
            return .init(connection: nil, database: nil, name: name)
        }
        return .init(connection: id, database: database ?? connectedDatabase ?? connections.ownDatabase(of: id), name: name)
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
        (file, openedFile) = (query, nil)
        unedited = text
        wasEdited = false
        onTitleChange?()
        return true
    }

    /// Writes the file it has open, asking first when something else wrote
    /// it since this tab read it.
    private func write(to opened: SQLFile, _ prompts: QueryPrompts) -> Bool {
        let text = editor.string
        if opened.hasChanged, !mayReplaceChanged(opened.name, prompts) { return false }
        do {
            openedFile = try opened.write(text)
        } catch {
            prompts.failed("“\(opened.name)” could not be saved.", error.localizedDescription)
            return false
        }
        unedited = text
        wasEdited = false
        onTitleChange?()
        return true
    }

    // MARK: Building

    private func build() {
        connectionField.placeholderString =
            "postgresql://user@host/database, mysql://user@host/database, sqlserver://user@host/database, or blank for PG* and ~/.pgpass"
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

        explainButton.title = "Explain"
        explainButton.image = Icon.sitemap.image(size: 14, color: Icon.violet)
        explainButton.imagePosition = .imageLeading
        explainButton.bezelStyle = .rounded
        explainButton.toolTip = "Show how the server would run the selection, or the statement at the cursor, without running it"
        explainButton.target = self
        explainButton.action = #selector(explain)
        explainButton.isHidden = !canExplain
        explainButton.setContentHuggingPriority(.required, for: .horizontal)

        let bar = RowView(
            leading: [viewHead] + pickers, flexible: connectionField, trailing: [explainButton, runButton, viewReload], spacing: 8)
        self.bar = bar

        editor.onRun = { [weak self] in self?.run() }
        editor.onCancel = { [weak self] in self?.cancel() }
        sql.names = { [weak self] in self?.completionNames ?? .init() }
        editor.fill(editorScroll)
        editor.textContainerInset = NSSize(width: PaddedView.padding + 2, height: 4)

        resultPicker.isHidden = true
        resultPicker.controlSize = .small
        resultPicker.target = self
        resultPicker.action = #selector(resultPicked)
        resultPicker.setContentHuggingPriority(.required, for: .horizontal)
        footer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        exportButton.target = grid
        exportButton.action = #selector(ResultGrid.exportResults)
        for (button, target, action) in [
            (addRowButton, grid, #selector(ResultGrid.addRow)), (deleteRowButton, grid, #selector(ResultGrid.deleteRows)),
            (discardRowsButton, self, #selector(discardRows)), (saveRowsButton, self, #selector(reviewRows)),
        ] as [(ToolbarButton, AnyObject, Selector)] {
            button.target = target
            button.action = action
            button.isHidden = true
            button.setContentHuggingPriority(.required, for: .horizontal)
        }
        rowNote.lineBreakMode = .byTruncatingTail
        rowNote.isHidden = true
        grid.onEdit = { [weak self] edits in
            guard let self else { return }
            rowStates[shownIndex] = .editable(edits)
            showRowBar()
        }
        grid.onSelect = { [weak self] in self?.showRowBar() }
        grid.onRefuse = { [weak self] in self?.refuse($0) }
        exportButton.isEnabled = false
        exportButton.setContentHuggingPriority(.required, for: .horizontal)
        grid.onExport = { [weak self] in self?.showExportWizard() }
        grid.onResultChange = { [weak self] hasRows in self?.exportButton.isEnabled = hasRows }

        viewSwitch.controlSize = .small
        viewSwitch.selectedSegment = 0
        viewSwitch.isHidden = true
        viewSwitch.target = self
        viewSwitch.action = #selector(viewSwitched)
        viewSwitch.setAccessibilityLabel("Show")
        messages.onOpen = { [weak self] in self?.open($0) }

        // Above the grid: what can be done with the results shown.
        let toolbar = ToolbarStrip(
            RowView(leading: [viewSwitch], flexible: rowNote, trailing: rowButtons + [exportButton], spacing: 6), padding: NSSize(width: 8, height: 2),
            // The same without the button, so that the switch stays where it is.
            rowHeight: exportButton.fittingSize.height)
        toolbar.fill = grid.borderFill
        self.toolbar = toolbar
        let bottom = RowView(leading: [resultPicker], flexible: footer, trailing: [], spacing: 10)

        planPane.isHidden = true
        messages.scrollView.isHidden = true
        let table = StackedView(top: toolbar, bottom: nil, gap: 0, rest: LayeredView([grid.scrollView, planPane, messages.scrollView]))
        resultsTable = table
        let footerStrip = ToolbarStrip(bottom, padding: NSSize(width: PaddedView.padding, height: 6))
        self.footerStrip = footerStrip
        // The grid runs to the pane's edges; the rows around it keep the padding.
        let results = StackedView(top: table, bottom: footerStrip, gap: 0)
        bottomRow = bottom
        resultsStack = results
        split.isVertical = false
        split.dividerStyle = .thin
        split.addSubview(StackedView(top: viewStatement, bottom: nil, gap: 0, rest: editorScroll))
        split.addSubview(results)
        split.autosaveName = nil
        // As the designer's and the function editor's: 26 is their icon buttons' height.
        let barStrip = ToolbarStrip(bar, padding: NSSize(width: 8, height: 6), rowHeight: 26, hasLine: true)
        self.barStrip = barStrip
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
        if let chosen = lineDriver() { use(chosen) }
    }

    private func use(_ chosen: any DatabaseDriver) {
        guard chosen.id != driverID else { return }
        driverID = chosen.id
        driver = chosen
        sql.dialect = chosen.dialect
        explainButton.isHidden = !canExplain
        showTarget()
    }

    @objc private func connectionEntered() {
        guard running == nil else { return }
        // The tab itself follows the line once it connects, as its session may have something to lose.
        guard let driver = lineDriver() else { return }
        running = Task { [weak self] in
            guard let self else { return }
            defer {
                running = nil
                scheduleIdleClose()
                showRunning(false)
            }
            do {
                _ = try await connected(driver)
                clearProblem()
                say("Connected.")
            } catch {
                showProblem(error)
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
        explainButton.isHidden = !canExplain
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
    /// One that `isMissing` from what the server has for the user says so, and cannot be chosen either.
    func show(_ id: String?, placeholder: String, choices: [Choice], note: String? = nil, isMissing: Bool = false) {
        var current =
            id.map { id in choices.first { $0.id == id } ?? choice(id) }
            ?? Choice(id: "", title: placeholder, icon: icon, color: color)
        if isMissing { current.title += " (not available)" }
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
            if id == nil || isMissing { lastItem?.isEnabled = false }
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

/// Views that take turns in one place, each filling it.
final class LayeredView: NSView {
    init(_ views: [NSView]) {
        super.init(frame: .zero)
        for view in views { addSubview(view) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func layout() {
        super.layout()
        for view in subviews { view.frame = bounds }
    }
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
    /// The rows as the user changed them, or nil where they cannot be.
    private(set) var edits: RowEdits?
    /// Whether the rows can be changed is not known. Called when the user goes
    /// to change one, with what to do once it is.
    var askFirst: ((@escaping () -> Void) -> Void)?
    /// Nothing can be changed for now. What is being typed is kept first.
    var isHeld = false { willSet { if newValue { commitTyping() } } }
    /// The user changed something in a row.
    var onEdit: ((RowEdits) -> Void)?
    /// Other rows are selected.
    var onSelect: (() -> Void)?
    /// Something cannot be done, and why.
    var onRefuse: ((String) -> Void)?
    /// The value being typed, in the cell or in the popover.
    private var typing: Typing?
    private struct Typing {
        var row: Int
        var column: Int
        var before: RowEdits.Value
        /// In the cell; nil in the popover.
        var field: NSTextField?
        var text: String?
    }
    private(set) var popover: NSPopover?
    private let table = ResultTableView()
    private(set) var result: QueryResult?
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
            guard let self, let result else { return [] }
            return indexes.filter { $0 < self.rowCount }.map { row in
                result.columns.indices.map { self.text(row: row, column: $0) }
            }
        }
        table.onReturnKey = { [weak self] in self?.editSelectedRow() ?? false }
        table.onDeleteKey = { [weak self] in self?.deleteSelectedRows() ?? false }
        table.onUndo = { [weak self] in self?.undo() }
        table.onRedo = { [weak self] in self?.redo() }
        table.target = self
        table.doubleAction = #selector(openClickedValue)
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
        commitTyping()
        show(result, edits: edits)
    }

    /// Shows a result's rows, or an empty grid for nil, with what was
    /// changed in them.
    func show(_ result: QueryResult?, edits: RowEdits? = nil) {
        dropTyping()
        // The same result drawn again is still to be asked about.
        if edits != nil || result != self.result { askFirst = nil }
        self.result = result
        self.edits = edits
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

    // MARK: Editing

    private var rowCount: Int { edits?.rowCount ?? result?.rows.count ?? 0 }

    private func value(row: Int, column: Int) -> RowEdits.Value {
        if let edits { return edits.value(row: row, column: column) }
        return RowEdits.Value(result?.rows[row][column])
    }

    private func text(row: Int, column: Int) -> String? {
        if case .text(let text) = value(row: row, column: column) { text } else { nil }
    }

    private func has(row: Int, column: Int) -> Bool {
        (0..<rowCount).contains(row) && result?.columns.indices.contains(column) == true
    }

    var selectedRows: IndexSet { table.selectedRowIndexes }
    /// Whether the keyboard is in the grid, or in a value of it.
    var hasKeyboard: Bool {
        guard let responder = table.window?.firstResponder else { return false }
        return responder === table || typing.map { $0.field?.currentEditor() === responder } == true
    }

    /// From here on the rows can be changed, or no longer: the same rows stay where they are.
    func allow(_ edits: RowEdits?) {
        dropTyping()
        askFirst = nil
        self.edits = edits
        redraw()
    }

    private func redraw() {
        let selected = table.selectedRowIndexes
        table.reloadData()
        table.selectRowIndexes(selected.filteredIndexSet { $0 < rowCount }, byExtendingSelection: false)
        onSelect?()
    }

    private func change(_ body: (inout RowEdits) -> Void) {
        guard var edits, !isHeld else { return NSSound.beep() }
        guard edits.step(body) else { return }
        self.edits = edits
        redraw()
        onEdit?(edits)
    }

    /// Takes back the last change to the rows, and selects those it was about.
    func undo() { travel { $0.undo() } }
    func redo() { travel { $0.redo() } }

    private func travel(_ body: (inout RowEdits) -> IndexSet?) {
        // Under the sheet that saves them, the rows stay as it shows them.
        guard !isHeld, table.window?.attachedSheet == nil else { return NSSound.beep() }
        commitTyping()
        guard var edits, let rows = body(&edits) else { return NSSound.beep() }
        popover?.close()
        self.edits = edits
        redraw()
        if !rows.isEmpty { select(rows) }
        onEdit?(edits)
    }

    /// Past what was typed in a value, undo and redo go on to the changes before it.
    private func goOnUndoing(from view: ValueTextView) {
        view.onNothingToUndo = { [weak self] in self?.undo() }
        view.onNothingToRedo = { [weak self, weak view] in
            // Keeping what is typed would end what there is to redo.
            guard let self, edits?.canRedo == true, view?.undoManager?.canUndo == false else { return NSSound.beep() }
            redo()
        }
    }

    func select(_ rows: IndexSet) {
        table.selectRowIndexes(rows.filteredIndexSet { $0 < rowCount }, byExtendingSelection: false)
        if let first = rows.first, first < rowCount { table.scrollRowToVisible(first) }
    }

    func setValue(_ value: RowEdits.Value, row: Int, column: Int) {
        commitTyping()
        guard has(row: row, column: column) else { return }
        change { $0.set(value, row: row, column: column) }
    }

    @objc func addRow() {
        if let askFirst { return askFirst { [weak self] in self?.goOn { $0.addRow() } } }
        commitTyping()
        if let refusal = edits?.refusalToAdd {
            onRefuse?(refusal)
            return NSSound.beep()
        }
        var added: Int?
        change { added = $0.add() }
        guard let row = added else { return }
        select([row])
        // One the server numbers is seldom typed.
        let open = table.tableColumns.indices.filter { edits?.refusal(row: row, column: $0) == nil }
        if let column = open.first(where: { edits?.table.columns[$0]?.isNumbered == false }) ?? open.first {
            edit(row: row, column: column)
        }
    }

    /// After asking: only where the rows can be changed, as the bar says why not.
    private func goOn(_ body: (ResultGrid) -> Void) {
        if edits != nil { body(self) } else { NSSound.beep() }
    }

    /// Marks the selected rows to be deleted, or puts them back when all of
    /// them are marked. False when they cannot be.
    @discardableResult
    func deleteSelectedRows() -> Bool {
        if let askFirst, !table.selectedRowIndexes.isEmpty {
            askFirst { [weak self] in self?.goOn { $0.deleteSelectedRows() } }
            return true
        }
        commitTyping()
        let rows = table.selectedRowIndexes
        guard let edits, edits.lock == nil, !isHeld, !rows.isEmpty else { return false }
        let areDeleted = rows.allSatisfy { edits.state(of: $0) == .deleted }
        change { areDeleted ? $0.keep(rows) : $0.delete(rows) }
        return true
    }

    @objc func deleteRows() { if !deleteSelectedRows() { NSSound.beep() } }

    private func editSelectedRow() -> Bool {
        if let askFirst, !table.selectedRowIndexes.isEmpty {
            askFirst { [weak self] in self?.goOn { _ = $0.editSelectedRow() } }
            return true
        }
        guard let edits, let row = table.selectedRowIndexes.first,
            let column = table.tableColumns.indices.first(where: { edits.refusal(row: row, column: $0) == nil })
        else { return false }
        edit(row: row, column: column)
        return true
    }

    /// Puts the keyboard in a value: in its cell, or in a popover when it is
    /// too long for one or has several lines.
    func edit(row: Int, column: Int) {
        commitTyping()
        guard let edits, has(row: row, column: column) else { return }
        if isHeld { return NSSound.beep() }
        if let refusal = edits.refusal(row: row, column: column) { onRefuse?("Read-only: \(refusal)"); return NSSound.beep() }
        table.scrollRowToVisible(row)
        table.scrollColumnToVisible(column)
        let before = edits.value(row: row, column: column)
        let text = text(row: row, column: column) ?? ""
        if text.utf16.count > 200 || text.contains(where: \.isNewline) {
            return showValue(row: row, column: column, isEditing: true)
        }
        let field = ValueField(string: text)
        field.editor.onLines = { [weak self] in self?.typeLines($0, over: $1, of: $2) }
        goOnUndoing(from: field.editor)
        field.font = font
        field.textColor = textColor
        field.backgroundColor = table.backgroundColor
        field.isBezeled = false
        field.isBordered = false
        field.drawsBackground = true
        field.cell?.isScrollable = true
        field.cell?.usesSingleLineMode = true
        field.isAutomaticTextCompletionEnabled = false
        field.placeholderString = before == .null ? "NULL" : before == .standard ? "DEFAULT" : nil
        field.setAccessibilityLabel(result?.columns[column].name)
        field.delegate = self
        let cell = table.frameOfCell(atColumn: column, row: row)
        let height = GridCell.lineHeight(for: font) + 4
        // The text field insets its text by 2 of its own.
        field.frame = NSRect(
            x: cell.minX + GridCell.padding.width - 2, y: (cell.midY - height / 2).rounded(),
            width: max(cell.width - GridCell.padding.width * 2 + 4, 20), height: height)
        typing = Typing(row: row, column: column, before: before, field: field)
        table.addSubview(field)
        table.typingField = field
        table.window?.makeFirstResponder(field)
        (field.currentEditor() as? NSTextView)?.typesPlainly()
    }

    /// Puts text with line breaks over a part of what is typed in a cell, and
    /// goes on in the popover: a cell would take the line breaks out.
    private func typeLines(_ lines: String, over range: NSRange, of text: String) {
        guard let old = typing else { return }
        dropTyping()
        showValue(row: old.row, column: old.column, isEditing: true, typed: (text, lines, range))
    }

    /// Ends the typing there is and keeps what was typed.
    func commitTyping() {
        guard let typing else { return }
        dropTyping()
        guard let text = typing.text else { return }
        // Emptied again, one that had no text is as it was.
        change { $0.set(text.isEmpty && !typing.before.isText ? typing.before : .text(text), row: typing.row, column: typing.column) }
    }

    /// Ends the typing there is and forgets what was typed.
    private func dropTyping() {
        guard let old = typing else { return }
        // First: taking the field away ends its editing, which would come back here.
        typing = nil
        if let field = old.field {
            let hadKeyboard = field.currentEditor() != nil
            field.delegate = nil
            field.removeFromSuperview()
            if hadKeyboard { table.window?.makeFirstResponder(table) }
        } else {
            popover?.close()
        }
    }

    /// On to the next value that can be changed, in this row or another.
    private func moveTyping(by step: Int) {
        guard let typing else { return }
        commitTyping()
        guard let edits, let count = result?.columns.count else { return }
        var place = typing.row * count + typing.column + step
        while place >= 0, place < rowCount * count {
            if edits.refusal(row: place / count, column: place % count) == nil {
                select([place / count])
                return edit(row: place / count, column: place % count)
            }
            place += step
        }
    }

    // MARK: Viewing a value

    /// A double click: edits what can be edited, and shows the rest.
    @objc private func openClickedValue() {
        let (row, column) = (table.clickedRow, table.clickedColumn)
        open(row: row, column: column)
    }

    func open(row: Int, column: Int) {
        guard has(row: row, column: column) else { return }
        if isHeld { return viewValue(row: row, column: column) }
        if let askFirst { return askFirst { [weak self] in self?.open(row: row, column: column) } }
        if edits?.refusal(row: row, column: column) == nil, edits != nil { return edit(row: row, column: column) }
        viewValue(row: row, column: column)
    }

    @objc private func editClickedValue() { edit(row: table.clickedRow, column: table.clickedColumn) }
    @objc private func clearClickedValue() { setValue(.null, row: table.clickedRow, column: table.clickedColumn) }
    @objc private func emptyClickedValue() { setValue(.text(""), row: table.clickedRow, column: table.clickedColumn) }
    @objc private func resetClickedValue() { setValue(.standard, row: table.clickedRow, column: table.clickedColumn) }

    /// The rows a menu is about: the selected ones, or the one clicked when it is not among them.
    private var clickedRows: IndexSet {
        table.selectedRowIndexes.contains(table.clickedRow) ? table.selectedRowIndexes : [table.clickedRow]
    }
    @objc private func deleteClickedRows() {
        commitTyping()
        let rows = clickedRows
        change { $0.delete(rows) }
    }
    @objc private func restoreClickedRows() {
        commitTyping()
        let rows = clickedRows
        change { $0.restore(rows) }
    }

    @objc private func viewClickedValue() {
        viewValue(row: table.clickedRow, column: table.clickedColumn)
    }

    /// Shows a cell's whole value, JSON laid out, in a popover by the cell.
    func viewValue(row: Int, column: Int) {
        commitTyping()
        showValue(row: row, column: column, isEditing: false)
    }

    /// To be edited, it is shown as it is, and closing the popover keeps
    /// what was typed; Escape does not. `typed` is what was in the cell, and
    /// the lines to put in it as a change that can be undone.
    private func showValue(
        row: Int, column: Int, isEditing: Bool, typed: (text: String, lines: String, range: NSRange)? = nil
    ) {
        guard let result, has(row: row, column: column) else { return }
        let info = result.columns[column]
        let shown = self.value(row: row, column: column)
        let value = self.text(row: row, column: column)
        var text = typed?.text ?? value ?? (shown == .standard ? "DEFAULT" : "NULL")
        if !isEditing, value != nil, CatalogIcon.valueKind(info.typeName) == .document { text = QueryText.prettyJSON(text) }

        let textView = ValueTextView()
        textView.isEditable = isEditing
        if isEditing {
            textView.typesPlainly()
            textView.allowsUndo = true
            textView.delegate = self
            goOnUndoing(from: textView)
        }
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

        let characters = value.map { "\($0.count) characters" } ?? text
        let refusal = isEditing ? nil : edits?.refusal(row: row, column: column).map { "Read-only: \($0)" }
        let heading = NSTextField(
            labelWithString: [info.name, info.typeName, characters, refusal].compactMap { $0 }.joined(separator: " · "))
        heading.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
        heading.textColor = .secondaryLabelColor
        heading.lineBreakMode = .byTruncatingMiddle
        let stack = StackedView(top: heading, bottom: nil, gap: 6, rest: scroll)
        let box = InsetView(stack, by: 10)
        let controller = NSViewController()
        controller.view = box
        let whole = typed.map { ($0.text as NSString).replacingCharacters(in: $0.range, with: $0.lines) } ?? text
        let lines = whole.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).count
        let height = min(max(CGFloat(lines) * GridCell.lineHeight(for: textView.font!) + 60, 120), 420)
        controller.preferredContentSize = NSSize(width: 520, height: height)

        popover?.close()
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = controller
        popover.delegate = self
        self.popover = popover
        if isEditing { typing = Typing(row: row, column: column, before: shown, text: typed?.text) }
        table.scrollColumnToVisible(column)
        popover.show(relativeTo: table.frameOfCell(atColumn: column, row: row), of: table, preferredEdge: .maxY)
        box.window?.makeFirstResponder(textView)
        if let typed {
            textView.insertText(typed.lines, replacementRange: typed.range)
            // What is typed next is undone by itself.
            textView.breakUndoCoalescing()
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let row = table.clickedRow, column = table.clickedColumn
        if row >= 0, column >= 0 {
            menu.addItem(item("View Value", #selector(viewClickedValue)))
            menu.addItem(item("Copy Value", #selector(copyClickedValue)))
            menu.addItem(.separator())
        }
        if let edits, edits.lock == nil, !isHeld {
            if has(row: row, column: column) {
                if edits.refusal(row: row, column: column) == nil {
                    menu.addItem(item("Edit Value", #selector(editClickedValue)))
                    if edits.isNullable(column) { menu.addItem(item("Set to NULL", #selector(clearClickedValue))) }
                    menu.addItem(item("Set to Empty String", #selector(emptyClickedValue)))
                    if edits.state(of: row) == .added { menu.addItem(item("Set to Default", #selector(resetClickedValue))) }
                    menu.addItem(.separator())
                }
                let states = clickedRows.map { edits.state(of: $0) }
                let rows = states.count == 1 ? "Row" : "\(states.count.formatted()) Rows"
                if states.contains(where: { $0 == .changed || $0 == .deleted }) {
                    menu.addItem(item("Undo Changes to \(rows)", #selector(restoreClickedRows)))
                }
                if states.contains(where: { $0 != .deleted }) {
                    menu.addItem(item("Delete \(rows)", #selector(deleteClickedRows)))
                }
            }
            if edits.refusalToAdd == nil { menu.addItem(item("Add Row", #selector(addRow))) }
            menu.addItem(.separator())
        }
        if askFirst != nil, !isHeld {
            if has(row: row, column: column) { menu.addItem(item("Edit Value", #selector(openClickedValue))) }
            menu.addItem(item("Add Row", #selector(addRow)))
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
        guard has(row: row, column: column) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text(row: row, column: column) ?? "", forType: .string)
    }

    // MARK: Export

    /// Opens the export wizard, which the pane puts up.
    @objc func exportResults() {
        guard hasRows, let onExport else { return NSSound.beep() }
        onExport()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rowCount }

    func tableViewSelectionDidChange(_ notification: Notification) { onSelect?() }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let tableColumn, let column = Int(tableColumn.identifier.rawValue), has(row: row, column: column) else { return nil }
        let cell = tableView.makeView(withIdentifier: Self.cellID, owner: nil) as? GridCell ?? GridCell()
        cell.identifier = Self.cellID
        let state = edits?.state(of: row) ?? .same
        let isGone = state == .deleted
        switch value(row: row, column: column) {
        case .text(let value):
            cell.show(QueryText.cell(value), font: font, color: textColor.withAlphaComponent(isGone ? 0.5 : 1), isGone: isGone)
        case .null: cell.show("NULL", font: font, color: textColor.withAlphaComponent(0.4), isGone: isGone)
        case .standard: cell.show("DEFAULT", font: font, color: textColor.withAlphaComponent(0.4))
        }
        let isChanged = state == .changed && edits?.isChanged(row: row, column: column) == true
        cell.fill = isChanged ? NSColor.part(.modified, on: .center).withAlphaComponent(0.22) : nil
        let note = isGone ? "to be deleted" : isChanged ? "changed" : state == .added ? "new" : nil
        cell.setAccessibilityHelp(note)
        return cell
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let view = tableView.makeView(withIdentifier: Self.rowID, owner: nil) as? GridRowView ?? GridRowView()
        view.identifier = Self.rowID
        view.fill = row % 2 == 1 ? stripeColor : rowColor
        switch edits?.state(of: row) {
        case .deleted: view.tint = NSColor.part(.deleted, on: .center).withAlphaComponent(0.16)
        case .added: view.tint = NSColor.part(.added, on: .center).withAlphaComponent(0.16)
        case .same, .changed, nil: view.tint = nil
        }
        view.border = borderColor
        view.needsDisplay = true
        return view
    }
}

extension ResultGrid: NSTextFieldDelegate, NSTextViewDelegate, NSPopoverDelegate {
    func controlTextDidChange(_ notification: Notification) {
        guard let field = notification.object as? NSTextField, field === typing?.field else { return }
        typing?.text = field.stringValue
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard let field = notification.object as? NSTextField, field === typing?.field else { return }
        commitTyping()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
        switch command {
        case #selector(NSResponder.insertTab(_:)): moveTyping(by: 1)
        case #selector(NSResponder.insertBacktab(_:)): moveTyping(by: -1)
        case #selector(NSResponder.insertNewline(_:)): commitTyping()
        case #selector(NSResponder.cancelOperation(_:)): dropTyping()
        case #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
            typeLines("\n", over: textView.selectedRange(), of: textView.string)
        default: return false
        }
        return true
    }

    func textDidChange(_ notification: Notification) {
        guard typing != nil, typing?.field == nil, let view = notification.object as? NSTextView else { return }
        typing?.text = view.string
    }

    func textView(_ textView: NSTextView, doCommandBy command: Selector) -> Bool {
        guard command == #selector(NSResponder.cancelOperation(_:)), typing?.field == nil else { return false }
        dropTyping()
        return true
    }

    func popoverWillClose(_ notification: Notification) {
        guard notification.object as? NSPopover === popover, typing != nil, typing?.field == nil else { return }
        commitTyping()
    }
}

/// Where a value is typed. Its history is its own and ends with it: the
/// window's would go on to call a view that is gone.
class ValueTextView: NSTextView {
    var onNothingToUndo: (() -> Void)?
    var onNothingToRedo: (() -> Void)?

    private lazy var ownUndoManager: UndoManager = {
        let manager = UndoManager()
        for name in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
            NotificationCenter.default.addObserver(self, selector: #selector(undidOrRedid), name: name, object: manager)
        }
        return manager
    }()
    override var undoManager: UndoManager? { ownUndoManager }

    /// The Edit menu's. The window has these too, for its own history.
    @objc func undo(_ sender: Any?) {
        if ownUndoManager.canUndo { ownUndoManager.undo() } else { onNothingToUndo?() }
    }
    @objc func redo(_ sender: Any?) {
        if ownUndoManager.canRedo { ownUndoManager.redo() } else { onNothingToRedo?() }
    }

    /// Undo and redo can change the text without saying so.
    @objc private func undidOrRedid(_ notification: Notification) { didChangeText() }
}

/// The field over a cell. Its editor is its own, to see what is pasted before
/// the field takes the line breaks out.
final class ValueField: NSTextField {
    final class Editor: ValueTextView {
        /// Text with line breaks was pasted or dropped: where, and in what.
        var onLines: ((_ lines: String, _ range: NSRange, _ text: String) -> Void)?

        override func paste(_ sender: Any?) { if !takesLines(of: .general) { super.paste(sender) } }
        override func pasteAsPlainText(_ sender: Any?) { if !takesLines(of: .general) { super.pasteAsPlainText(sender) } }
        override func readSelection(from board: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
            takesLines(of: board) || super.readSelection(from: board, type: type)
        }

        private func takesLines(of board: NSPasteboard) -> Bool {
            guard let onLines, let text = board.string(forType: .string), text.contains(where: \.isNewline) else { return false }
            onLines(text, selectedRange(), string)
            return true
        }
    }

    /// Keeps nothing itself: AppKit copies cells without retaining what Swift stores in them.
    private final class Cell: NSTextFieldCell {
        override func fieldEditor(for view: NSView) -> NSTextView? { (view as? ValueField)?.editor }
    }

    let editor: Editor = {
        let editor = Editor()
        editor.isFieldEditor = true
        editor.allowsUndo = true
        return editor
    }()

    override class var cellClass: AnyClass? {
        get { Cell.self }
        set {}
    }
}

extension RowEdits.Value {
    fileprivate var isText: Bool { if case .text = self { true } else { false } }
}

extension NSTextView {
    /// What is typed is what is saved: macOS changes no quotes, dashes or words of it.
    fileprivate func typesPlainly() {
        isAutomaticQuoteSubstitutionEnabled = false
        // It adds a space beside a word that is pasted.
        smartInsertDeleteEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isAutomaticLinkDetectionEnabled = false
        isAutomaticDataDetectionEnabled = false
    }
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
        // What is in it may have been hidden or shown, with its own size as it was.
        row.needsLayout = true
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
    /// Behind a value that was changed.
    var fill: NSColor? { didSet { if fill != oldValue { needsDisplay = true } } }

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

    func show(_ string: String, font: NSFont, color: NSColor, alignment: NSTextAlignment = .left, isGone: Bool = false) {
        let style = NSMutableParagraphStyle()
        style.alignment = alignment
        style.lineBreakMode = .byTruncatingTail
        var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .paragraphStyle: style]
        if isGone { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        text = NSAttributedString(string: string, attributes: attributes)
        lineHeight = Self.lineHeight(for: font)
        setAccessibilityLabel(string)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        if let fill {
            fill.setFill()
            // Not over the lines between cells.
            NSRect(x: 0, y: 0, width: bounds.width - 1, height: bounds.height - 1).fill(using: .sourceOver)
        }
        let rect = NSRect(x: Self.padding.width, y: Self.padding.height,
                          width: max(bounds.width - Self.padding.width * 2, 0), height: lineHeight)
        text.draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
}

/// A column header of the result grid: its title inset like the cells below it, in the grid's font.
/// Its `tag` says that the rows are sorted by it: 1 from the least up, -1 from the most down.
/// It keeps its font and color in the cell's own `font` and `textColor`, never in Swift stored
/// properties: AppKit copies cells with `NSCopyObject`, which does not retain those, and a
/// copy drawn later (the header redraws when the app goes to the background) crashed.
final class GridHeaderCell: NSTableHeaderCell {
    static func font(for font: NSFont) -> NSFont {
        NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
    }

    /// What follows the title of a column with this `tag`.
    static func arrow(_ tag: Int) -> String { tag == 0 ? "" : tag > 0 ? " ▲" : " ▼" }

    override func drawInterior(withFrame cellFrame: NSRect, in controlView: NSView) {
        let style = NSMutableParagraphStyle()
        style.alignment = alignment
        style.lineBreakMode = .byTruncatingTail
        let titleFont = font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        let title = NSAttributedString(
            string: stringValue + Self.arrow(tag),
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
    /// Over the fill, for a row that is new or to be deleted.
    var tint: NSColor?

    override func drawBackground(in dirtyRect: NSRect) {
        fill.setFill()
        bounds.fill()
        if let tint {
            tint.setFill()
            bounds.fill(using: .sourceOver)
        }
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
class ResultTableView: NSTableView {
    var rows: ((IndexSet) -> [[String?]])?
    /// Return, and Delete with Command or without. False when there is nothing to do.
    var onReturnKey: (() -> Bool)?
    var onDeleteKey: (() -> Bool)?
    /// The Edit menu's, with the keyboard in the rows.
    var onUndo: (() -> Void)?
    var onRedo: (() -> Void)?

    /// Over the cell that is being typed in.
    weak var typingField: NSTextField?

    /// A row comes into being when it is first drawn, or scrolled to again,
    /// and would cover the field. Sorted and not added again, the field keeps
    /// the keyboard.
    override func didAdd(_ rowView: NSTableRowView, forRow row: Int) {
        super.didAdd(rowView, forRow: row)
        guard let typingField, typingField.superview === self, subviews.last !== typingField else { return }
        sortSubviews(
            { one, other, _ in
                one is NSTextField ? .orderedDescending : other is NSTextField ? .orderedAscending : .orderedSame
            }, context: nil)
    }

    override func keyDown(with event: NSEvent) {
        if event.modifierFlags.isDisjoint(with: [.command, .control, .option, .shift]) {
            if [36, 76].contains(event.keyCode), onReturnKey?() == true { return }
            if [51, 117].contains(event.keyCode), onDeleteKey?() == true { return }
        }
        super.keyDown(with: event)
    }

    /// Before the menu bar, where Command-Delete deletes a line.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self, event.keyCode == 51,
            event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command, onDeleteKey?() == true {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    @objc func undo(_ sender: Any?) { onUndo?() }
    @objc func redo(_ sender: Any?) { onRedo?() }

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
    @discardableResult
    func letGoOfConnection() -> Task<Void, Never>? {
        if isReading { stopReading(isClosing: true) }
        guard connection != nil else {
            if isConnecting { stopConnecting() }
            return nil
        }
        connection?.cancel()
        running?.cancel()
        let closing = dropConnection()
        whyNotConnected = "Disconnected from the Connections panel; the next run connects again"
        return closing
    }

    @discardableResult
    func stopAdvice(on connection: String, database: String?) -> Task<Void, Never>? {
        guard let advisedPlace, advisedPlace.connection == connection, database == nil || advisedPlace.database == database else { return nil }
        return stopAdvising()
    }
}
