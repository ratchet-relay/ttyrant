import AppKit
import DatabaseDriver
import Observation
import SwiftUI
import TTYrantKit

/// What the connection sheet holds: a new connection, or a copy of a saved
/// one being edited. Its fields are the driver's.
@MainActor
@Observable
final class ConnectionSheetModel {
    let registry: DriverRegistry
    /// The saved connection's id, or a new one's.
    let id: String
    let isNew: Bool
    var name: String
    var driverID: String {
        didSet { if driverID != oldValue { testResult = nil } }
    }
    /// Every field's value, secret ones included, by field id.
    var values: [String: String] {
        didSet { if values != oldValue { testResult = nil } }
    }
    /// The secret fields the user typed into, so one left alone keeps what
    /// the Keychain has.
    var touchedSecrets: Set<String> = []
    var isTesting = false
    var testResult: Result<String, TestFailure>?

    struct TestFailure: Error, Equatable {
        let message: String
    }

    @ObservationIgnored var onSave: (SavedConnection, [String: String]) -> Void = { _, _ in }
    @ObservationIgnored var onCancel: () -> Void = {}
    @ObservationIgnored private var test: Task<Void, Never>?

    /// For a new connection pass nil; secrets are the ones kept for it.
    init(registry: DriverRegistry, editing: SavedConnection?, secrets: [String: String] = [:], taken: [SavedConnection]) {
        self.registry = registry
        id = editing?.id ?? UUID().uuidString
        isNew = editing == nil
        name = editing?.name ?? SavedConnections.unusedName("New connection", among: taken)
        driverID = editing?.driver ?? registry.drivers.first?.id ?? Drivers.standard
        values = (editing?.values ?? [:]).merging(secrets) { _, secret in secret }
    }

    var driver: (any DatabaseDriver)? { registry.driver(driverID) }

    var canSave: Bool { !name.trimmingCharacters(in: .whitespaces).isEmpty && driver != nil }

    func binding(_ field: ConnectionField) -> Binding<String> {
        Binding(
            get: { self.values[field.id] ?? "" },
            set: {
                self.values[field.id] = $0
                if field.kind == .secret { self.touchedSecrets.insert(field.id) }
            })
    }

    var settings: ConnectionSettings { ConnectionSettings(values) }

    /// The connection to save, and the secrets typed for it.
    var result: (SavedConnection, [String: String]) {
        let fields = driver?.connectionFields ?? []
        let secretFields = Set(fields.filter { $0.kind == .secret }.map(\.id))
        // Only what the form shows: nothing left over from another driver or an older form.
        let shown = Set(fields.map(\.id))
        let connection = SavedConnection(
            id: id, name: name.trimmingCharacters(in: .whitespaces), driver: driverID,
            values: values.filter { shown.contains($0.key) && !secretFields.contains($0.key) && !$0.value.isEmpty })
        let secrets = values.filter { secretFields.contains($0.key) && touchedSecrets.contains($0.key) }
        return (connection, secrets)
    }

    func save() {
        guard canSave else { return }
        test?.cancel()
        let (connection, secrets) = result
        onSave(connection, secrets)
    }

    func cancel() {
        test?.cancel()
        onCancel()
    }

    func runTest() {
        guard let driver, !isTesting else { return }
        isTesting = true
        testResult = nil
        let settings = settings
        test = Task { [weak self] in
            let outcome: Result<String, TestFailure>
            do {
                outcome = .success(try await ConnectionStore.test(driver, settings))
            } catch {
                outcome = .failure(TestFailure(message: ConnectionStore.describe(error)))
            }
            guard let self, !Task.isCancelled else { return }
            isTesting = false
            testResult = outcome
        }
    }
}

struct ConnectionSheet: View {
    @Bindable var model: ConnectionSheetModel
    @FocusState private var nameHasFocus: Bool

    @MainActor
    static func window(_ model: ConnectionSheetModel) -> NSWindow {
        let window = NSWindow(contentViewController: NSHostingController(rootView: ConnectionSheet(model: model)))
        window.styleMask = [.titled]
        return window
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(model.isNew ? "New Connection" : "Edit Connection")
                .font(.headline)

            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 10) {
                GridRow {
                    Text("Name").gridColumnAlignment(.trailing)
                    TextField("", text: $model.name)
                        .focused($nameHasFocus)
                }
                GridRow {
                    Text("Database")
                    Picker("", selection: $model.driverID) {
                        ForEach(model.registry.drivers, id: \.id) { driver in
                            Text(driver.name).tag(driver.id)
                        }
                        if model.driver == nil {
                            Text("\(model.driverID) (unavailable)").tag(model.driverID)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                Divider().gridCellColumns(2)
                ForEach(model.driver?.connectionFields ?? [], id: \.id) { field in
                    GridRow {
                        Text(field.label)
                        if field.kind == .secret {
                            SecureField(field.placeholder, text: model.binding(field))
                        } else {
                            TextField(field.placeholder, text: model.binding(field))
                        }
                    }
                }
            }
            .textFieldStyle(.roundedBorder)

            Text("A field left empty means the driver's default, which may come from your environment. A password goes in the Keychain, never in the config file.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let result = model.testResult {
                Group {
                    switch result {
                    case .success(let summary):
                        Label(summary, systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    case .failure(let failure):
                        Label(failure.message, systemImage: "xmark.octagon.fill").foregroundStyle(.red)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            }

            HStack {
                Button("Test") { model.runTest() }
                    .disabled(model.isTesting || model.driver == nil)
                if model.isTesting { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { model.cancel() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") { model.save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.canSave)
            }
        }
        .padding(20)
        .frame(width: 480)
        .onAppear { nameHasFocus = true }
    }
}
