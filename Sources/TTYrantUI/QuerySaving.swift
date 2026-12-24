import AppKit
import DatabaseDriver
import Observation
import TTYrantKit

/// The saved queries, as the Connections panels list them. One for the app,
/// part of its connection store.
@MainActor
@Observable
final class SavedQueryStore {
    struct Place: Hashable {
        var connection: String
        var database: String
    }

    struct NoFolder: LocalizedError {
        var errorDescription: String? { "There is no folder to keep queries in." }
    }

    /// Nil keeps nothing, for tests of other things.
    @ObservationIgnored let files: SavedQueryFiles?
    /// What was found in each place a panel has shown.
    private var listed: [Place: [SavedQuery]] = [:]

    /// Moves a file or a folder to the Trash; tests put it elsewhere.
    @ObservationIgnored var moveToTrash: (URL) throws -> Void = {
        try FileManager.default.trashItem(at: $0, resultingItemURL: nil)
    }

    init(files: SavedQueryFiles?) {
        self.files = files
    }

    func queries(connection: String, database: String?) -> [SavedQuery] {
        listed[Place(connection: connection, database: database ?? ConnectionStore.onlyDatabase)] ?? []
    }

    /// Reads a database's folder again.
    func load(connection: String, database: String?) {
        load(Place(connection: connection, database: database ?? ConnectionStore.onlyDatabase))
    }

    /// Reads again every folder read so far: files may have come or gone in
    /// Finder or an editor.
    func reload() {
        for place in Array(listed.keys) { load(place) }
    }

    private func load(_ place: Place) {
        let found = files?.queries(connection: place.connection, database: place.database) ?? []
        if listed[place] != found { listed[place] = found }
    }

    /// How many a connection has, in all of its databases.
    func count(connection: String) -> Int { files?.count(connection: connection) ?? 0 }

    /// Moves all of a connection's queries to the Trash.
    func trash(connection: String, named name: String) throws {
        try files?.trash(connection: connection, named: name, with: moveToTrash)
        listed = listed.filter { $0.key.connection != connection }
    }

    func exists(_ query: SavedQuery) -> Bool { files?.exists(query) ?? false }

    func text(of query: SavedQuery) throws -> String {
        guard let files else { throw NoFolder() }
        return try files.text(of: query)
    }

    /// The schema it was saved with, if any.
    func schema(of query: SavedQuery) -> String? { files?.schema(of: query) }

    func save(_ text: String, as query: SavedQuery, schema: String? = nil) throws {
        guard let files else { throw NoFolder() }
        try files.save(text, as: query, schema: schema)
        load(connection: query.connection, database: query.database)
    }

    func rename(_ query: SavedQuery, to name: String) throws -> SavedQuery {
        try change(query) { try $0.rename(query, to: name) }
    }

    func duplicate(_ query: SavedQuery) throws -> SavedQuery {
        try change(query) { try $0.duplicate(query) }
    }

    /// Moves its file to the Trash.
    func trash(_ query: SavedQuery) throws {
        try change(query) { try moveToTrash($0.url(query)) }
    }

    /// Lists its folder again after the change, and after one that failed:
    /// the file may be gone.
    private func change<Result>(_ query: SavedQuery, _ change: (SavedQueryFiles) throws -> Result) throws -> Result {
        guard let files else { throw NoFolder() }
        defer { load(connection: query.connection, database: query.database) }
        return try change(files)
    }

    /// Why a query cannot be renamed to this, or nil when it can.
    func problem(renaming query: SavedQuery, to name: String) -> String? {
        if let problem = SavedQuery.problem(withName: name) { return problem }
        return files?.isTaken(name, besides: query) == true ? "Another query here has that name." : nil
    }
}

/// What saving a query tab asks the user. The app puts up alerts; tests answer.
@MainActor
struct QueryPrompts {
    enum Closing { case save, saveAs, dontSave, cancel }

    /// Where Save As starts from: what is nil, the user chooses.
    struct Destination {
        var connection: String?
        var database: String?
        var name: String
    }

    /// An edited tab is closing: its title, and whether it has a file.
    var closing: @MainActor (String, Bool) -> Closing = Self.askClosing
    var saveAs: @MainActor (Destination, ConnectionStore) -> SavedQuery? = Self.askSaveAs
    /// A tab with changes to a table, a view or a function that were not
    /// applied is closing: the name of what it changes.
    /// True to lose them.
    var discardDesign: @MainActor (String) -> Bool = {
        Confirm.ask(
            "Discard the changes to “\($0)”?", detail: "They were not applied to the database.", button: "Discard")
    }
    /// The same, of a macro's tab.
    var discardMacro: @MainActor (String) -> Bool = {
        Confirm.ask("Discard the changes to “\($0)”?", detail: "The macro was not saved with them.", button: "Discard")
    }
    /// The question, and what it would do.
    var replace: @MainActor (String, String) -> Bool = { Confirm.ask($0, detail: $1, button: "Replace") }
    var failed: @MainActor (String, String) -> Void = { Confirm.tell($0, detail: $1) }

