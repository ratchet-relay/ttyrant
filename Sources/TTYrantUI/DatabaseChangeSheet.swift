import DatabaseDriver
import Observation
import SwiftUI

/// What the Connections panel can do to a server's databases.
enum DatabaseChange: Equatable {
    case create
    case drop(String)

    /// The database that goes; nil when one is made.
    var dropped: String? {
        if case .drop(let name) = self { name } else { nil }
    }
    var title: String { dropped == nil ? "New Database" : "Drop Database" }
}

/// Asks what a new database is called and makes it, or asks for the name of
/// one there is before dropping it.
@MainActor
@Observable
final class DatabaseChangeModel {
    enum Phase: Equatable {
        case asking
        case connecting
        /// The server has the statement.
        case running
        /// It was asked to stop, and has not said how that went.
        case stopping
    }

    let change: DatabaseChange
    /// Where the database is, such as `On Production`.
    let place: String
    let driver: any DatabaseDriver
    /// Whether the connection's settings name the database that goes.
    let isSavedWithConnection: Bool
    var typedName = ""
    private(set) var phase = Phase.asking
    private(set) var failure: String?

    /// Runs the statement, calling back right before it is sent.
    @ObservationIgnored var perform: (_ name: String, _ willSend: @escaping @MainActor () -> Void) async throws -> Void = { _, _ in }
    @ObservationIgnored var onClose: () -> Void = {}
    @ObservationIgnored private var task: Task<Void, Never>?

    init(change: DatabaseChange, place: String, driver: any DatabaseDriver, isSavedWithConnection: Bool = false) {
        self.change = change
        self.place = place
        self.driver = driver
        self.isSavedWithConnection = change.dropped != nil && isSavedWithConnection
    }

    /// A new one's: a space at either end is a slip. To confirm, the name
    /// must be exact.
    var name: String { change.dropped == nil ? typedName.trimmingCharacters(in: .whitespacesAndNewlines) : typedName }
    /// The statement; nil without a name, or with one the server would change.
    var sql: String? {
        if let dropped = change.dropped { return driver.statement(droppingDatabase: dropped) }
        return name.isEmpty ? nil : try? driver.statement(creatingDatabase: name)
    }
    /// What is wrong with the name typed so far.
    var nameProblem: String? {
        guard change.dropped == nil, !name.isEmpty else { return nil }
        do {
            _ = try driver.statement(creatingDatabase: name)
            return nil
        } catch {
            return ConnectionStore.describe(error)
        }
    }
    var canRun: Bool { phase == .asking && (change.dropped.map { $0 == name } ?? (sql != nil)) }
    var progress: String? {
        switch phase {
        case .asking: nil
        case .connecting: "Connecting…"
        case .running: "Running…"
        case .stopping: "Stopping…"
        }
    }

    func run() {
        guard canRun else { return }
        phase = .connecting
        failure = nil
        let name = name
        task = Task {
            do {
                try await perform(name) { self.phase = .running }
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

    /// Closes the sheet. Once the server has the statement, asks it to stop
    /// and waits: it may be done already.
    func cancel() {
        task?.cancel()
        switch phase {
        case .asking, .connecting: onClose()
        case .running: phase = .stopping
        case .stopping: break
        }
    }
}

struct DatabaseChangeSheet: View {
    @Bindable var model: DatabaseChangeModel
    @FocusState private var nameHasFocus: Bool

    var body: some View {
        Dialog(
            title: model.change.dropped.map { "Drop “\($0)”?" } ?? "New database", place: model.place,
            outcome: model.failure.map { .failure($0) }, progress: model.progress,
            action: model.change.dropped == nil ? "Create" : "Drop", canAct: model.canRun,
            canCancel: model.phase != .stopping, act: { model.run() }, cancel: { model.cancel() }
        ) {
            if let dropped = model.change.dropped {
                Text("The database and everything in it are deleted. This cannot be undone.")
                    .fixedSize(horizontal: false, vertical: true)
                DialogNote("Query tabs on it are disconnected first, and lose what they have not committed.")
                if model.isSavedWithConnection {
                    DialogNote("This connection is set to open it, and will not connect again until you edit it to name another.")
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("Type the database's name to confirm:")
                    nameField(prompt: dropped).textFieldStyle(.roundedBorder)
                }
            } else {
                DialogFields {
                    DialogRow(label: "Name", problem: model.nameProblem) { nameField(prompt: "") }
                }
            }
            // Its line is kept while there is nothing to show.
            Text(model.sql ?? " ")
                .font(.system(.callout, design: .monospaced))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .onAppear { nameHasFocus = true }
        // Locking the field took the keyboard from it.
        .onChange(of: model.phase == .asking) { _, isAsking in
            if isAsking { Task { nameHasFocus = true } }
        }
    }

    private func nameField(prompt: String) -> some View {
        TextField("", text: $model.typedName, prompt: Text(verbatim: prompt))
            .autocorrectionDisabled()
            .focused($nameHasFocus)
            .accessibilityLabel("Database name")
    }
}
