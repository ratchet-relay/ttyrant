import SwiftUI
import TTYrantKit

/// A row of the page, for placing a conflict under the row that caused it.
private enum ShortcutRow: Hashable {
    case action(ActionID)
    case custom(KeyChord)
    case newCustom
}

/// A recorded shortcut that some other binding already has, waiting for the
/// user to reassign it or give up.
private struct PendingChord {
    let row: ShortcutRow
    let chord: KeyChord
    let holder: String
    let apply: (inout Keybindings) -> Void
}

private enum CustomKind {
    case text, command
}

struct KeybindingsPane: View {
    let store: KeybindingStore
    let query: String
    let openFile: (URL) -> Void

    @State private var pending: PendingChord?
    @State private var foundChord: KeyChord?
    @State private var changedOnly = false
    @State private var adding: CustomKind?
    @State private var confirmsResetAll = false
    @State private var search = ""
    /// The groups the user has opened, kept between visits.
    @AppStorage("settings.keybindings.openGroups") private var openGroupsText = ""

    private static let customGroup = "Custom"

    private var openGroups: Set<String> {
        Set(openGroupsText.split(separator: "\n").map(String.init))
    }

    /// Open while filtering, so every match shows; otherwise as the user left it.
    private func isOpen(_ group: String) -> Binding<Bool> {
        Binding {
            filtering || openGroups.contains(group)
        } set: { open in
            guard !filtering else { return }
            setOpen(group, open)
        }
    }

    private func setOpen(_ group: String, _ open: Bool) {
        var groups = openGroups
        if open { groups.insert(group) } else { groups.remove(group) }
        openGroupsText = groups.sorted().joined(separator: "\n")
    }