    private static func askClosing(_ title: String, hasFile: Bool) -> Closing {
        let alert = NSAlert.ttyrant()
        alert.messageText = hasFile ? "Save the changes to “\(title)”?" : "Save the query in “\(title)”?"
        alert.informativeText = hasFile ? "Its file does not have them yet." : "It has not been saved."
        // On a tab never saved, Save asks for a name: the same as Save As.
        var answers: [Closing] = [.save]
        alert.addButton(withTitle: hasFile ? "Save" : "Save…")
        if hasFile {
            alert.addButton(withTitle: "Save As…")
            answers.append(.saveAs)
        }
        let dontSave = alert.addButton(withTitle: "Don’t Save")
        dontSave.keyEquivalent = "d"
        dontSave.keyEquivalentModifierMask = .command
        answers.append(.dontSave)
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        answers.append(.cancel)
        let index = alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        return answers.indices.contains(index) ? answers[index] : .cancel
    }

    private static func askSaveAs(_ start: Destination, in store: ConnectionStore) -> SavedQuery? {
        guard start.connection != nil || !store.saved.connections.isEmpty else {
            Confirm.tell(
                "There is no connection to save it with.",
                detail: "Queries are kept with a saved connection. Make one in the Connections panel first.")
            return nil
        }
        let form = SaveQueryForm(start, store: store)
        var problem: String?
        while true {
            let alert = NSAlert.ttyrant()
            alert.messageText = "Save the query as"
            alert.informativeText = problem ?? form.place
            alert.accessoryView = form.view
            alert.addButton(withTitle: "Save")
            alert.addButton(withTitle: "Cancel")
            alert.window.initialFirstResponder = form.nameField
            guard alert.runModal() == .alertFirstButtonReturn else { return nil }
            problem = form.problem
            if problem == nil { return form.query }
        }
    }
}

/// The fields of Save As: the name, and the connection and the database when
/// the tab does not say which.
@MainActor
final class SaveQueryForm: NSObject {
    let view: NSView
    let nameField = NSTextField()
    private let connectionPicker = NSPopUpButton()
    private let databaseField = NSComboBox()
    private let start: QueryPrompts.Destination
    private let store: ConnectionStore

    init(_ start: QueryPrompts.Destination, store: ConnectionStore) {
        self.start = start
        self.store = store
        nameField.stringValue = start.name
        var rows: [[NSView]] = [[NSTextField(labelWithString: "Name:"), nameField]]
        if start.connection == nil {
            for connection in store.saved.connections {
                connectionPicker.addItem(withTitle: "")
                // Set on the item: two connections can share a name, and
                // adding a title twice moves it.
                connectionPicker.lastItem?.title = connection.name
                connectionPicker.lastItem?.representedObject = connection.id
            }
            rows.append([NSTextField(labelWithString: "Connection:"), connectionPicker])
        }
        if start.connection == nil || start.database == nil {
            rows.append([NSTextField(labelWithString: "Database:"), databaseField])
        }
        let grid = NSGridView(views: rows)
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        grid.rowSpacing = 8
        for field in [nameField, connectionPicker, databaseField] where field.superview != nil {
            field.widthAnchor.constraint(equalToConstant: 220).isActive = true
        }
        grid.frame = NSRect(origin: .zero, size: grid.fittingSize)
        view = grid
        super.init()
        connectionPicker.target = self
        connectionPicker.action = #selector(connectionPicked)
        connectionPicked()
    }

    private var connection: String? {
        start.connection ?? connectionPicker.selectedItem?.representedObject as? String
    }

    /// Whether the connection's server has databases to choose from. A
    /// connection this build has no driver for is taken to.
    private var hasDatabases: Bool {
        guard let saved = connection.flatMap(store.saved.connection), let driver = store.driver(of: saved) else { return true }
        return driver.databaseField != nil
    }

    @objc private func connectionPicked() {
        databaseField.removeAllItems()
        databaseField.isEnabled = hasDatabases
        databaseField.stringValue = start.database ?? ""
        guard hasDatabases, let connection else { return }
        if case .connected(_, let databases?, _) = store.state(connection) { databaseField.addItems(withObjectValues: databases) }
        if start.database == nil { databaseField.stringValue = store.ownDatabase(of: connection) ?? "" }
    }

    /// Where it goes, when the tab says.
    var place: String {
        guard let connection = start.connection, let database = start.database else {
            return "It is listed under its database in the Connections panel."
        }
        let name = store.saved.connection(connection)?.name ?? "a connection that is gone"
        return database.isEmpty ? "With the queries of \(name)." : "With the queries of \(database) on \(name)."
    }

    var query: SavedQuery {
        SavedQuery(
            connection: connection ?? "",
            database: start.connection != nil && start.database != nil
                ? start.database! : hasDatabases ? Self.trimmed(databaseField) : ConnectionStore.onlyDatabase,
            name: Self.trimmed(nameField))
    }

    var problem: String? {
        if let problem = SavedQuery.problem(withName: query.name) { return problem }
        return hasDatabases && query.database.isEmpty ? "Say which database it is for." : nil
    }

    private static func trimmed(_ field: NSTextField) -> String {
        field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
