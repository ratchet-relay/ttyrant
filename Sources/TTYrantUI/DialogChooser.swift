import SwiftUI

/// Asks which type of thing to make, with a large button for each. The arrow
/// keys move between them and Return takes the marked one.
struct DialogChooser: View {
    struct Choice: Identifiable {
        let id: String
        let title: String
        let icon: Icon
        /// The theme's accent color when it has none of its own.
        var color: Color?
        /// What it is, for a title that does not say.
        var note: String?
    }

    let title: String
    let question: String
    let choices: [Choice]
    let choose: (String) -> Void
    let cancel: () -> Void

    @State private var marked = 0
    @FocusState private var hasFocus: Bool

    var body: some View {
        VStack(spacing: 0) {
            Text(title).font(.system(size: 28, weight: .bold))
            Text(question).font(.system(size: 15)).foregroundStyle(.secondary).padding(.top, 8)
            HStack(spacing: 24) {
                ForEach(Array(choices.enumerated()), id: \.element.id) { index, choice in
                    Button { choose(choice.id) } label: { ChoiceLabel(choice: choice) }
                        .buttonStyle(ChoiceButton(isMarked: index == marked))
                        .keyboardShortcut(index == marked ? .defaultAction : nil)
                        .onHover { if $0 { marked = index } }
                }
            }
            .padding(.top, 28)
            Spacer(minLength: 0)
            Button("Cancel", action: cancel)
                .buttonStyle(.plain)
                .font(.system(size: 13, weight: .medium))
                .keyboardShortcut(.cancelAction)
        }
        .padding(.top, 36)
        .padding(.bottom, 26)
        .padding(.horizontal, 40)
        .frame(minWidth: 640)
        .frame(height: 420)
        // It takes the arrows for all its buttons, as a sidebar does.
        .focusable()
        .focused($hasFocus)
        .focusEffectDisabled()
        .onKeyPress(.leftArrow) { mark(marked - 1) }
        .onKeyPress(.rightArrow) { mark(marked + 1) }
        .onAppear { hasFocus = true }
    }

    private func mark(_ index: Int) -> KeyPress.Result {
        marked = min(max(index, 0), choices.count - 1)
        return .handled
    }
}

private struct ChoiceLabel: View {
    let choice: DialogChooser.Choice
    @Environment(\.fillAccent) private var accent

    var body: some View {
        VStack(spacing: 0) {
            IconView(choice.icon, size: 72).foregroundStyle(choice.color ?? accent)
            Text(choice.title).font(.system(size: 20, weight: .semibold)).padding(.top, 14)
            if let note = choice.note {
                Text(note)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.top, 6)
            }
        }
        .padding(.horizontal, 20)
        .frame(width: 240, height: 200)
        .accessibilityElement(children: .combine)
    }
}

private struct ChoiceButton: ButtonStyle {
    let isMarked: Bool
    @Environment(\.fillAccent) private var accent

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 24, style: .continuous)
        configuration.label
            .background(Color.part(isMarked ? .rowHover : .card), in: shape)
            .overlay {
                shape.strokeBorder(isMarked ? accent : .part(.separator), lineWidth: isMarked ? 2 : 1)
            }
            .brightness(configuration.isPressed ? -0.08 : 0)
            .contentShape(shape)
    }
}
