import AppKit
import DatabaseDriver
import Observation
import SwiftUI
import TTYrantKit

/// What the Connections panel can do to a whole table or view once asked.
/// A function or a procedure can only be dropped.
enum TableChange: String, CaseIterable {
    case truncate = "Truncate"
    case drop = "Drop"
    /// Runs a materialized view's query again.
    case refresh = "Refresh Data"

    static func choices(for kind: CatalogObject.Kind) -> [TableChange] {
        switch kind {
        case .table, .foreignTable: [.truncate, .drop]
        case .view: [.drop]
        case .materializedView: [.refresh, .drop]
        case .function, .procedure: [.drop]
        }
    }

    /// Whether something is lost by it, so that the name must be typed.
    var isDestructive: Bool { self != .refresh }

    /// What it is called: a materialized view is a view, and a foreign table a table.
    static func noun(_ kind: CatalogObject.Kind) -> String {
        kind.isRoutine ? kind.rawValue : kind.isView ? "view" : "table"
    }

    /// Its item in the context menu.
    func title(for kind: CatalogObject.Kind) -> String {
        self == .refresh ? "\(rawValue)…" : "\(rawValue) \(Self.noun(kind).capitalized)…"
    }

    /// The words its statement may end with, in the order it takes them.
    func options(of driver: any DatabaseDriver) -> [DriverCapabilities.Option] {
        switch self {
        case .truncate: driver.capabilities.truncateOptions
        case .drop: driver.capabilities.dropOptions
        case .refresh: driver.capabilities.refreshOptions
        }
    }

    /// The statement, with `options` in the order the driver takes them
    /// whatever order they were chosen in.
    func sql(
        _ table: CatalogObject, options chosen: Set<DriverCapabilities.Option>, driver: any DatabaseDriver
    ) -> String {
        var name = QueryText.qualified(table.name, schema: table.schema, in: driver.dialect)
        // Which of those that share the name.
        if driver.capabilities.hasOverloads, let signature = table.signature { name += "(\(signature))" }
        let verb =
            switch self {
            case .truncate: "TRUNCATE TABLE"
            case .drop: "DROP \(table.kind.rawValue.uppercased())"
            case .refresh: "REFRESH \(table.kind.rawValue.uppercased())"
            }
        let words = options(of: driver).filter(chosen.contains).map(\.rawValue)
        return ([verb] + (self == .refresh ? words + [name] : [name] + words)).joined(separator: " ")
    }

    /// What an option does here, for its checkbox.
    func label(_ option: DriverCapabilities.Option, for kind: CatalogObject.Kind) -> String {
        switch (option, self) {
        case (.restartIdentity, _): "Restart the counters of its identity columns"
        case (.cascade, .truncate): "Truncate the tables whose foreign keys point to it too"
        case (.cascade, .drop) where kind.isRoutine: "Drop what depends on it too, such as triggers and views"
        case (.cascade, _):
            kind.isView ? "Drop what depends on it too, such as other views" : "Drop what depends on it too, such as views and foreign keys"
        case (.concurrently, _): "Let it be read meanwhile; needs a unique index"
        }
    }

    func warning(for kind: CatalogObject.Kind) -> String {
        switch self {
        case .truncate: "Every row in it is deleted. This cannot be undone."
        case .drop where kind.isRoutine: "The \(kind.rawValue) is deleted. This cannot be undone."
        case .drop where kind == .view: "The view is deleted. The tables it reads stay as they are. This cannot be undone."
        case .drop where kind == .materializedView:
            "The view, the rows it holds and its indexes are deleted. The tables it reads stay as they are. This cannot be undone."
        case .refresh: "Its query runs again, and what it finds takes the place of the rows it holds. That can take a while."
        case .drop: "The table and every row in it are deleted. This cannot be undone."
        }
    }
}

extension CatalogObject.Kind {
    var isView: Bool { self == .view || self == .materializedView }
}

/// The question asked before a table is truncated, a table, view, function
/// or procedure dropped, or a view refreshed. Nothing that loses something
/// runs until the name is typed.
@MainActor
@Observable
final class TableChangeModel {
    enum Phase: Equatable {
        case asking
        case connecting
        /// The database has the statement.
        case running
        /// It was asked to stop, and has not said how that went.
        case stopping
    }

