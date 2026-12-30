import SwiftUI

/// Asks which type of thing to make, with a large button for each. The arrow
/// keys move between them and Return takes the marked one.
struct DialogChooser: View {
    struct Choice: Identifiable {
        let id: String
        let title: String
        let icon: Icon
        let color: Color
        /// What it is, for a title that does not say.
        var note: String?
    }

    let title: String
    let question: String
    let choices: [Choice]
    let choose: (String) -> Void
    let cancel: () -> Void

    nonisolated static let width: CGFloat = 640
    nonisolated private static let margin: CGFloat = 40

    /// How large the cards are. Two have all the room they want, and more share the width between them.
    struct Cards: Equatable {
        var width: CGFloat = 240
        var gap: CGFloat = 24
        var icon: CGFloat = 72
        var title: CGFloat = 20
        var padding: CGFloat = 20

        init(count: Int) {
            guard count > 2 else { return }
            gap = 16
            width = (DialogChooser.width - 2 * DialogChooser.margin - gap * CGFloat(count - 1)) / CGFloat(count)
            icon = 56
            title = 17
            padding = 10
        }
    }

    @State private var marked = 0
    @FocusState private var hasFocus: Bool

    var body: some View {
        let cards = Cards(count: choices.count)
        VStack(spacing: 0) {
            Text(title).font(.system(size: 28, weight: .bold))
            Text(question).font(.system(size: 15)).foregroundStyle(.secondary).padding(.top, 8)
            HStack(spacing: cards.gap) {
                ForEach(Array(choices.enumerated()), id: \.element.id) { index, choice in
                    Button { choose(choice.id) } label: { ChoiceLabel(choice: choice, cards: cards) }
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
        .padding(.horizontal, Self.margin)
        .frame(minWidth: Self.width)
        .frame(height: 420)
        .background { DialogBackground() }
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

/// What is behind a window that asks or tells one thing: the welcome
/// window's in the dark, and nearly white in the light.
struct DialogBackground: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if colorScheme == .dark {
            WelcomeBackground()
        } else {
            LinearGradient(colors: [Color(hex: 0xfcfcfd), Color(hex: 0xebecef)], startPoint: .top, endPoint: .bottom)
        }
    }
}

private struct ChoiceLabel: View {
    let choice: DialogChooser.Choice
    let cards: DialogChooser.Cards

    var body: some View {
        VStack(spacing: 0) {
            IconView(choice.icon, size: cards.icon).foregroundStyle(choice.color)
            Text(choice.title).font(.system(size: cards.title, weight: .semibold)).padding(.top, 14)
            if let note = choice.note {
                Text(note)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.top, 6)
            }
        }
        .padding(.horizontal, cards.padding)
        .frame(width: cards.width, height: 200)
        .accessibilityElement(children: .combine)
    }
}

private struct ChoiceButton: ButtonStyle {
    let isMarked: Bool
    @Environment(\.colorScheme) private var colorScheme

    private var fill: Color {
        colorScheme == .dark ? Color(hex: isMarked ? 0x363a44 : 0x2b2e36) : .white
    }

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 24, style: .continuous)
        configuration.label
            .background(fill, in: shape)
            .overlay {
                shape.strokeBorder(isMarked ? Color(hex: 0xffa526) : .primary.opacity(0.12), lineWidth: isMarked ? 2 : 1)
            }
            .brightness(configuration.isPressed ? -0.08 : 0)
            .contentShape(shape)
    }
}
