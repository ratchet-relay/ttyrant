import AppKit
import DatabaseDriver
import Observation
import SwiftUI
import TTYrantKit

/// Asks what a table's copy is called and what it takes along, and makes it.
@MainActor
@Observable
final class TableDuplicateModel {
    enum Phase: Equatable {
        case asking
        case connecting
        /// The database has the statements.
        case running
        /// It was asked to stop, and has not said how that went.
        case stopping
    }

    let table: CatalogObject
    /// Where the table is, such as `In app.public on Production`.
    let place: String
    /// What the copy can take along, in the order it is offered.
    let parts: [TableDuplicate.Part]
    var name: String
    /// Off to start with: a large table is not to be copied by accident.
    var includesRows = false
    var chosen: Set<TableDuplicate.Part> = []
    private(set) var phase = Phase.asking
    private(set) var failure: String?
    /// Set once the user tried to make it: a form just opened does not complain.
    private(set) var showsProblems = false

    /// Makes the copy, calling back right before the first statement is sent.
    @ObservationIgnored var perform: (_ copy: TableDuplicate, _ willSend: @escaping @MainActor () -> Void) async throws -> Void = { _, _ in }
    /// The question, and who gets to the copy.
    @ObservationIgnored var confirm: @MainActor (String, String) -> Bool = { Confirm.ask($0, detail: $1, button: "Duplicate") }
    @ObservationIgnored var onClose: () -> Void = {}
    @ObservationIgnored private var task: Task<Void, Never>?

    /// `taken` is the names beside the table, in lower case.
    init(table: CatalogObject, place: String, parts: [TableDuplicate.Part], taken: Set<String> = []) {
        self.table = table
        self.place = place
        // Not offered, though the drivers can: a copied trigger can go on changing the original, or read its rows.
        self.parts = parts.filter { $0 != .triggers }
        name = TableDuplicate.freeName(for: table.name) { taken.contains($0.lowercased()) }
    }

    /// What will be made: a space at either end of the name is a slip.
    var copy: TableDuplicate {
        .init(name: name.trimmingCharacters(in: .whitespacesAndNewlines), includesRows: includesRows, parts: chosen)
    }
    var canRun: Bool { phase == .asking }
    var nameProblem: String? { copy.name.isEmpty ? "Name is required." : nil }
    var progress: String? {
        switch phase {
        case .asking: nil
        case .connecting: "Connecting…"
        case .running: includesRows ? "Copying…" : "Running…"
        case .stopping: "Stopping…"
        }
    }

    func binding(_ part: TableDuplicate.Part) -> Binding<Bool> {
        Binding(
            get: { self.chosen.contains(part) },
            set: { if $0 { self.chosen.insert(part) } else { self.chosen.remove(part) } })
    }

    /// Asks about a warning, unless the sheet was closed meanwhile.
    func goesOn(despite warning: String) async -> Bool {
        let question = "Duplicate “\(table.name)” as “\(copy.name)”?"
        return await Confirm.fromTask { self.task?.isCancelled == false && self.confirm(question, warning) }
    }

    func run() {
        guard canRun else { return }
        showsProblems = true
        guard nameProblem == nil else { return }
        phase = .connecting
        failure = nil
        let copy = copy
        task = Task {
            do {
                try await perform(copy) { self.phase = .running }
                onClose()
            } catch {
                // Canceled while connecting: the sheet is gone already.
                guard phase != .connecting || !Task.isCancelled else { return }
                if phase == .stopping, error is CancellationError || (error as? DatabaseError)?.kind == .canceled {
                    return onClose()
                }
                // The user said no to a warning, and may choose another name.
                failure = phase == .connecting && error is CancellationError ? nil : ConnectionStore.describe(error)
                phase = .asking
            }
        }
    }

    /// Closes the sheet. Once the database has the statements, asks it to
    /// stop and waits for the unfinished copy to be gone.
    func cancel() {
        task?.cancel()
        switch phase {
        case .asking, .connecting: onClose()
        case .running: phase = .stopping
        case .stopping: break
        }
    }
}

struct TableDuplicateSheet: View {
    @Bindable var model: TableDuplicateModel
    @FocusState private var nameHasFocus: Bool

    var body: some View {
        Dialog(
            title: "Duplicate “\(model.table.name)”", place: model.place, outcome: model.failure.map { .failure($0) },
            progress: model.progress, action: "Duplicate Table", canAct: model.canRun,
            canCancel: model.phase != .stopping, act: { run() }, cancel: { model.cancel() }
        ) {
            DialogFields {
                DialogRow(label: "Name", problem: model.showsProblems ? model.nameProblem : nil) {
                    TextField("", text: $model.name)
                        .autocorrectionDisabled()
                        .focused($nameHasFocus)
                        .accessibilityLabel("Name")
                }
                DialogRow(label: "Also copy") {
                    Toggle("Rows", isOn: $model.includesRows)
                    ForEach(model.parts, id: \.self) { part in
                        Toggle(part.rawValue, isOn: model.binding(part))
                    }
                    DialogNote("Columns, the primary key, constraints and indexes are always copied.")
                    Label("Triggers and permissions will not be copied.", icon: .warning)
                        .font(.callout)
                        .foregroundStyle(Color.part(.warning))
                }
            }
        }
        .onAppear { nameHasFocus = true }
        // Locking the field took the keyboard from it.
        .onChange(of: model.phase == .asking) { _, isAsking in
            if isAsking { Task { nameHasFocus = true } }
        }
    }

    private func run() {
        model.run()
        if model.nameProblem != nil { nameHasFocus = true }
    }
}
