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
    /// Whether it still asks which database a new one is for.
    private(set) var isChoosingDriver: Bool
    var name: String {
        didSet { followsHost = isNew && (name.isEmpty || name == suggestedName) }
    }
    /// Whether the host names it: a new one's does until the user types a name.
    private var followsHost: Bool
    var driverID: String {
        didSet { if driverID != oldValue { outcome = nil } }
    }
    /// Every field's value, secret ones included, by field id.
    var values: [String: String] {
        didSet {
            guard values != oldValue else { return }
            outcome = nil
            if followsHost, name != suggestedName { name = suggestedName }
        }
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
    private(set) var isTesting = false
    private(set) var isSaving = false
    /// How the test, or a save that failed, went.
    private(set) var outcome: DialogOutcome?

    /// Saves it and closes the dialog, or throws, and the dialog says why.
    @ObservationIgnored var onSave: (SavedConnection, [String: String]) async throws -> Void = { _, _ in }
    @ObservationIgnored var onCancel: () -> Void = {}
    @ObservationIgnored private var test: Task<Void, Never>?
    @ObservationIgnored private var filling: Task<Void, Never>?
    @ObservationIgnored private let taken: [SavedConnection]

    /// For a new connection pass nil; secrets are the ones kept for it.
    init(registry: DriverRegistry, editing: SavedConnection?, secrets: [String: String] = [:], taken: [SavedConnection]) {
        self.registry = registry
        id = editing?.id ?? UUID().uuidString
        isNew = editing == nil
        self.taken = taken
        isChoosingDriver = editing == nil && registry.drivers.count > 1
        followsHost = editing == nil
        name = editing?.name ?? ""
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
                self?.outcome = .failure(ConnectionStore.describe(error))
            }
        }
    }

    func choose(driver id: String) {
        driverID = id
        isChoosingDriver = false
    }

    var driver: (any DatabaseDriver)? { registry.driver(driverID) }

    var canSave: Bool { driver != nil && !isSaving }

    var progress: String? { isSaving ? "Saving…" : isTesting ? "Connecting…" : nil }

    /// The first field to fill in: a new one's name comes from the host.
    var firstField: String {
        isNew ? driver?.connectionFields.first?.id ?? Self.nameField : Self.nameField
    }

    private static let hostField = "host"

    private var suggestedName: String {
        let host = settings[Self.hostField] ?? ""
        return host.isEmpty ? "" : SavedConnections.unusedName(host, among: taken)
    }

    /// Stands for the connection's name, which is not a driver's field.
    static let nameField = "connection name"

    var nameProblem: String? {
        guard name.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        // The host is what is missing: it brings the name.
        if followsHost, let host = driver?.connectionFields.first(where: { $0.id == Self.hostField }), problem(host) != nil {
            return nil
        }
        return "Name is required."
    }

    func problem(_ field: ConnectionField) -> String? { field.problem(in: settings) }

    /// What the sidebar says about a page.
    func badge(_ page: ConnectionField.Section) -> SidebarBadge? {
        if showsProblems, fields(on: page).contains(where: { problem($0) != nil }) || (page == .details && nameProblem != nil) {
            return .problem
        }
        return page.switchID != nil && settings.isOn(page) ? .on : nil
    }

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
        stopTest()
        let (connection, secrets) = result
        isSaving = true
        outcome = nil
        Task {
            do {
                try await onSave(connection, secrets)
            } catch {
                outcome = .failure(ConnectionStore.describe(error))
            }
            isSaving = false
        }
    }

    /// Stops the test, or closes the dialog when there is none.
    func cancel() {
        guard !isSaving else { return }
        if isTesting { stopTest() } else { onCancel() }
    }

    private func stopTest() {
        test?.cancel()
        isTesting = false
    }

    func runTest() {
        guard let driver, !isTesting, !isSaving, validate(name: false) else { return }
        isTesting = true
        outcome = nil
        test = Task { [weak self, filling] in
            await filling?.value
            guard let settings = self?.settings, !Task.isCancelled else { return }
            let outcome: DialogOutcome
            do {
                outcome = .success(try await ConnectionStore.test(driver, settings))
            } catch {
                outcome = .failure(ConnectionStore.describe(error))
            }
            guard let self, !Task.isCancelled else { return }
            isTesting = false
            self.outcome = outcome
        }
    }
}

