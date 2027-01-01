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
    /// What a new one can be given.
    let options: [ColumnChoices.TableOption]
    /// What is typed or picked for each option, by id; empty is the default.
    private(set) var values: [String: String] = [:]
    private(set) var choices: [String: [ColumnChoices.TableOption.Value]] = [:]
    /// The server did not say what there is to choose from.
    private(set) var hasNoChoices = false
    private(set) var phase = Phase.asking
    private(set) var failure: String?

    /// Runs the statement, calling back right before it is sent.
    @ObservationIgnored var perform:
        (_ name: String, _ options: [String: String], _ willSend: @escaping @MainActor () -> Void) async throws -> Void = { _, _, _ in }
    /// The question, and who gets to a new database.
    @ObservationIgnored var confirm: @MainActor (String, String) -> Bool = { Confirm.ask($0, detail: $1, button: "Create") }
    /// Asks the server what each option can be set to.
    @ObservationIgnored var readChoices: () async throws -> [String: [ColumnChoices.TableOption.Value]] = { [:] }
    @ObservationIgnored var onClose: () -> Void = {}
    @ObservationIgnored private var task: Task<Void, Never>?

    init(change: DatabaseChange, place: String, driver: any DatabaseDriver, isSavedWithConnection: Bool = false) {
        self.change = change
        self.place = place
        self.driver = driver
        self.isSavedWithConnection = change.dropped != nil && isSavedWithConnection
        options = change.dropped == nil ? driver.capabilities.databaseOptions ?? [] : []
    }

    func loadChoices() async {
        guard !options.isEmpty else { return }
        do {
            choices = try await readChoices()
        } catch {
            hasNoChoices = !Task.isCancelled
        }
    }

    /// Sets an option, and what comes with it: a collation brings its
    /// character set. Another option that needs a different value of this one
    /// goes back to the default.
    func set(_ option: String, to value: String) {
        guard values[option, default: ""] != value else { return }
        values[option] = value
        guard let picked = choice(option) else { return }
        for (other, brought) in picked.sets { values[other] = brought }
        for other in options where other.id != option && picked.sets[other.id] == nil {
            if let needed = choice(other.id)?.sets[option], needed != value { values[other.id] = "" }
        }
    }

    private func choice(_ option: String) -> ColumnChoices.TableOption.Value? {
        choices[option]?.first { $0.name == values[option] }
    }

    func binding(_ option: String) -> Binding<String> {
        Binding(get: { self.values[option] ?? "" }, set: { self.set(option, to: $0) })
    }

    /// The options that are set.
    var chosen: [String: String] {
        values.mapValues { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.value.isEmpty }
    }

    /// A new one's: a space at either end is a slip. To confirm, the name
    /// must be exact.
    var name: String { change.dropped == nil ? typedName.trimmingCharacters(in: .whitespacesAndNewlines) : typedName }
    /// The statement; nil without a name, or with one the server would change.
    var sql: String? {
        if let dropped = change.dropped { return driver.statement(droppingDatabase: dropped) }
        return name.isEmpty ? nil : try? driver.statement(creatingDatabase: name, options: chosen)
    }
    /// What is wrong with the name typed so far.
    var nameProblem: String? {
        guard change.dropped == nil, !name.isEmpty else { return nil }
        do {
            _ = try driver.statement(creatingDatabase: name, options: chosen)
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

    /// Asks about a warning, unless the sheet was closed meanwhile.
    func goesOn(despite warning: String) async -> Bool {
        await Confirm.fromTask { self.task?.isCancelled == false && self.confirm("Create “\(self.name)”?", warning) }
    }

    func run() {
        guard canRun else { return }
        phase = .connecting
        failure = nil
        let (name, chosen) = (name, chosen)
        task = Task {
            do {
                try await perform(name, chosen) { self.phase = .running }
                onClose()
            } catch {
                // Canceled while connecting: the sheet is gone already.
                guard phase != .connecting || !Task.isCancelled else { return }
                if phase == .stopping, (error as? DatabaseError)?.kind == .canceled { return onClose() }
                // The user said no to a warning, and may choose another name.
                failure = phase == .connecting && error is CancellationError ? nil : ConnectionStore.describe(error)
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
                    ForEach(model.options, id: \.id) { option in
                        DialogRow(label: option.label) { optionField(option) }
                    }
                }
                if model.hasNoChoices { DialogNote("The server's choices could not be read.") }
            }
            // Its line is kept while there is nothing to show.
            CodeText(sql: model.sql ?? " ", dialect: model.driver.dialect)
                .font(.system(.callout, design: .monospaced))
                .fixedSize(horizontal: false, vertical: true)
        }
        .onAppear { nameHasFocus = true }
        .task { await model.loadChoices() }
        // Locking the field took the keyboard from it.
        .onChange(of: model.phase == .asking) { _, isAsking in
            if isAsking { Task { nameHasFocus = true } }
        }
    }

    @ViewBuilder
    private func optionField(_ option: ColumnChoices.TableOption) -> some View {
        let names = model.choices[option.id, default: []].map(\.name)
        if option.isLongList {
            CollationPicker(name: model.binding(option.id), names: names, label: option.label)
                // An AppKit control does not tell SwiftUI where its text is.
                .alignmentGuide(.firstTextBaseline) { [baseline = SaveQuerySheet.comboBaseline] in $0[.top] + baseline }
        } else {
            Picker(option.label, selection: model.binding(option.id)) {
                Text("Default").tag("")
                if !names.isEmpty { Divider() }
                ForEach(names, id: \.self) { Text(verbatim: $0).tag($0) }
            }
            .labelsHidden()
            .disabled(names.isEmpty)
        }
    }

    private func nameField(prompt: String) -> some View {
        TextField("", text: $model.typedName, prompt: Text(verbatim: prompt))
            .autocorrectionDisabled()
            .focused($nameHasFocus)
            .accessibilityLabel("Database name")
    }
}
