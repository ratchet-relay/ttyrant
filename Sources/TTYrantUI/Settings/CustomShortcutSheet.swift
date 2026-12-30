import Observation
import SwiftUI
import TTYrantKit

/// A new shortcut that types text or runs a command.
@MainActor
@Observable
final class CustomShortcutModel {
    enum Kind: String, CaseIterable {
        case text = "Type Text"
        case command = "Run Command"
    }

    var chord: KeyChord?
    var kind = Kind.text
    /// As it is typed, with `\n` for Return.
    var text = ""
    var command = ""
    var place = ShellCommand.Place.background
    /// Set once the user tried to add it: a form just opened does not complain.
    private(set) var showsProblems = false

    private let store: KeybindingStore
    @ObservationIgnored var onClose: () -> Void = {}

    init(store: KeybindingStore) { self.store = store }

    /// What runs on the keys now, and would no longer.
    var holder: String? { chord.flatMap { store.keybindings.bindings[$0]?.title } }

    var chordProblem: String? { chord == nil ? "Press the keys for it." : nil }
    var contentProblem: String? {
        switch kind {
        case .text: text.isEmpty ? "Say what it types." : nil
        case .command: command.allSatisfy(\.isWhitespace) ? "Say what it runs." : nil
        }
    }

    func add() {
        showsProblems = true
        guard let chord, contentProblem == nil else { return }
        store.edit {
            switch kind {
            case .text: $0.setSendText(SendText.unescaped(text), for: chord)
            case .command: $0.setCommand(ShellCommand(command, in: place), for: chord)
            }
        }
        onClose()
    }
}

struct CustomShortcutSheet: View {
    @Bindable var model: CustomShortcutModel
    @FocusState private var contentHasFocus: Bool
    @State private var chordField = UUID()
    @Environment(\.controlActiveState) private var activeState

    var body: some View {
        Dialog(
            title: "New Custom Shortcut", action: model.holder == nil ? "Add Shortcut" : "Reassign Shortcut",
            act: { add() }, cancel: { model.onClose() }
        ) {
            DialogFields {
                DialogRow(label: "Shortcut", problem: model.showsProblems ? model.chordProblem : nil) {
                    ChordField(chord: model.chord, placeholder: "Record Shortcut", field: chordField, onRecord: recorded)
                        .accessibilityLabel("Shortcut")
                        .accessibilityValue(model.chord?.displayString ?? "None")
                    if let holder = model.holder {
                        Label("Used by \(holder). Adding this takes it over.", icon: .warning)
                            .font(.callout)
                            .foregroundStyle(Color.dialogPart(.warning))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                DialogRow(label: "Does") {
                    Picker("Does", selection: $model.kind) {
                        ForEach(CustomShortcutModel.Kind.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .accentFill()
                    .labelsHidden()
                    .fixedSize()
                }
                DialogRow(label: contentLabel, problem: model.showsProblems ? model.contentProblem : nil) {
                    TextField("", text: model.kind == .text ? $model.text : $model.command)
                        .font(.body.monospaced())
                        .autocorrectionDisabled()
                        .focused($contentHasFocus)
                        .accessibilityLabel(contentLabel)
                    if model.kind == .text {
                        DialogNote("Use \\n for Return, \\t for Tab and \\e for Escape.")
                    }
                }
                if model.kind == .command {
                    DialogRow(label: "Runs") {
                        Picker("Runs", selection: $model.place) {
                            ForEach(ShellCommand.Place.allCases, id: \.self) { Text($0.title).tag($0) }
                        }
                        .labelsHidden()
                        .fixedSize()
                        DialogNote(
                            model.place == .background
                                ? "From the active pane’s folder. Only a failure is shown."
                                : "From the active pane’s folder, typed into the new pane’s shell.")
                    }
                }
            }
        }
        .onAppear {
            // Once the window has given the text field the keyboard, which
            // would end the recording.
            Task {
                contentHasFocus = false
                record()
            }
        }
        .onChange(of: contentHasFocus) { if contentHasFocus { stopRecording() } }
        .onChange(of: model.kind) { contentHasFocus = true }
        // Else it takes the keys pressed in another window.
        .onChange(of: activeState) { old, _ in if old == .key { stopRecording() } }
        .onDisappear(perform: stopRecording)
    }

    private var contentLabel: String { model.kind == .text ? "Text" : "Command" }

    private func record() { ChordRecorder.shared.begin(chordField, handler: recorded) }

    private func stopRecording() {
        if ChordRecorder.shared.activeField == chordField { ChordRecorder.shared.cancel() }
    }

    private func recorded(_ chord: KeyChord?) {
        model.chord = chord
        if chord != nil { contentHasFocus = true }
    }

    private func add() {
        stopRecording()
        model.add()
        if model.chordProblem != nil {
            contentHasFocus = false
            record()
        } else if model.contentProblem != nil {
            contentHasFocus = true
        }
    }
}
