import AppKit
import DatabaseDriver
import Observation
import SwiftUI
import TTYrantKit

/// Saving the query of a tab as a view: a new one, which needs a name, or
/// one there is. The statement is shown first.
@MainActor
@Observable
final class ViewSaveModel {
    enum Phase: Equatable {
        /// Reading the view as it is now, or where a new one goes.
        case reading
        case asking
        case connecting
        /// The database has the statement.
        case running
        /// It was asked to stop, and has not said how that went.
        case stopping
    }

    /// The view changed between being shown and being saved.
    private struct Outdated: Error {}

    let tab: ViewTab
    let driver: any DatabaseDriver
    var name = ""
    var isMaterialized: Bool
    private(set) var phase = Phase.asking
    private(set) var failure: String?
    /// The statement the database refused, and where in it it points.
    private var refused: (sql: String, mark: NSRange)?
    /// Set once the user tried to save: a form just opened does not complain.
    private(set) var showsProblems = false
    /// From what the view is to what it will be, when that is not what the tab took it for.
    private(set) var changes = GitDiff()
    /// That names can mean something else in the view than in the tab.
    private(set) var schemaWarning: String?
    /// The view is not what the tab took it for.
    private(set) var isOutdated = false

    private let connection: String
    private var database: String?
    private var schema: String?
    /// Whether the database and the schema are all there is to know of them.
    private var isPlaceKnown = true
    private let query: String
    private let text: String
    /// The view as it was last read, by the tab or here.
    private var current: ViewDefinition?
    @ObservationIgnored private let store: ConnectionStore
    @ObservationIgnored private var task: Task<Void, Never>?
    /// The question, and who gets to a new view.
    @ObservationIgnored var confirm: @MainActor (String, String) -> Bool = { Confirm.ask($0, detail: $1, button: "Create") }
    @ObservationIgnored var onClose: () -> Void = {}
    /// It is saved: the tab as it is from now on.
    @ObservationIgnored var onSaved: (ViewTab) -> Void = { _ in }
    /// The database refused it. The error points into the query, if anywhere.
    @ObservationIgnored var onFailed: (DatabaseError) -> Void = { _ in }

    /// `query` is what the view is made of, and `text` all that is in the
    /// tab.
    init(
        tab: ViewTab, connection: String, database: String?, schema: String?, query: String, text: String,
        driver: any DatabaseDriver, store: ConnectionStore
    ) {
        self.tab = tab
        self.connection = connection
        self.database = database
        self.schema = schema
        self.query = query
        self.text = text
        self.driver = driver
        self.store = store
        isMaterialized = tab.isMaterialized
        // Saving looks whether the view is still that. Only without it is the view read first.
        current = tab.definition
        if tab.name != nil {
            if current == nil { phase = .reading }
        } else if driver.hasSchemas && schema == nil || driver.databaseField != nil && database == nil {
            isPlaceKnown = false
            phase = .reading
        }
    }

    var isNew: Bool { tab.name == nil }
    var canMaterialize: Bool { isNew && driver.template(creating: .materializedView, named: "x") != nil }
    var place: String { ViewTab.sentence(database: database, schema: schema, connection: connection, in: store) }
    var canSave: Bool {
        phase == .asking && (isNew ? isPlaceKnown : current != nil)
    }
    var nameProblem: String? {
        isNew && name.allSatisfy(\.isWhitespace) ? "Name is required." : nil
    }
    /// What saving does.
    var action: String {
        !isNew && isMaterialized ? "Drop and Recreate" : "Save"
    }
    var progress: String? {
        switch phase {
        case .reading: isNew ? "Looking up the schema…" : "Reading the view…"
        case .asking: nil
        case .connecting: "Connecting…"
        case .running: "Saving…"
        case .stopping: "Stopping…"
        }
    }
    private var view: CatalogObject {
        CatalogObject(
            kind: isMaterialized ? .materializedView : .view, schema: schema,
            name: tab.name ?? name.trimmingCharacters(in: .whitespaces))
    }

