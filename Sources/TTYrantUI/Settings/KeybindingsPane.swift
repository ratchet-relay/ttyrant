import SwiftUI
import TTYrantKit

struct KeybindingsPane: View {
    let store: KeybindingStore
    let query: String
    let openFile: (URL) -> Void

    private var keybindings: Keybindings { store.keybindings }

    private func matches(_ text: String) -> Bool {
        query.isEmpty || text.localizedCaseInsensitiveContains(query)
    }

    private var groups: [(title: String, actions: [ActionID])] {
        ActionID.groups
            .map { group in
                (group.title, group.actions.filter { matches($0.title) || matches(group.title) })
            }
            .filter { !$0.1.isEmpty }
    }

    var body: some View {
        let sends = keybindings.sendBindings.filter { matches($0.text) || matches("text") }
        let commands = keybindings.commandBindings.filter { matches($0.command.command) || matches("command") }
        SettingsPage(section: .keybindings, showsHeader: query.isEmpty) {
            if !keybindings.problems.isEmpty {
                Section("Skipped Entries in the File") {
                    ForEach(keybindings.problems, id: \.self) { problem in
                        Label(problem, systemImage: "exclamationmark.triangle.fill")
                            .symbolRenderingMode(.multicolor)
                    }
                }
            }

            ForEach(groups, id: \.title) { group in
                Section(group.title) {
                    ForEach(group.actions, id: \.self) { action in
                        LabeledContent(action.title) {
                            if !keybindings.isDefault(action) {
                                Button {
                                    store.edit { $0.reset(action) }
                                } label: {
                                    Image(systemName: "arrow.uturn.backward.circle")
                                }
                                .buttonStyle(.borderless)
                                .help("Restore the default shortcut")
                            }
                            ChordField(chord: keybindings.chord(for: action)) { chord in
                                store.edit { $0.setChord(chord, for: action) }
                            }
                        }
                    }
                }
            }

            if query.isEmpty || !sends.isEmpty {
                Section {
                    ForEach(sends, id: \.chord) { binding in
                        SendTextRow(store: store, chord: binding.chord, text: binding.text)
                    }
                    if query.isEmpty {
                        LabeledContent("New text shortcut") {
                            ChordField(chord: nil, placeholder: "Record Shortcut") { chord in
                                guard let chord else { return }
                                store.edit { $0.setSendText("", for: chord) }
                            }
                        }
                    }
                } header: {
                    Text("Text Shortcuts")
                } footer: {
                    Text("A text shortcut types into the terminal. Write \\n for Return, \\t for Tab and \\e for Escape.")
                }
            }

            if query.isEmpty || !commands.isEmpty {
                Section {
                    ForEach(commands, id: \.chord) { binding in
                        CommandRow(store: store, chord: binding.chord, command: binding.command)
                    }
                    if query.isEmpty {
                        LabeledContent("New command shortcut") {
                            ChordField(chord: nil, placeholder: "Record Shortcut") { chord in
                                guard let chord else { return }
                                store.edit { $0.setCommand(ShellCommand(""), for: chord) }
                            }
                        }
                    }
                } header: {
                    Text("Command Shortcuts")
                } footer: {
                    Text("A command shortcut runs a shell command from the active pane's folder. In the background, only a failure is shown; in a new tab or split, the command is typed into the new pane's shell.")
                }
            }

            if query.isEmpty {
                Section {
                    HStack {
                        Button("Open Keybindings File") {
                            store.ensureFileExists()
                            openFile(KeybindingStore.fileURL)
                        }
                        Spacer()
                        Button("Restore Defaults") { store.edit { $0.resetAll() } }
                            .disabled(keybindings.userEntries.isEmpty)
                    }
                }
            }
        }
    }
}

private struct SendTextRow: View {
    let store: KeybindingStore
    let chord: KeyChord
    let text: String

    @State private var draft = ""
    @FocusState private var focused: Bool

    var body: some View {
        HStack {
            TextField("Text", text: $draft, prompt: Text("Text to type"))
                .labelsHidden()
                .font(.body.monospaced())
                .focused($focused)
                .onSubmit(commit)
                .onChange(of: focused) { if !focused { commit() } }
            ChordField(chord: chord) { recorded in
                guard let recorded, recorded != chord else { return }
                store.edit {
                    $0.removeBinding(chord)
                    $0.setSendText(text, for: recorded)
                }
            }
            Button {
                store.edit { $0.removeBinding(chord) }
            } label: {
                Image(systemName: "minus.circle.fill")
            }
            .buttonStyle(.borderless)
            .help("Remove this shortcut")
        }
        .onAppear { draft = SendText.escaped(text) }
        .onChange(of: text) { draft = SendText.escaped(text) }
    }

    private func commit() {
        let typed = SendText.unescaped(draft)
        guard typed != text else { return }
        store.edit { $0.setSendText(typed, for: chord) }
    }
}

private struct CommandRow: View {
    let store: KeybindingStore
    let chord: KeyChord
    let command: ShellCommand

    @State private var draft = ""
    @FocusState private var focused: Bool

    var body: some View {
        HStack {
            TextField("Command", text: $draft, prompt: Text("Command to run"))
                .labelsHidden()
                .font(.body.monospaced())
                .focused($focused)
                .onSubmit(commit)
                .onChange(of: focused) { if !focused { commit() } }
            Picker("Where", selection: Binding(
                get: { command.place },
                set: { place in store.edit { $0.setCommand(ShellCommand(command.command, in: place), for: chord) } }
            )) {
                ForEach(ShellCommand.Place.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .labelsHidden()
            .fixedSize()
            ChordField(chord: chord) { recorded in
                guard let recorded, recorded != chord else { return }
                store.edit {
                    $0.removeBinding(chord)
                    $0.setCommand(command, for: recorded)
                }
            }
            Button {
                store.edit { $0.removeBinding(chord) }
            } label: {
                Image(systemName: "minus.circle.fill")
            }
            .buttonStyle(.borderless)
            .help("Remove this shortcut")
        }
        .onAppear { draft = command.command }
        .onChange(of: command) { draft = command.command }
    }

    private func commit() {
        guard draft != command.command else { return }
        store.edit { $0.setCommand(ShellCommand(draft, in: command.place), for: chord) }
    }
}