    let change: TableChange
    let table: CatalogObject
    /// Where the table is, such as `In app.public on Production`.
    let place: String
    let driver: any DatabaseDriver
    var typedName = ""
    var chosen: Set<DriverCapabilities.Option> = []
    private(set) var phase = Phase.asking
    private(set) var failure: String?

    /// Runs the statement, calling back right before it is sent.
    @ObservationIgnored var perform: (_ sql: String, _ willSend: @escaping @MainActor () -> Void) async throws -> Void = { _, _ in }
    @ObservationIgnored var onClose: () -> Void = {}
    @ObservationIgnored private var task: Task<Void, Never>?

    init(change: TableChange, table: CatalogObject, place: String, driver: any DatabaseDriver) {
        self.change = change
        self.table = table
        self.place = place
        self.driver = driver
    }

    /// What it is called in the sheet.
    var noun: String { TableChange.noun(table.kind) }
    /// The name, with the arguments where others may share it.
    var title: String {
        guard driver.capabilities.hasOverloads, let signature = table.signature else { return table.name }
        return "\(table.name)(\(signature))"
    }
    var options: [DriverCapabilities.Option] { change.options(of: driver) }
    var sql: String { change.sql(table, options: chosen, driver: driver) }
    var canRun: Bool { phase == .asking && (!change.isDestructive || typedName == table.name) }
    var question: String {
        change == .refresh ? "Refresh the data of “\(table.name)”?" : "\(change.rawValue) “\(title)”?"
    }

    func binding(_ option: DriverCapabilities.Option) -> Binding<Bool> {
        Binding(
            get: { self.chosen.contains(option) },
            set: { if $0 { self.chosen.insert(option) } else { self.chosen.remove(option) } })
    }

    func run() {
        guard canRun else { return }
        phase = .connecting
        failure = nil
        let sql = sql
        task = Task {
            do {
                try await perform(sql) { self.phase = .running }
                onClose()
            } catch {
                // Canceled while connecting: the sheet is gone already.
                guard phase != .connecting || !Task.isCancelled else { return }
                if phase == .stopping, (error as? DatabaseError)?.kind == .canceled { return onClose() }
                failure = ConnectionStore.describe(error)
                phase = .asking
            }
        }
    }

    /// Closes the sheet. Once the database has the statement, asks it to
    /// stop and waits: it may be done already, and the sheet must not say
    /// that nothing happened when something did.
    func cancel() {
        task?.cancel()
        switch phase {
        case .asking, .connecting: onClose()
        case .running: phase = .stopping
        case .stopping: break
        }
    }
}

struct TableChangeSheet: View {
    @Bindable var model: TableChangeModel
    @FocusState private var nameHasFocus: Bool

    @MainActor
    static func window(_ model: TableChangeModel) -> NSWindow {
        let window = NSWindow(contentViewController: NSHostingController(rootView: TableChangeSheet(model: model).themedDialog()))
        window.styleMask = [.titled]
        return window
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(model.question)
                    .font(.headline)
                Text(model.place)
                    .foregroundStyle(.secondary)
            }
            Text(model.change.warning(for: model.table.kind))
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 14) {
                if !model.options.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(model.options, id: \.self) { option in
                            Toggle(isOn: model.binding(option)) {
                                Text("\(model.change.label(option, for: model.table.kind)) (\(option.rawValue))")
                            }
                        }
                    }
                }

                if model.change.isDestructive {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Type the \(model.noun)'s name to confirm:")
                        TextField("", text: $model.typedName, prompt: Text(verbatim: model.table.name))
                            .textFieldStyle(.roundedBorder)
                            .autocorrectionDisabled()
                            .focused($nameHasFocus)
                            .accessibilityLabel("\(model.noun.capitalized) name")
                    }
                }
            }
            .disabled(model.phase != .asking)

            Text(model.sql)
                .font(.system(.callout, design: .monospaced))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let failure = model.failure {
                Label(failure, icon: .error)
                    .foregroundStyle(Color.dialogPart(.failure))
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
                Button(model.change.rawValue, role: model.change.isDestructive ? .destructive : nil) { model.run() }
                    .accentButton()
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.canRun)
            }
        }
        .padding(20)
        .frame(width: 480)
        .onAppear { nameHasFocus = true }
    }

    private var progress: String? {
        switch model.phase {
        case .asking: nil
        case .connecting: "Connecting…"
        case .running: "Running…"
        case .stopping: "Stopping…"
        }
    }
}