    /// A group's heading: the section draws the chevron, and a click anywhere
    /// on the heading opens or closes the group too.
    private func groupHeader(_ group: String, label: some View) -> some View {
        let open = isOpen(group)
        return Button {
            withAnimation(.easeOut(duration: 0.15)) { open.wrappedValue.toggle() }
        } label: {
            HStack {
                label
                Spacer()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func groupLabel(_ title: String, shown: Int, count: Int, noun: String, changed: Int) -> some View {
        let total = filtering ? "\(shown) of \(count) \(noun)" : "\(count) \(noun)"
        return HStack(spacing: 6) {
            Text(title).fontWeight(.semibold)
            Text(changed > 0 ? "\(total) · \(changed) changed" : total)
                .foregroundStyle(.secondary)
            if changed > 0 {
                Circle().fill(.tint).frame(width: 6, height: 6)
            }
        }
    }

    private var keybindings: Keybindings { store.keybindings }

    /// True when `text` passes both the settings window's search and this page's.
    private func matches(_ text: String) -> Bool {
        (query.isEmpty || text.localizedCaseInsensitiveContains(query))
            && (search.isEmpty || text.localizedCaseInsensitiveContains(search))
    }

    private func shows(_ action: ActionID, in group: String) -> Bool {
        let chords = keybindings.chords(for: action)
        if changedOnly, keybindings.isDefault(action) { return false }
        if let foundChord, !chords.contains(foundChord) { return false }
        return matches(action.title) || matches(group) || chords.contains { matches($0.displayString) }
    }

    private func showsCustom(_ chord: KeyChord, text: String, kind: String) -> Bool {
        if let foundChord, chord != foundChord { return false }
        return matches(text) || matches(kind) || matches("custom") || matches(chord.displayString)
    }

    private var groups: [(title: String, actions: [ActionID])] {
        ActionID.groups
            .map { group in (group.title, group.actions.filter { shows($0, in: group.title) }) }
            .filter { !$0.1.isEmpty }
    }

    private var filtering: Bool { !query.isEmpty || !search.isEmpty || foundChord != nil || changedOnly }

    /// Applies an edit at once, or holds it for the user when `chord` already
    /// belongs to something other than `owner`.
    private func assign(_ chord: KeyChord, row: ShortcutRow, owner: BindingTarget?, apply: @escaping (inout Keybindings) -> Void) {
        if let holder = keybindings.bindings[chord], holder != owner {
            pending = PendingChord(row: row, chord: chord, holder: holder.title, apply: apply)
            switch row {
            case .action(let action):
                if let group = ActionID.groups.first(where: { $0.actions.contains(action) }) { setOpen(group.title, true) }
            case .custom, .newCustom:
                setOpen(Self.customGroup, true)
            }
        } else {
            pending = nil
            store.edit(apply)
        }
    }

    var body: some View {
        let sends = keybindings.sendBindings.filter { showsCustom($0.chord, text: $0.text, kind: "text") }
        let commands = keybindings.commandBindings.filter { showsCustom($0.chord, text: $0.command.command, kind: "command") }
        let groups = groups
        SettingsPage(section: .keybindings, showsHeader: query.isEmpty) {
            if !keybindings.problems.isEmpty {
                Section("Skipped Entries in the File") {
                    ForEach(keybindings.problems, id: \.self) { problem in
                        Label(problem, systemImage: "exclamationmark.triangle.fill")
                            .symbolRenderingMode(.multicolor)
                    }
                }
            }

            Section {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search", text: $search, prompt: Text("Search actions and shortcuts"))
                        .textFieldStyle(.plain)
                        .labelsHidden()
                    if !search.isEmpty {
                        Button {
                            search = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Clear the search")
                    }
                }
                HStack(spacing: 12) {
                    FindChordField(chord: $foundChord)
                    Toggle("Changed Only", isOn: $changedOnly)
                        .toggleStyle(.checkbox)
                        .help("Show only the actions whose shortcuts differ from the defaults, and custom shortcuts")
                    Spacer()
                    Button("Restore Defaults…") { confirmsResetAll = true }
                        .disabled(keybindings.userEntries.isEmpty)
                }
            }

            ForEach(groups, id: \.title) { group in
                let all = ActionID.groups.first { $0.title == group.title }?.actions ?? []
                Section(isExpanded: isOpen(group.title)) {
                    ForEach(group.actions, id: \.self) { action in
                        actionRow(action)
                        conflict(for: .action(action))
                    }
                } header: {
                    groupHeader(group.title, label: groupLabel(group.title, shown: group.actions.count, count: all.count,
                                                               noun: all.count == 1 ? "action" : "actions",
                                                               changed: all.filter { !keybindings.isDefault($0) }.count))
                }
            }

            if !sends.isEmpty || !commands.isEmpty || !filtering {
                let customCount = keybindings.sendBindings.count + keybindings.commandBindings.count
                Section(isExpanded: isOpen(Self.customGroup)) {
                    ForEach(sends, id: \.chord) { binding in
                        SendTextRow(store: store, chord: binding.chord, text: binding.text) { recorded in
                            assign(recorded, row: .custom(binding.chord), owner: nil) {
                                $0.moveBinding(from: binding.chord, to: recorded)
                            }
                        }
                        conflict(for: .custom(binding.chord))
                    }
                    ForEach(commands, id: \.chord) { binding in
                        CommandRow(store: store, chord: binding.chord, command: binding.command) { recorded in
                            assign(recorded, row: .custom(binding.chord), owner: nil) {
                                $0.moveBinding(from: binding.chord, to: recorded)
                            }
                        }
                        conflict(for: .custom(binding.chord))
                    }
                    if !filtering { addCustomRow }
                    conflict(for: .newCustom)
                    Text("A text shortcut types into the terminal: write \\n for Return, \\t for Tab and \\e for Escape. A command shortcut runs a shell command from the active pane's folder; in the background, only a failure is shown, and in a new tab or split, the command is typed into the new pane's shell.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } header: {
                    groupHeader(Self.customGroup, label: groupLabel(Self.customGroup, shown: sends.count + commands.count, count: customCount,
                                                                    noun: customCount == 1 ? "shortcut" : "shortcuts", changed: 0))
                }
            }

            if groups.isEmpty, sends.isEmpty, commands.isEmpty {
                Section {
                    Text(foundChord.map { "Nothing uses \($0.displayString)." } ?? "No shortcut matches.")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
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
                    }
                }
            }
        }
        .confirmationDialog("Restore every default shortcut?", isPresented: $confirmsResetAll) {
            Button("Restore Defaults", role: .destructive) {
                pending = nil
                store.edit { $0.resetAll() }
            }
        } message: {
            Text("Every change is undone, and the custom text and command shortcuts are removed.")
        }
    }

    private func actionRow(_ action: ActionID) -> some View {
        let changed = !keybindings.isDefault(action)
        let chords = keybindings.chords(for: action)
        return LabeledContent {
            HStack(spacing: 6) {
                if changed {
                    Button {
                        pending = nil
                        store.edit { $0.reset(action) }
                    } label: {
                        Image(systemName: "arrow.uturn.backward.circle")
                    }
                    .buttonStyle(.borderless)
                    .help("Restore the default shortcut")
                }
                ForEach(chords, id: \.self) { chord in
                    ShortcutChip(chord: chord) { recorded in
                        if let recorded {
                            guard recorded != chord else { return }
                            assign(recorded, row: .action(action), owner: .action(action)) {
                                $0.replaceChord(chord, with: recorded, for: action)
                            }
                        } else {
                            store.edit { $0.removeBinding(chord) }
                        }
                    }
                }
                RecordButton(help: "Add a shortcut") { recorded in
                    guard let recorded else { return }
                    assign(recorded, row: .action(action), owner: .action(action)) {
                        $0.addChord(recorded, for: action)
                    }
                } label: { recording in
                    if recording {
                        ChipLabel(text: "Type Shortcut", recording: true)
                    } else {
                        Image(systemName: "plus.circle").foregroundStyle(.secondary)
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Text(action.title)
                if changed {
                    Circle()
                        .fill(.tint)
                        .frame(width: 6, height: 6)
                        .help("Changed from the default")
                }
            }
        }
    }

    @ViewBuilder
    private var addCustomRow: some View {
        if let adding {
            LabeledContent(adding == .text ? "New text shortcut" : "New command shortcut") {
                HStack {
                    Button("Cancel") { self.adding = nil }
                        .buttonStyle(.borderless)
                    RecordButton(startsRecording: true, help: "Press the shortcut") { recorded in
                        guard let recorded else { return }
                        let kind = adding
                        self.adding = nil
                        assign(recorded, row: .newCustom, owner: nil) {
                            switch kind {
                            case .text: $0.setSendText("", for: recorded)
                            case .command: $0.setCommand(ShellCommand(""), for: recorded)
                            }
                        }
                    } label: { recording in
                        ChipLabel(text: recording ? "Type Shortcut" : "Record Shortcut", recording: recording)
                    }
                }
            }
        } else {
            HStack {
                Menu("Add Custom Shortcut") {
                    Button("Type Text") { adding = .text }
                    Button("Run Command") { adding = .command }
                }
                .fixedSize()
                Spacer()
            }
        }
    }

    @ViewBuilder
    private func conflict(for row: ShortcutRow) -> some View {
        if let pending, pending.row == row {
            HStack {
                Label {
                    Text("\(pending.chord.displayString) is used by \(pending.holder).")
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor)
                }
                Spacer()
                Button("Cancel") { self.pending = nil }
                Button("Reassign") {
                    self.pending = nil
                    store.edit(pending.apply)
                }
                .keyboardShortcut(.defaultAction)
            }
        }
    }
}

/// How a recorded shortcut looks: a small rounded tag.
private struct ChipLabel: View {
    let text: String
    var recording = false
    var dimmed = false

    var body: some View {
        Text(text).modifier(ChipStyle(recording: recording, dimmed: dimmed))
    }
}

/// A button that records the next key press; its label is told whether it is recording.
private struct RecordButton<Label: View>: View {
    var startsRecording = false
    let help: String
    let onRecord: (KeyChord?) -> Void
    @ViewBuilder let label: (Bool) -> Label

    @State private var id = UUID()

    var body: some View {
        let recorder = ChordRecorder.shared
        let recording = recorder.activeField == id
        Button {
            if recording { recorder.cancel() } else { recorder.begin(id, handler: onRecord) }
        } label: {
            label(recording)
        }
        .buttonStyle(.plain)
        .help(recording ? "Press Escape to cancel" : help)
        .onAppear {
            if startsRecording { recorder.begin(id, handler: onRecord) }
        }
        .onDisappear {
            if recorder.activeField == id { recorder.cancel() }
        }
    }
}

/// One of an action's shortcuts: a click records a replacement, the cross removes it.
private struct ShortcutChip: View {
    let chord: KeyChord
    /// The replacement, or nil to remove the shortcut.
    let onChange: (KeyChord?) -> Void

    var body: some View {
        HStack(spacing: 2) {
            RecordButton(help: "Click to record a replacement", onRecord: onChange) { recording in
                ChipLabel(text: recording ? "Type Shortcut" : chord.displayString, recording: recording)
            }
            Button {
                onChange(nil)
            } label: {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Remove this shortcut")
        }
    }
}

/// Narrows the page to what a pressed shortcut runs.
private struct FindChordField: View {
    @Binding var chord: KeyChord?

    var body: some View {
        HStack(spacing: 4) {
            RecordButton(help: "Press a shortcut to see what it runs") { recorded in
                chord = recorded
            } label: { recording in
                HStack(spacing: 4) {
                    Image(systemName: "keyboard")
                    Text(recording ? "Type Shortcut" : chord?.displayString ?? "Find by Shortcut")
                }
                .modifier(ChipStyle(recording: recording, dimmed: chord == nil))
            }
            if chord != nil {
                Button {
                    chord = nil
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Show every shortcut")
            }
        }
    }
}

private struct ChipStyle: ViewModifier {
    let recording: Bool
    let dimmed: Bool

    func body(content: Content) -> some View {
        content
            .foregroundStyle(recording ? AnyShapeStyle(.tint) : AnyShapeStyle(dimmed ? .secondary : .primary))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
            .overlay {
                if recording { RoundedRectangle(cornerRadius: 6).strokeBorder(.tint, lineWidth: 1.5) }
            }
            .contentShape(Rectangle())
    }
}

private struct SendTextRow: View {
    let store: KeybindingStore
    let chord: KeyChord
    let text: String
    let onMove: (KeyChord) -> Void

    @State private var draft = ""
    @FocusState private var focused: Bool

    var body: some View {
        HStack {
            Image(systemName: "character.cursor.ibeam")
                .foregroundStyle(.secondary)
                .help("Types text")
            TextField("Text", text: $draft, prompt: Text("Text to type"))
                .labelsHidden()
                .font(.body.monospaced())
                .focused($focused)
                .onSubmit(commit)
                .onChange(of: focused) { if !focused { commit() } }
            ChordField(chord: chord) { recorded in
                guard let recorded, recorded != chord else { return }
                onMove(recorded)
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
    let onMove: (KeyChord) -> Void

    @State private var draft = ""
    @FocusState private var focused: Bool

    var body: some View {
        HStack {
            Image(systemName: "terminal")
                .foregroundStyle(.secondary)
                .help("Runs a command")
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
                onMove(recorded)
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
