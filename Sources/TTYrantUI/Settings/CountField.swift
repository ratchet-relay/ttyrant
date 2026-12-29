import SwiftUI

/// A count typed in, taken on Return, on leaving the field or on
/// closing the window, and held to `range`: a number past either end
/// becomes that end. Escape puts back what is set.
struct CountField: View {
    let title: String
    /// What is counted, such as "rows".
    let unit: String
    let value: Int
    let range: ClosedRange<Int>
    let onChange: (Int) -> Void

    @Environment(\.fillAccent) private var accent
    @State private var draft = ""
    @FocusState private var focused: Bool

    var body: some View {
        LabeledContent(title) {
            HStack(spacing: 6) {
                TextField(title, text: $draft)
                    .labelsHidden()
                    .textFieldStyle(.plain)
                    .multilineTextAlignment(.trailing)
                    .focused($focused)
                    .onSubmit {
                        commit()
                        focused = false
                    }
                    .onExitCommand {
                        draft = value.formatted()
                        focused = false
                    }
                    .onChange(of: focused) { if !focused { commit() } }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .frame(width: 100)
                    // A box only while editing, so it reads as a field being typed in.
                    .background {
                        RoundedRectangle(cornerRadius: 5)
                            .fill(focused ? Color(nsColor: .textBackgroundColor) : .clear)
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: 5)
                            .strokeBorder(focused ? accent : .clear, lineWidth: 2)
                    }
                Text(unit).foregroundStyle(.secondary)
            }
            .help("\(range.lowerBound.formatted()) to \(range.upperBound.formatted()) \(unit)")
        }
        .onAppear { draft = value.formatted() }
        // Leaving the page or closing the window takes what was typed.
        .onDisappear(perform: commit)
        .onChange(of: value) { draft = value.formatted() }
    }

    private func commit() {
        let digits = draft.filter(\.isNumber)
        // Blank or not a number: put back what is set.
        guard !digits.isEmpty else { return draft = value.formatted() }
        let typed = Int(digits) ?? range.upperBound
        let held = min(max(typed, range.lowerBound), range.upperBound)
        draft = held.formatted()
        if held != value { onChange(held) }
    }
}
