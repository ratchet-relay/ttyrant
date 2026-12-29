import AppKit
import DatabaseDriver
import Observation
import SwiftUI
import TTYrantKit

/// Save As: the name, and the connection and the database when the tab does
/// not say which.
@MainActor
@Observable
final class SaveQueryModel {
    var name: String
    var database: String
    private(set) var connection: String?
    /// Set once the user tried to save: a form just opened does not complain.
    private(set) var showsProblems = false

    let asksConnection: Bool
    private let knownDatabase: String?
    private let store: ConnectionStore
    /// Whether the query may go there: it may replace one of that name.
    @ObservationIgnored var accepts: (SavedQuery) -> Bool = { _ in true }
    /// The answer, nil when it was called off.
    @ObservationIgnored var onDone: (SavedQuery?) -> Void = { _ in }

    init(_ start: QueryPrompts.Destination, store: ConnectionStore) {
        self.store = store
        name = start.name
        asksConnection = start.connection == nil
        connection = start.connection ?? store.saved.connections.first?.id
        knownDatabase = start.connection == nil ? nil : start.database
        database = ""
        database = knownDatabase ?? ownDatabase
    }

    var connections: [SavedConnection] { store.saved.connections }

    /// The database goes with the connection: another one starts at its own.
    func choose(_ id: String?) {
        guard id != connection else { return }
        connection = id
        database = ownDatabase
    }

    private var ownDatabase: String { connection.flatMap(store.ownDatabase) ?? "" }

    /// Whether the connection's server has databases to choose from. A
    /// connection this build has no driver for is taken to.
    private var hasDatabases: Bool {
        guard let saved = connection.flatMap(store.saved.connection), let driver = store.driver(of: saved) else { return true }
        return driver.databaseField != nil
    }

    var asksDatabase: Bool { knownDatabase == nil && hasDatabases }

    /// Those to pick from, known only while connected. Others can be typed.
    var databases: [String] {
        guard let connection, case .connected(_, let databases?, _) = store.state(connection) else { return [] }
        return databases
    }

    /// Where it goes, as far as the tab says.
    var place: String {
        guard !asksConnection, let connection else { return "Listed under its database in the Connections panel" }
        let name = store.saved.connection(connection)?.name ?? "a connection that is gone"
        guard let knownDatabase, !knownDatabase.isEmpty else { return "On \(name)" }
        return "In \(knownDatabase) on \(name)"
    }

    var query: SavedQuery {
        SavedQuery(
            connection: connection ?? "",
            database: knownDatabase
                ?? (hasDatabases ? database.trimmingCharacters(in: .whitespacesAndNewlines) : ConnectionStore.onlyDatabase),
            name: name.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    var nameProblem: String? { SavedQuery.problem(withName: query.name) }
    var databaseProblem: String? { asksDatabase && query.database.isEmpty ? "Choose or type a database." : nil }

    func save() {
        showsProblems = true
        guard nameProblem == nil, databaseProblem == nil, accepts(query) else { return }
        onDone(query)
    }

    func cancel() { onDone(nil) }
}

struct SaveQuerySheet: View {
    @Bindable var model: SaveQueryModel
    @FocusState private var nameHasFocus: Bool

    /// A text field's, which is as high: a combo box gives its own 4 points off.
    static let comboBaseline: CGFloat = {
        let field = NSTextField(string: "")
        field.sizeToFit()
        return field.firstBaselineOffsetFromTop
    }()

    var body: some View {
        Dialog(
            title: "Save Query As", place: model.place, action: "Save Query", act: { save() }, cancel: { model.cancel() }
        ) {
            DialogFields {
                DialogRow(label: "Name", problem: model.showsProblems ? model.nameProblem : nil) {
                    TextField("", text: $model.name)
                        .autocorrectionDisabled()
                        .focused($nameHasFocus)
                        .accessibilityLabel("Name")
                }
                if model.asksConnection {
                    DialogRow(label: "Connection") {
                        Picker("Connection", selection: Binding(get: { model.connection }, set: { model.choose($0) })) {
                            ForEach(model.connections) { Text($0.name).tag(Optional($0.id)) }
                        }
                        .labelsHidden()
                    }
                }
                if model.asksDatabase {
                    DialogRow(label: "Database", problem: model.showsProblems ? model.databaseProblem : nil) {
                        CollationPicker(name: $model.database, names: model.databases, label: "Database", placeholder: "")
                            // An AppKit control does not tell SwiftUI where its text is.
                            .alignmentGuide(.firstTextBaseline) { [baseline = Self.comboBaseline] in $0[.top] + baseline }
                    }
                }
            }
        }
        .onAppear { nameHasFocus = true }
    }

    private func save() {
        model.save()
        if model.nameProblem != nil { nameHasFocus = true }
    }
}