    /// Where the view itself is not read. The form can be filled in, and saved, meanwhile.
    private func lookUpSchema() {
        guard phase != .reading, let schema, !driver.capabilities.canSetSchema else { return }
        Task { [weak self, store, connection, database] in
            let session = try? await store.withConnection(connection, database: database) { await $0.currentSchema() }
            guard let self, let session else { return }
            schemaWarning = ViewTab.schemaWarning(schema, session: session, driver)
        }
    }

    func readIfNeeded() {
        lookUpSchema()
        guard phase == .reading, task == nil else { return }
        task = Task { isNew ? await readPlace() : await read() }
    }

    /// Where a new one goes when the tab does not know: what the server puts it in.
    private func readPlace() async {
        do {
            let (database, schema) = try await store.withConnection(connection, database: database) {
                (await $0.currentDatabase(), await $0.currentSchema())
            }
            if driver.databaseField != nil { self.database = self.database ?? database }
            if driver.hasSchemas { self.schema = self.schema ?? schema }
            schemaWarning = ViewTab.schemaWarning(self.schema, session: schema, driver)
            isPlaceKnown = true
        } catch {
            guard !Task.isCancelled else { return }
            failure = ConnectionStore.describe(error)
        }
        phase = .asking
    }

    private func read() async {
        let view = view
        do {
            let read = try await store.withConnection(connection, database: database) {
                let read = try await $0.viewDefinition(of: view)
                if !self.driver.capabilities.canSetSchema {
                    self.schemaWarning = ViewTab.schemaWarning(self.schema, session: await $0.currentSchema(), self.driver)
                }
                return read
            }
            current = read
            isOutdated = read != tab.definition
            changes = isOutdated ? GitDiff(from: read.text(driver.dialect), to: text) : GitDiff()
        } catch {
            guard !Task.isCancelled else { return }
            failure = ConnectionStore.describe(error)
        }
        phase = .asking
    }

    func save() {
        guard canSave else { return }
        showsProblems = true
        guard nameProblem == nil else { return }
        phase = .connecting
        failure = nil
        refused = nil
        let (view, current) = (view, current)
        let sql = statement(with: query)
        task = Task {
            do {
                try await store.change(
                    connection, database: database, sql: sql, willSend: { self.phase = .running },
                    check: { connection in
                        if let current, try await connection.viewDefinition(of: view) != current { throw Outdated() }
                        if self.isNew, let warning = try await connection.warning(creating: view) {
                            let goesOn = await Confirm.fromTask {
                                self.task?.isCancelled == false && self.confirm("Create “\(view.name)”?", warning)
                            }
                            guard goesOn else { throw CancellationError() }
                        }
                        // Names in the query mean what they do in the tab.
                        if let schema = self.schema, self.driver.capabilities.canSetSchema { try await connection.setSchema(schema) }
                    })
                var saved = ViewTab(
                    name: view.name, database: database, schema: schema, isMaterialized: view.kind == .materializedView)
                // Done, whether or not this can be read. When it cannot, the
                // next save shows what the view is then.
                saved.definition = try? await store.withConnection(connection, database: database) {
                    try await $0.viewDefinition(of: view)
                }
                onClose()
                onSaved(saved)
            } catch {
                await failed(error)
            }
        }
    }

    /// What saving runs. Nil for a new one without a name or a known place, and for one there is whose definition is not known yet.
    var sql: String? {
        guard isNew ? nameProblem == nil && isPlaceKnown : current != nil else { return nil }
        return statement(with: query)
    }
    /// The lines of the change, colored: those that go by their number in the view as it is, the rest by theirs in the tab.
    var tokens: (old: [Int: [CodeToken]], new: [Int: [CodeToken]]) {
        (DefinitionChanges.tokens(current?.text(driver.dialect) ?? "", driver.dialect), DefinitionChanges.tokens(text, driver.dialect))
    }

    /// Where the database points in `sql`. Nowhere once a new one has another name.
    var mark: NSRange? { refused.flatMap { $0.sql == sql ? $0.mark : nil } }

    private func statement(with query: String) -> String {
        current?.statement(with: query) ?? QueryText.createView(view, as: query, dialect: driver.dialect)
    }

