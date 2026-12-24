import AppKit
import DatabaseDriver
import Observation
import SwiftUI
import TTYrantKit

extension ConnectionField.Section: SidebarItem {
    public var id: String { rawValue }

    var title: String {
        switch self {
        case .details: "Connection Details"
        case .ssh: "SSH Tunneling"
        case .ssl: "SSL"
        }
    }

    var icon: Icon {
        switch self {
        case .details: .databaseFilled
        case .ssh: .terminalFilled
        case .ssl: .lockFilled
        }
    }

    var color: Color {
        switch self {
        case .details: .green
        case .ssh: .blue
        case .ssl: .orange
        }
    }

    /// The label of the switch that turns the page on.
    var switchTitle: String {
        switch self {
        case .details, .ssl: ""
        case .ssh: "Use SSH tunnel"
        }
    }

    var note: String? {
        switch self {
        case .details:
            "An optional field left empty means the driver's default, which may come from your environment. A password goes in the Keychain, never in the config file."
        case .ssh:
            "The tunnel is opened with this Mac's ssh, so ~/.ssh/config applies, also to a port or user left empty. The database's host is as the SSH server knows it. Passwords go in the Keychain."
        case .ssl:
            nil
        }
    }
}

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
    var page = ConnectionField.Section.details
    /// Set once the user tried to save or test, so a form just opened does not
    /// complain; from then on problems show until they are fixed.
    var showsProblems = false
    /// The field to put the keyboard in, for the sheet to act on and clear.
    var fieldToFocus: String?
    var isTesting = false
    var testResult: Result<String, TestFailure>?

    struct TestFailure: Error, Equatable {
        let message: String
    }

    @ObservationIgnored var onSave: (SavedConnection, [String: String]) -> Void = { _, _ in }
    @ObservationIgnored var onCancel: () -> Void = {}
    @ObservationIgnored private var test: Task<Void, Never>?
    @ObservationIgnored private var filling: Task<Void, Never>?

    /// For a new connection pass nil; secrets are the ones kept for it.
    init(registry: DriverRegistry, editing: SavedConnection?, secrets: [String: String] = [:], taken: [SavedConnection]) {
        self.registry = registry
        id = editing?.id ?? UUID().uuidString
        isNew = editing == nil
        name = editing?.name ?? SavedConnections.unusedName("New connection", among: taken)
        driverID = editing?.driver ?? registry.drivers.first?.id ?? Drivers.standard
        values = (editing?.values ?? [:]).merging(secrets) { _, secret in secret }
    }

    /// Puts in the secrets kept for the connection once they are read, which
    /// may wait for macOS's prompt. A field typed into meanwhile stays.
    func fillSecrets(_ read: @escaping @MainActor () async throws -> [String: String]) {
        filling = Task { [weak self] in
            do {
                let secrets = try await read()
                guard let self else { return }
                values.merge(secrets.filter { !self.touchedSecrets.contains($0.key) }) { _, secret in secret }
            } catch {
                self?.testResult = .failure(TestFailure(message: ConnectionStore.describe(error)))
            }
        }
    }

    var driver: (any DatabaseDriver)? { registry.driver(driverID) }

    var canSave: Bool { driver != nil }

    /// Stands for the connection's name, which is not a driver's field.
    static let nameField = "connection name"

    var nameProblem: String? {
        name.trimmingCharacters(in: .whitespaces).isEmpty ? "Name is required." : nil
    }

    func problem(_ field: ConnectionField) -> String? { field.problem(in: settings) }

    /// Whether everything is in order. If not, turns to the first field that
    /// is not, and has every problem shown.
    private func validate(name checksName: Bool) -> Bool {
        if checksName, nameProblem != nil {
            page = .details
            fieldToFocus = Self.nameField
        } else if let field = pages.flatMap({ fields(on: $0) }).first(where: { problem($0) != nil }) {
            page = field.section
            fieldToFocus = field.id
        } else {
            return true
        }
        showsProblems = true
        return false
    }

    func binding(_ field: ConnectionField) -> Binding<String> {
        Binding(
            get: { self.values[field.id] ?? "" },
            set: {
                self.values[field.id] = $0
                if field.kind == .secret { self.touchedSecrets.insert(field.id) }
            })
    }

    /// A choice left alone is the first there is.
    func binding(_ field: ConnectionField, choices: [ConnectionField.Choice]) -> Binding<String> {
        let text = binding(field)
        return Binding(
            get: { text.wrappedValue.isEmpty ? choices.first?.value ?? "" : text.wrappedValue },
            set: { text.wrappedValue = $0 })
    }

    /// What the form holds, less the spaces around a pasted host or path. A
    /// password keeps its own.
    var settings: ConnectionSettings {
        let secrets = Set((driver?.connectionFields ?? []).filter { $0.kind == .secret }.map(\.id))
        return ConnectionSettings(Dictionary(uniqueKeysWithValues: values.map { id, value in
            (id, secrets.contains(id) ? value : value.trimmingCharacters(in: .whitespaces))
        }))
    }

    /// The pages the driver has fields for.
    var pages: [ConnectionField.Section] {
        let used = Set((driver?.connectionFields ?? []).map(\.section))
        return ConnectionField.Section.allCases.filter { $0 == .details || used.contains($0) }
    }

    /// The fields to show on a page, with what the others hold. One that
    /// `applies` says no to is dimmed.
    func fields(on page: ConnectionField.Section) -> [ConnectionField] {
        (driver?.connectionFields ?? []).filter { $0.section == page && ($0.condition?.hides != true || applies($0)) }
    }

    func applies(_ field: ConnectionField) -> Bool { settings.meets(field.condition) }

    /// What the choice made in a field means.
    func note(_ field: ConnectionField) -> String? {
        guard case .choice(let choices) = field.kind else { return nil }
        let value = settings[field.id] ?? choices.first?.value
        return choices.first { $0.value == value }?.note
    }

    func isOn(_ page: ConnectionField.Section) -> Binding<Bool> {
        Binding(
            get: { self.settings.isOn(page) },
            set: {
                var settings = self.settings
                settings.setOn(page, $0)
                self.values = settings.values
            })
    }

    /// The connection to save, and the secrets typed for it.
    var result: (SavedConnection, [String: String]) {
        let fields = driver?.connectionFields ?? []
        let secretFields = Set(fields.filter { $0.kind == .secret }.map(\.id))
        // Only what the form has: nothing left over from another driver or an
        // older form. A page that is off keeps its fields for when it is on.
        let shown = Set(fields.map(\.id) + pages.compactMap(\.switchID))
        let connection = SavedConnection(
            id: id, name: name.trimmingCharacters(in: .whitespaces), driver: driverID,
            values: settings.values.filter { shown.contains($0.key) && !secretFields.contains($0.key) && !$0.value.isEmpty })
        let secrets = values.filter { secretFields.contains($0.key) && touchedSecrets.contains($0.key) }
        return (connection, secrets)
    }

    func save() {
        guard canSave, validate(name: true) else { return }
        test?.cancel()
        let (connection, secrets) = result
        onSave(connection, secrets)
    }

    func cancel() {
        test?.cancel()
        onCancel()
    }

    func runTest() {
        guard let driver, !isTesting, validate(name: false) else { return }
        isTesting = true
        testResult = nil
        test = Task { [weak self, filling] in
            await filling?.value
            guard let settings = self?.settings, !Task.isCancelled else { return }
            self?.testResult = nil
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
    @FocusState private var focus: String?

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

            HStack(alignment: .top, spacing: 20) {
                SidebarList(items: model.pages, selection: $model.page)
                    .frame(width: 180)
                ConnectionPage(model: model, page: model.page, focus: $focus)
                    // One size for every page, so the sheet stays put.
                    .frame(maxWidth: .infinity, minHeight: 330, alignment: .topLeading)
            }

            if let result = model.testResult {
                Group {
                    switch result {
                    case .success(let summary):
                        Label(summary, icon: .checkmarkCircleFilled).foregroundStyle(.green)
                    case .failure(let failure):
                        Label(failure.message, icon: .error).foregroundStyle(.red)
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
        .frame(width: 700)
        .onAppear { focus = ConnectionSheetModel.nameField }
        .onChange(of: model.fieldToFocus) {
            guard let field = model.fieldToFocus else { return }
            model.fieldToFocus = nil
            // Once the page it is on is there to take it.
            Task { focus = field }
        }
    }
}

/// One page of the sheet: its switch, its fields and what they are for.
private struct ConnectionPage: View {
    @Bindable var model: ConnectionSheetModel
    let page: ConnectionField.Section
    var focus: FocusState<String?>.Binding

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if page.switchID != nil {
                Toggle(page.switchTitle, isOn: model.isOn(page))
            }
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 10) {
                if page == .details {
                    GridRow {
                        Text("Name").gridColumnAlignment(.trailing)
                        VStack(alignment: .leading, spacing: 4) {
                            TextField("", text: $model.name)
                                .focused(focus, equals: ConnectionSheetModel.nameField)
                                .accessibilityLabel("Name")
                            if model.showsProblems { ProblemText(model.nameProblem) }
                        }
                    }
                    GridRow {
                        Text("Database")
                        Picker("Database", selection: $model.driverID) {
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
                }
                ForEach(model.fields(on: page), id: \.id) { field in
                    GridRow {
                        Text(field.label).gridColumnAlignment(.trailing)
                        VStack(alignment: .leading, spacing: 4) {
                            ConnectionFieldInput(model: model, field: field, focus: focus)
                            if let note = model.note(field) {
                                // As tall for every choice, so nothing moves as it changes.
                                Text(note)
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2, reservesSpace: true)
                            }
                            if model.showsProblems { ProblemText(model.problem(field)) }
                        }
                    }
                    .disabled(!model.applies(field))
                    .opacity(model.applies(field) ? 1 : 0.5)
                }
            }
            .textFieldStyle(.roundedBorder)
            .disabled(!model.settings.isOn(page))
            .opacity(model.settings.isOn(page) ? 1 : 0.5)

            if let note = page.note {
                Text(note)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// What is wrong with a field, under it.
private struct ProblemText: View {
    let problem: String?

    init(_ problem: String?) { self.problem = problem }

    var body: some View {
        if let problem {
            Text(problem).font(.callout).foregroundStyle(.red)
        }
    }
}

private struct ConnectionFieldInput: View {
    let model: ConnectionSheetModel
    let field: ConnectionField
    var focus: FocusState<String?>.Binding

    var body: some View {
        switch field.kind {
        case .text:
            textField
        case .number:
            textField.frame(width: 90)
        case .secret:
            SecureField(field.placeholder, text: model.binding(field))
                .focused(focus, equals: field.id)
                .accessibilityLabel(field.label)
        case .file:
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                textField
                Button("Choose…") { choose() }
                    .accessibilityLabel("Choose \(field.label)")
            }
        case .choice(let choices):
            Picker(field.label, selection: model.binding(field, choices: choices)) {
                ForEach(choices, id: \.value) { Text($0.label).tag($0.value) }
            }
            .labelsHidden()
            .fixedSize()
        }
    }

    private var textField: some View {
        TextField(field.placeholder, text: model.binding(field))
            .focused(focus, equals: field.id)
            .accessibilityLabel(field.label)
    }

    /// Asks for the file, starting where the field, or what it stands for when
    /// empty, says it is.
    private func choose() {
        let panel = NSOpenPanel()
        panel.message = "Choose the \(field.label.lowercased())."
        panel.prompt = "Choose"
        // Keys and certificates live in folders such as ~/.ssh.
        panel.showsHiddenFiles = true
        let path = model.settings.path(field.id) ?? (field.placeholder.replacingOccurrences(of: "such as ", with: "") as NSString).expandingTildeInPath
        let folder = path.hasPrefix("/") ? (path as NSString).deletingLastPathComponent : NSHomeDirectory()
        panel.directoryURL = URL(
            fileURLWithPath: FileManager.default.fileExists(atPath: folder) ? folder : NSHomeDirectory(),
            isDirectory: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        model.binding(field).wrappedValue = (url.path as NSString).abbreviatingWithTildeInPath
    }
}
