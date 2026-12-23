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
    let includesRows: Bool
    /// Where the table is, such as `In app.public on Production`.
    let place: String
    /// What the copy can take along, in the order it is offered.
    let parts: [TableDuplicate.Part]
    var name: String
    var chosen: Set<TableDuplicate.Part> = []
    private(set) var phase = Phase.asking
    private(set) var failure: String?

    /// Makes the copy, calling back right before the first statement is sent.
    @ObservationIgnored var perform: (_ copy: TableDuplicate, _ willSend: @escaping @MainActor () -> Void) async throws -> Void = { _, _ in }
    @ObservationIgnored var onClose: () -> Void = {}
    @ObservationIgnored private var task: Task<Void, Never>?

    /// `taken` is the names beside the table, in lower case.
    init(table: CatalogObject, includesRows: Bool, place: String, parts: [TableDuplicate.Part], taken: Set<String> = []) {
        self.table = table
        self.includesRows = includesRows
        self.place = place
        self.parts = parts
        name = TableDuplicate.freeName(for: table.name) { taken.contains($0.lowercased()) }
    }

    /// What will be made: a space at either end of the name is a slip.
    var copy: TableDuplicate {
        .init(name: name.trimmingCharacters(in: .whitespacesAndNewlines), includesRows: includesRows, parts: chosen)
    }
    var canRun: Bool { phase == .asking && !copy.name.isEmpty }

    func binding(_ part: TableDuplicate.Part) -> Binding<Bool> {
        Binding(
            get: { self.chosen.contains(part) },
            set: { if $0 { self.chosen.insert(part) } else { self.chosen.remove(part) } })
    }

    func run() {
        guard canRun else { return }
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
                failure = ConnectionStore.describe(error)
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

    @MainActor
    static func window(_ model: TableDuplicateModel) -> NSWindow {
        let window = NSWindow(contentViewController: NSHostingController(rootView: TableDuplicateSheet(model: model)))
        window.styleMask = [.titled]
        return window
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Duplicate “\(model.table.name)”")
                    .font(.headline)
                Text(model.place)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Name of the copy:")
                    TextField("", text: $model.name)
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled()
                        .focused($nameHasFocus)
                        .accessibilityLabel("Name of the copy")
                }
                Text(
                    model.includesRows
                        ? "The copy has the table’s columns, primary key, constraints, indexes and rows."
                        : "The copy has the table’s columns, primary key, constraints and indexes, and no rows."
                )
                .fixedSize(horizontal: false, vertical: true)
                if !model.parts.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Copy these too:")
                        ForEach(model.parts, id: \.self) { part in
                            Toggle(part.rawValue, isOn: model.binding(part))
                        }
                    }
                }
            }
            .disabled(model.phase != .asking)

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
                Button("Duplicate") { model.run() }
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
        case .running: model.includesRows ? "Copying…" : "Running…"
        case .stopping: "Stopping…"
        }
    }
}
