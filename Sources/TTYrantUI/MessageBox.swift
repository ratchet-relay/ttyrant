import SwiftUI
import TTYrantKit

/// Where a text of several lines is written, such as a commit's message or a
/// comment. macOS has no such field with an edge and a placeholder.
struct MessageBox: View {
    @Binding var text: String
    /// Shown while it is empty, and its name for VoiceOver.
    let placeholder: String
    let font: Font
    var surface = ThemeSurface.panel
    /// Whether it has the keyboard as soon as it is on show.
    var takesFocus = false
    /// Command-Return was pressed in it.
    var onSubmit: (() -> Void)?

    @FocusState private var isFocused: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6)
        TextEditor(text: $text)
            .font(font)
            .scrollContentBackground(.hidden)
            .focused($isFocused)
            .accessibilityLabel(placeholder)
            .padding(.horizontal, 3)
            .padding(.vertical, 5)
            .background(shape.fill(Color.part(.card, on: surface)))
            .overlay(alignment: .topLeading) {
                if text.isEmpty {
                    Text(placeholder)
                        .font(font)
                        .foregroundStyle(Color.part(.faintText, on: surface))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .overlay {
                shape.strokeBorder(Color.part(.accent, on: surface).opacity(isFocused ? 0.7 : 0)).allowsHitTesting(false)
            }
            .onKeyPress(keys: [.return]) { press in
                guard let onSubmit, press.modifiers.contains(.command) else { return .ignored }
                onSubmit()
                return .handled
            }
            .onAppear { if takesFocus { isFocused = true } }
    }
}
