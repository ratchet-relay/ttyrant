import PluginHost
import SettingFields
import SwiftUI

/// A plugin's settings, drawn from what its manifest declares. They show and
/// can be changed while the plugin is not running; only its status rows and
/// buttons need it, and start it.
struct PluginSettingsRows: View {
    let store: PluginStore
    let entry: PluginStore.Entry

    var body: some View {
        if entry.canRestart {
            Section {
                LabeledContent("Status") {
                    HStack(spacing: 10) {
                        Text(entry.statusText).textSelection(.enabled)
                        Button("Restart") { entry.supervisor?.restart() }
                    }
                }
            }
        }
        if let form = entry.form, !form.items.isEmpty {
            Section {
                ForEach(form.items.filter { applies($0) || $0.condition?.hides == false }) { item in
                    row(item)
                        .disabled(!applies(item))
                        .opacity(applies(item) ? 1 : 0.5)
                }
            }
            .task { await store.loadSecrets(of: entry) }
            // Again once it was restarted.
            .task(id: entry.canRestart) { await store.ask(entry) }
        } else {
            Section {
                Text("\(entry.name) has no settings.").foregroundStyle(.secondary)
            }
        }
    }

    private func applies(_ item: PluginSettings.Item) -> Bool {
        entry.form?.applies(item, in: entry.values) ?? false
    }

    @ViewBuilder private func row(_ item: PluginSettings.Item) -> some View {
        switch item {
        case .field(let field): fieldRow(field)
        case .status(let status): LabeledContent(status.label) { statusText(status) }
        case .button(let button):
            HStack(spacing: 8) {
                // Beside the button: a row below it can be out of sight.
                if let problem = entry.pressProblem, problem.button == button.id {
                    ProblemText(problem.text).textSelection(.enabled)
                }
                Spacer()
                if entry.pressed == button.id { ProgressView().controlSize(.small) }
                Button(button.label) { store.press(button, of: entry) }
                    .disabled(entry.pressed != nil || entry.canRestart)
            }
        }
    }

    @ViewBuilder private func statusText(_ status: PluginSettings.Request) -> some View {
        if entry.canRestart {
            Text("Unknown").foregroundStyle(.secondary)
        } else {
            switch entry.standing {
            case .success(let answers):
                let answer = answers[status.id]
                Text(answer?.text ?? "Unknown")
                    .foregroundStyle(answer?.isProblem == true ? .red : .secondary)
                    .textSelection(.enabled)
            case .failure(let problem):
                Text(problem.text).foregroundStyle(.red).textSelection(.enabled)
            case nil:
                Text(entry.isAsking ? "Checking…" : "Unknown").foregroundStyle(.secondary)
            }
        }
    }

    private func value(_ field: SettingField) -> String {
        (field.kind == .secret ? entry.secrets : entry.values)[field.id] ?? ""
    }

    @ViewBuilder private func fieldRow(_ field: SettingField) -> some View {
        switch field.kind {
        case .toggle:
            Toggle(
                field.label,
                isOn: Binding(get: { value(field) == "true" }, set: { store.set($0 ? "true" : "false", for: field, of: entry) }))
        case .choice(let choices):
            let chosen = choices.first { $0.value == value(field) } ?? choices.first
            Picker(selection: Binding(get: { chosen?.value ?? "" }, set: { store.set($0, for: field, of: entry) })) {
                ForEach(choices, id: \.value) { Text($0.label).tag($0.value) }
            } label: {
                Text(field.label)
                if let note = chosen?.note { Text(note) }
            }
        case .text, .number, .secret, .file:
            TypedSettingRow(
                field: field, value: value(field),
                keychainProblem: entry.unreadable.contains(field.id)
                    ? "TTYrant could not read this from the Keychain. Enter it again." : nil
            ) { store.set($0, for: field, of: entry) }
        }
    }
}

/// A value typed in, taken on Return, on leaving the field or on closing the
/// window. Escape puts back what is set, and a number out of its range
/// becomes the nearest one in it.
private struct TypedSettingRow: View {
    let field: SettingField
    let value: String
    let keychainProblem: String?
    let onChange: (String) -> Void

    @State private var draft = ""
    /// A form just opened does not complain of what is missing.
    @State private var wasEdited = false
    @FocusState private var focused: Bool

    private var problem: String? {
        if let keychainProblem { return keychainProblem }
        return wasEdited || !value.isEmpty ? field.problem(with: value) : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Group {
                    if field.kind == .secret {
                        SecureField(field.label, text: $draft, prompt: prompt)
                    } else {
                        TextField(field.label, text: $draft, prompt: prompt)
                    }
                }
                .focused($focused)
                .onSubmit(commit)
                .onExitCommand {
                    draft = value
                    focused = false
                }
                .onChange(of: focused) { if !focused { commit() } }
                if field.kind == .file {
                    Button("Choose…") {
                        let start = value.isEmpty ? field.placeholder : value
                        guard let path = FileChooser.choose(field.label, startingAt: start) else { return }
                        draft = path
                        commit()
                    }
                    .accessibilityLabel("Choose \(field.label)")
                }
            }
            ProblemText(problem)
        }
        .onAppear { draft = value }
        .onDisappear(perform: commit)
        // What is being typed stays, such as while a secret is read.
        .onChange(of: value) { old, new in if draft == old { draft = new } }
    }

    private var prompt: Text? { field.placeholder.isEmpty ? nil : Text(field.placeholder) }

    private func commit() {
        guard draft != value else { return }
        wasEdited = true
        draft = field.tidied(draft, was: value)
        if draft != value { onChange(draft) }
    }
}

extension SettingField {
    /// What was typed, as it is kept: without the spaces around it, except in
    /// a secret, and a number held to the range. `old` when it is no number.
    func tidied(_ typed: String, was old: String) -> String {
        guard kind != .secret else { return typed }
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard kind == .number, !text.isEmpty else { return text }
        guard let number = Int(text) else { return old }
        return String(min(max(number, range.lowerBound), range.upperBound))
    }
}