    /// The error with its position in the query, or with none when that is in what goes around it.
    private func inQuery(_ error: DatabaseError) -> DatabaseError {
        let mark = "\u{1}"
        var error = error
        let before = statement(with: mark).unicodeScalars.prefix { String($0) != mark }.count
        // Right after its end is where something was missing.
        error.position = error.position.map { $0 - before }.flatMap { (1...query.unicodeScalars.count + 1).contains($0) ? $0 : nil }
        return error
    }

    private func failed(_ error: any Error) async {
        // Canceled while connecting: the sheet is gone already.
        if phase == .connecting, Task.isCancelled { return }
        // The user said no to a warning, and may choose another name.
        if phase == .connecting, error is CancellationError {
            phase = .asking
            return
        }
        if error is Outdated {
            phase = .reading
            return await read()
        }
        if phase == .stopping, (error as? DatabaseError)?.kind == .canceled { return onClose() }
        failure = ConnectionStore.describe(error)
        phase = .asking
        if let error = error as? DatabaseError {
            let sql = statement(with: query)
            refused = error.position.flatMap { QueryText.mark($0, of: sql, in: sql) }.map { (sql, $0) }
            onFailed(inQuery(error))
        }
    }

    /// Closes the sheet. Once the database has the statement, asks it to
    /// stop and waits to hear how that went.
    func cancel() {
        task?.cancel()
        switch phase {
        case .reading, .asking, .connecting: onClose()
        case .running: phase = .stopping
        case .stopping: break
        }
    }
}

struct ViewSaveSheet: View {
    @Bindable var model: ViewSaveModel
    @FocusState private var nameHasFocus: Bool

    var body: some View {
        Dialog(
            title: model.tab.name.map { "Save the changes to “\($0)”?" } ?? "New View", place: model.place,
            width: .code, outcome: model.failure.map { .failure($0) }, progress: model.progress,
            action: model.action, canAct: model.canSave, canCancel: model.phase != .stopping, act: { save() },
            cancel: { model.cancel() }
        ) {
            if let warning = model.schemaWarning {
                Label(warning + ".", icon: .warning)
                    .foregroundStyle(Color.part(.warning))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if model.isNew { fields } else { notes }
            DialogSQL(sql: model.sql ?? "", dialect: model.driver.dialect, height: model.isOutdated ? 180 : 260, mark: model.mark)
        }
        .onAppear { nameHasFocus = true }
        // Locking the field took the keyboard from it.
        .onChange(of: model.phase == .asking) { _, isAsking in
            if isAsking { Task { nameHasFocus = true } }
        }
    }

    private func save() {
        model.save()
        if model.nameProblem != nil { nameHasFocus = true }
    }

    private var fields: some View {
        DialogFields {
            DialogRow(label: "Name", problem: model.showsProblems ? model.nameProblem : nil) {
                TextField("", text: $model.name)
                    .autocorrectionDisabled()
                    .focused($nameHasFocus)
                    .accessibilityLabel("Name")
            }
            if model.canMaterialize {
                DialogRow(label: "") {
                    Toggle("Materialized", isOn: $model.isMaterialized)
                    DialogNote("Keeps its rows until refreshed.")
                }
            }
        }
    }

    @ViewBuilder private var notes: some View {
        if model.isMaterialized {
            Label(
                "Postgres can't change a materialized view, so this drops and recreates it. Nobody can read it until that is done.",
                icon: .warning)
                .foregroundStyle(Color.part(.warning))
                .fixedSize(horizontal: false, vertical: true)
        }
        if model.isOutdated {
            Label(
                "The view is not what this tab last saw. Saving replaces what it is now, shown here in red.",
                icon: .warning)
                .foregroundStyle(Color.part(.warning))
                .fixedSize(horizontal: false, vertical: true)
            changes
        }
    }

    private var changes: some View {
        let (old, new) = model.tokens
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(model.changes.lines) { line in
                    DiffLineRow(
                        line: line, tokens: line.new.map { new[$0] ?? [] } ?? line.old.map { old[$0] ?? [] },
                        colors: ChromeColors.shared.code, numberWidth: 30, wraps: true)
                }
            }
            .font(.system(.callout, design: .monospaced))
        }
        .frame(height: 180)
        .background(Color.part(.card), in: RoundedRectangle(cornerRadius: 6))
    }
}
