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
    /// Asks on the window where to save. The last is whether the query may go
    /// there; when it may not, the user can choose again.
    var saveAs: @MainActor (Destination, ConnectionStore, NSWindow?, @escaping (SavedQuery) -> Bool) -> SavedQuery? = {
        Self.askSaveAs($0, in: $1, on: $2, accepts: $3)
    }
    /// Asks for a file to open. Any can be chosen: SQL goes by many
    /// extensions, and what is not text is refused when it is read.
    var chooseFile: @MainActor () -> URL? = {
        let panel = NSOpenPanel()
        panel.message = "Choose a SQL file."
        panel.allowsMultipleSelection = false
        return panel.runModal() == .OK ? panel.url : nil
    }
    /// A tab with changes to a table, a view or a function that were not
    /// applied is closing: the name of what it changes.
    /// True to lose them.
    var discardDesign: @MainActor (String) -> Bool = {
        Confirm.ask(
            "Discard the changes to “\($0)”?", detail: "They were not applied to the database.", button: "Discard")
    }
    /// A tab with changed rows that are not saved is closing: the question, and what becomes of them.
    var discardRows: @MainActor (String, String) -> Bool = { Confirm.ask($0, detail: $1, button: "Discard") }
    /// The same, of a macro's tab.
    var discardMacro: @MainActor (String) -> Bool = {
        Confirm.ask("Discard the changes to “\($0)”?", detail: "The macro was not saved with them.", button: "Discard")
    }
    /// The question, and what it would do.
    var replace: @MainActor (String, String) -> Bool = { Confirm.ask($0, detail: $1, button: "Replace") }
    /// The question, and what the new name would do.
    var rename: @MainActor (String, String) -> Bool = { Confirm.ask($0, detail: $1, button: "Rename") }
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

    private static func askSaveAs(
        _ start: Destination, in store: ConnectionStore, on window: NSWindow?, accepts: @escaping (SavedQuery) -> Bool
    ) -> SavedQuery? {
        guard start.connection != nil || !store.saved.connections.isEmpty else {
            Confirm.tell(
                "There is no connection to save it with.",
                detail: "Queries are kept with a saved connection. Make one in the Connections panel first.")
            return nil
        }
        let model = SaveQueryModel(start, store: store)
        model.accepts = accepts
        return DialogSheet.ask(titled: "Save Query As", on: window) { answer in
            model.onDone = answer
            return SaveQuerySheet(model: model)
        }
    }
}