/// A new connection's type, then its fields; one being edited has only those.
struct ConnectionSheet: View {
    let model: ConnectionSheetModel

    var body: some View {
        if model.isChoosingDriver {
            DialogChooser(
                title: "New Connection", question: "Which database is it for?",
                choices: model.registry.drivers.map {
                    .init(id: $0.id, title: $0.name, icon: .driver($0.id), color: Color(nsColor: Icon.driverColor($0.id)))
                },
                choose: { model.choose(driver: $0) }, cancel: { model.cancel() })
        } else {
            ConnectionForm(model: model)
        }
    }
}

private struct ConnectionForm: View {
    @Bindable var model: ConnectionSheetModel
    @FocusState private var focus: String?
    /// The field that last had the keyboard, to give it back once the fields
    /// are unlocked.
    @State private var lastFocus: String?

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                SidebarList(items: model.pages, selection: $model.page, badge: { model.badge($0) })
                Spacer(minLength: 0)
            }
            .disabled(model.progress != nil)
            .padding(10)
            .sidebarPanel(width: 220)
            Dialog(
                title: model.isNew ? "New Connection" : "Edit Connection", width: .besideSidebar, minHeight: 370,
                outcome: model.outcome, progress: model.progress, action: model.isNew ? "Add Connection" : "Save Changes",
                canAct: model.canSave, canCancel: !model.isSaving, act: { model.save() }, cancel: { model.cancel() }
            ) {
                ConnectionPage(model: model, page: model.page, focus: $focus)
            } extras: {
                Button("Test") { model.runTest() }
                    .disabled(model.driver == nil)
            }
        }
        // Once the chooser, which had the keyboard, is gone.
        .onAppear { Task { focus = model.firstField } }
        .onChange(of: focus) { if let focus { lastFocus = focus } }
        .onChange(of: model.progress == nil) { _, isUnlocked in
            guard isUnlocked, let lastFocus else { return }
            Task { focus = lastFocus }
        }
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
            DialogFields {
                if page == .details {
                    DialogRow(label: "Name", problem: model.showsProblems ? model.nameProblem : nil) {
                        TextField(model.isNew ? "same as the host" : "", text: $model.name)
                            .focused(focus, equals: ConnectionSheetModel.nameField)
                            .accessibilityLabel("Name")
                    }
                    DialogRow(label: "Type") {
                        Picker("Type", selection: $model.driverID) {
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
                    DialogRow(label: field.label, problem: model.showsProblems ? model.problem(field) : nil) {
                        ConnectionFieldInput(model: model, field: field, focus: focus)
                        if let note = model.note(field) {
                            // As tall for every choice, so nothing moves as it changes.
                            // It can have a link.
                            Text((try? AttributedString(markdown: note)) ?? AttributedString(note))
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .lineLimit(2, reservesSpace: true)
                        }
                    }
                    .disabled(!model.applies(field))
                    .opacity(model.applies(field) ? 1 : 0.5)
                }
            }
            .disabled(!model.settings.isOn(page))
            .opacity(model.settings.isOn(page) ? 1 : 0.5)

            if let note = page.note { DialogNote(note) }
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
        case .combo:
            // No driver declares one.
            textField
        case .choice(let choices):
            Picker(field.label, selection: model.binding(field, choices: choices)) {
                ForEach(choices, id: \.value) { Text($0.label).tag($0.value) }
            }
            .labelsHidden()
            .fixedSize()
        case .toggle:
            Toggle(field.label, isOn: Binding(
                get: { model.binding(field).wrappedValue == "true" },
                set: { model.binding(field).wrappedValue = $0 ? "true" : "" }))
                .labelsHidden()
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
        let start = model.settings[field.id] ?? field.placeholder
        if let path = FileChooser.choose(field.label, startingAt: start) { model.binding(field).wrappedValue = path }
    }
}
