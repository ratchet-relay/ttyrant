import AppKit
import Observation
import SwiftUI
import TTYrantKit

/// Hands the next key press to the shortcut field that asked for it. The
/// app's key monitor offers every press here first, so a press being
/// recorded never runs the binding it already has.
@MainActor
@Observable
final class ChordRecorder {
    static let shared = ChordRecorder()

    private(set) var activeField: UUID?
    @ObservationIgnored private var handler: ((KeyChord?) -> Void)?

    /// `handler` gets the chord, or nil when the user pressed Delete to clear the field.
    func begin(_ field: UUID, handler: @escaping (KeyChord?) -> Void) {
        activeField = field
        self.handler = handler
    }

    func cancel() {
        activeField = nil
        handler = nil
    }

    /// True when the press was taken, which is always while a field records.
    func take(_ chord: KeyChord) -> Bool {
        guard let handler else { return false }
        if chord.modifiers.isEmpty, chord.key == "escape" {
            cancel()
        } else if chord.modifiers.isEmpty, chord.key == "delete" {
            cancel()
            handler(nil)
        } else if chord.isSafeToBind {
            cancel()
            handler(chord)
        } else {
            NSSound.beep()
        }
        return true
    }
}

/// Shows a shortcut; a click makes it record the next key press.
struct ChordField: View {
    let chord: KeyChord?
    var placeholder = "None"
    /// The id it records under, for one told to record by what shows it.
    var field: UUID?
    let onRecord: (KeyChord?) -> Void

    @State private var ownID = UUID()

    var body: some View {
        let id = field ?? ownID
        let recorder = ChordRecorder.shared
        let recording = recorder.activeField == id
        Button {
            if recording { recorder.cancel() } else { recorder.begin(id, handler: onRecord) }
        } label: {
            Text(recording ? "Type Shortcut" : chord?.displayString ?? placeholder)
                .foregroundStyle(recording ? AnyShapeStyle(.tint) : AnyShapeStyle(chord == nil ? .secondary : .primary))
                .frame(minWidth: 96)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                .overlay {
                    if recording { RoundedRectangle(cornerRadius: 6).strokeBorder(.tint, lineWidth: 1.5) }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(recording ? "Press Escape to cancel or Delete to clear" : "Click to record a shortcut")
    }
}
