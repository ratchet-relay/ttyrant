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
        if let form = entry.form {
            ForEach(form.groups) { group in
                let items = group.items.filter { applies($0) || $0.condition?.hides == false }
                if !items.isEmpty {
                    Section {
                        ForEach(items) { item in
                            row(item)
                                .disabled(!applies(item))
                                .opacity(applies(item) ? 1 : 0.5)
                        }
                    } header: {
                        if let title = group.title { Text(title) }
                    } footer: {
                        if let description = group.description { Text(description) }
                    }
                }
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

    /// The value, or what stands for one that is not set.
    private func shown(_ field: SettingField) -> String {
        let value = value(field)
        return value.isEmpty ? field.standard : value
    }

    @ViewBuilder private func fieldRow(_ field: SettingField) -> some View {
        switch field.kind {
        case .toggle:
            Toggle(
                field.label,
                isOn: Binding(get: { shown(field) == "true" }, set: { store.set($0 ? "true" : "false", for: field, of: entry) }))
        case .choice(let choices):
            let chosen = choices.first { $0.value == shown(field) } ?? choices.first
            Picker(selection: Binding(get: { chosen?.value ?? "" }, set: { store.set($0, for: field, of: entry) })) {
                ForEach(choices, id: \.value) { Text($0.label).tag($0.value) }
            } label: {
                Text(field.label)
                if let note = chosen?.note { Text(note) }
            }
        case .text, .number, .secret, .file, .combo:
            TypedSettingRow(
                field: field, value: value(field),
                keychainProblem: entry.unreadable.contains(field.id)
                    ? "TTYrant could not read this from the Keychain. Enter it again." : nil
            ) { store.set($0, for: field, of: entry) }
        }
    }
}

extension View {
    /// For where a plugin's settings are: reads its secrets, and has it
    /// say what its status rows show, again once it was restarted.
    func loadsSettings(of entry: PluginStore.Entry?, in store: PluginStore) -> some View {
        task(id: entry?.id) {
            if let entry { await store.loadSecrets(of: entry) }
        }
        .task(id: entry.map { "\($0.id) \($0.canRestart)" }) {
            if let entry { await store.ask(entry) }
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
            // A number and its unit go level with the first line of a long label.
            HStack(alignment: field.unit.isEmpty ? .center : .firstTextBaseline, spacing: 8) {
                Group {
                    if case .combo(let choices) = field.kind {
                        LabeledContent(field.label) {
                            CollationPicker(
                                name: $draft, names: choices.map(\.label), label: field.label, placeholder: placeholder,
                                onCommit: commit, onCancel: { draft = field.shown(value) })
                                .frame(maxWidth: 240)
                                // Its text is in its middle, and the label goes level with that.
                                .alignmentGuide(.firstTextBaseline) { ($0.height + NSFont.systemFont(ofSize: 0).capHeight) / 2 }
                        }
                    } else if field.kind == .secret {
                        SecureField(field.label, text: $draft, prompt: prompt)
                    } else {
                        TextField(field.label, text: $draft, prompt: prompt)
                    }
                }
                .focused($focused)
                .onSubmit(commit)
                .onExitCommand {
                    draft = field.shown(value)
                    focused = false
                }
                .onChange(of: focused) { if !focused { commit() } }
                if !field.unit.isEmpty { Text(field.unit).foregroundStyle(.secondary) }
                if field.kind == .file {
                    Button("Choose…") {
                        let start = value.isEmpty ? field.placeholder : value
                        guard let path = FileChooser.choose(field.label, startingAt: start) else { return }
                        draft = path
                        commit()
                    }
                    .accessibilityLabel("Choose \(field.label)")
                }
                if field.kind == .number, field.step != nil {
                    Stepper(field.label) { step(up: true) } onDecrement: { step(up: false) }
                        .labelsHidden()
                        .alignmentGuide(.firstTextBaseline) { ($0.height + NSFont.systemFont(ofSize: 0).capHeight) / 2 }
                }
            }
            if let note { Text(note).font(.callout).foregroundStyle(.secondary) }
            ProblemText(problem)
        }
        .onAppear { draft = field.shown(value) }
        .onDisappear(perform: commit)
        // What is being typed stays, such as while a secret is read.
        .onChange(of: value) { old, new in if draft == field.shown(old) { draft = field.shown(new) } }
    }

    private var prompt: Text? { placeholder.isEmpty ? nil : Text(placeholder) }

    private var placeholder: String {
        guard case .combo(let choices) = field.kind else { return field.placeholder }
        return field.placeholder.isEmpty ? choices.first?.label ?? "" : field.shown(field.placeholder)
    }

    /// What the choice that is set means.
    private var note: String? {
        guard case .combo(let choices) = field.kind else { return nil }
        let value = value.isEmpty ? field.standard : value
        return (value.isEmpty ? choices.first : choices.first { $0.value == value })?.note
    }

    private func commit() {
        guard draft != field.shown(value) else { return }
        wasEdited = true
        let new = field.tidied(draft, was: value)
        draft = field.shown(new)
        if new != value { onChange(new) }
    }

    private func step(up: Bool) {
        draft = field.stepped(draft, up: up)
        commit()
    }
}

extension SettingField {
    /// A value as the field shows it: a choice of a combo by its label.
    func shown(_ value: String) -> String {
        guard case .combo(let choices) = kind else { return value }
        return choices.first { $0.value == value }?.label ?? value
    }

    /// The number the arrows make of what is typed. An empty field counts from
    /// its placeholder, or starts at 0 or the end of the range nearest to it.
    func stepped(_ typed: String, up: Bool) -> String {
        guard let step else { return typed }
        func held(_ number: Int) -> String { String(min(max(number, range.lowerBound), range.upperBound)) }
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let start = Int(text.isEmpty ? placeholder : text) else { return text.isEmpty ? held(0) : typed }
        let (next, isTooFar) = start.addingReportingOverflow(up ? step : -step)
        return held(isTooFar ? (up ? .max : .min) : next)
    }

    /// What was typed, as it is kept: without the spaces around it, except in
    /// a secret, a choice of a combo by its value, and a number held to the
    /// range. `old` when it is no number.
    func tidied(_ typed: String, was old: String) -> String {
        guard kind != .secret else { return typed }
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        if case .combo(let choices) = kind {
            return (choices.first { $0.value == text } ?? choices.first { $0.label == text })?.value ?? text
        }
        guard kind == .number, !text.isEmpty else { return text }
        guard let number = Int(text) else { return old }
        return String(min(max(number, range.lowerBound), range.upperBound))
    }
}
