import AppKit
import DatabaseDriver
import Observation
import SwiftUI
import TTYrantKit

/// Saving the query of a tab as a view: a new one, which needs a name, or
/// one there is, whose changes are shown first.
@MainActor
@Observable
final class ViewSaveModel {
    enum Phase: Equatable {
        /// Reading the view as it is now.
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
    /// From what the view is to what it will be.
    private(set) var changes = GitDiff()
    /// The view is not what the tab took it for.
    private(set) var isOutdated = false

    private let connection: String
    private let database: String?
    private let schema: String?
    private let query: String
    private let text: String
    private let savedText: String
    /// The view as it was last read here.
    @ObservationIgnored private var current: ViewDefinition?
    @ObservationIgnored private let store: ConnectionStore
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored var onClose: () -> Void = {}
    /// It is saved: the tab as it is from now on.
    @ObservationIgnored var onSaved: (ViewTab) -> Void = { _ in }

    /// `query` is what the view is made of, and `text` all that is in the
    /// tab, which `savedText` is what there was to start with.
    init(
        tab: ViewTab, connection: String, database: String?, schema: String?, query: String, text: String,
        savedText: String, driver: any DatabaseDriver, store: ConnectionStore
    ) {
        self.tab = tab
        self.connection = connection
        self.database = database
        self.schema = schema
        self.query = query
        self.text = text
        self.savedText = savedText
        self.driver = driver
        self.store = store
        isMaterialized = tab.isMaterialized
        if tab.name != nil { phase = .reading }
    }

    var isNew: Bool { tab.name == nil }
    var canMaterialize: Bool { isNew && driver.template(creating: .materializedView, named: "x") != nil }
    var place: String { ViewTab.sentence(database: database, schema: schema, connection: connection, in: store) }
    var canSave: Bool {
        phase == .asking && (isNew ? !name.allSatisfy(\.isWhitespace) : current != nil)
    }
    private var view: CatalogObject {
        CatalogObject(
            kind: isNew && isMaterialized ? .materializedView : .view, schema: schema,
            name: tab.name ?? name.trimmingCharacters(in: .whitespaces))
    }

    func readIfNeeded() {
        guard phase == .reading, task == nil else { return }
        task = Task { await read() }
    }

    private func read() async {
        let view = view
        do {
            let read = try await store.withConnection(connection, database: database) { try await $0.viewDefinition(of: view) }
            current = read
            isOutdated = read != tab.definition
            // The user's own text, as last saved, reads better than what the
            // server made of it: that is for when it is news.
            changes = GitDiff(from: isOutdated ? SQLFormatter.format(read.query, dialect: driver.dialect) : savedText, to: text)
        } catch {
            guard !Task.isCancelled else { return }
            failure = ConnectionStore.describe(error)
        }
        phase = .asking
    }

    func save() {
        guard canSave else { return }
        phase = .connecting
        failure = nil
        let (view, current) = (view, current)
        let sql = current?.statement(with: query) ?? QueryText.createView(view, as: query, dialect: driver.dialect)
        task = Task {
            do {
                try await store.change(
                    connection, database: database, sql: sql, willSend: { self.phase = .running },
                    check: { connection in
                        if let current, try await connection.viewDefinition(of: view) != current { throw Outdated() }
                        // Names in the query mean what they do in the tab.
                        if let schema = self.schema { try await connection.setSchema(schema) }
                    })
                var saved = ViewTab(
                    name: view.name, database: database, schema: schema, isMaterialized: view.kind == .materializedView)
                // Done, whether or not this can be read. When it cannot, the
                // next save shows what the view is then.
                if view.kind == .view {
                    saved.definition = try? await store.withConnection(connection, database: database) {
                        try await $0.viewDefinition(of: view)
                    }
                }
                onClose()
                onSaved(saved)
            } catch {
                await failed(error)
            }
        }
    }

    private func failed(_ error: any Error) async {
        // Canceled while connecting: the sheet is gone already.
        if phase == .connecting, Task.isCancelled { return }
        if error is Outdated {
            phase = .reading
            return await read()
        }
        if phase == .stopping, (error as? DatabaseError)?.kind == .canceled { return onClose() }
        failure = ConnectionStore.describe(error)
        phase = .asking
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

    @MainActor
    static func window(_ model: ViewSaveModel) -> NSWindow {
        let window = NSWindow(contentViewController: NSHostingController(rootView: ViewSaveSheet(model: model)))
        window.styleMask = [.titled]
        return window
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(model.tab.name.map { "Save the changes to “\($0)”?" } ?? "Save as a new view").font(.headline)
                Text(model.place).foregroundStyle(.secondary)
            }
            if model.isNew { fields } else { changes }
            if let failure = model.failure {
                Label(failure, icon: .error)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            HStack {
                if let progress {
                    ProgressView().controlSize(.small)
                    Text(progress).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel") { model.cancel() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(model.phase == .stopping)
                Button("Save") { model.save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.canSave)
            }
        }
        .padding(20)
        .frame(width: model.isNew ? 400 : 640)
        .onAppear { nameHasFocus = true }
    }

    private var fields: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("Name", text: $model.name, prompt: Text("Name"))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                .focused($nameHasFocus)
                .accessibilityLabel("View name")
            if model.canMaterialize {
                Toggle("Materialized: keeps its rows until refreshed", isOn: $model.isMaterialized)
            }
        }
        .disabled(model.phase != .asking)
    }

    @ViewBuilder private var changes: some View {
        if model.isOutdated {
            Label(
                "The view is not what this tab last saw. Saving replaces what it is now, shown here in red.",
                icon: .warning)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(model.changes.lines) { line in
                    DiffLineRow(line: line, tokens: nil, colors: CodeColors(Appearance()), numberWidth: 30, wraps: true)
                }
            }
            .font(.system(.callout, design: .monospaced))
        }
        .frame(height: 260)
        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
    }

    private var progress: String? {
        switch model.phase {
        case .reading: "Reading the view…"
        case .asking: nil
        case .connecting: "Connecting…"
        case .running: "Saving…"
        case .stopping: "Stopping…"
        }
    }
}
