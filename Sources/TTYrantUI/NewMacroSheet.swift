import AppKit
import SwiftUI
import TTYrantKit

/// Asks which type of macro to make. Drawn like the welcome screen.
struct NewMacroSheet: View {
    static let size = NSSize(width: 640, height: 420)

    let choose: (Macro.Kind) -> Void
    let cancel: () -> Void

    @MainActor
    static func window(choose: @escaping (Macro.Kind) -> Void, cancel: @escaping () -> Void) -> NSWindow {
        let content = NSHostingController(rootView: NewMacroSheet(choose: choose, cancel: cancel))
        // Else it leaves room for the title bar, which is hidden.
        content.safeAreaRegions = []
        let window = NSWindow(contentViewController: content)
        window.styleMask = [.titled, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.title = "New Macro"
        window.appearance = NSAppearance(named: .darkAqua)
        window.setContentSize(size)
        return window
    }

    var body: some View {
        VStack(spacing: 0) {
            Text("New Macro").font(.system(size: 28, weight: .bold)).foregroundStyle(.white)
            Text("What should it run?")
                .font(.system(size: 15))
                .foregroundStyle(Color(hex: 0xa3a7b0))
                .padding(.top, 8)
            HStack(spacing: 24) {
                Button { choose(.command) } label: {
                    MacroKindLabel(icon: .terminal, title: "CLI", note: "A command or a script, in a new terminal tab")
                }
                Button { choose(.query) } label: {
                    MacroKindLabel(icon: .database, title: "SQL", note: "A query on one of your connections, in a query tab")
                }
            }
            .buttonStyle(MacroKindButton())
            .padding(.top, 28)
            Spacer(minLength: 0)
            Button("Cancel", action: cancel)
                .buttonStyle(.plain)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white.opacity(0.85))
                .keyboardShortcut(.cancelAction)
        }
        .padding(.top, 36)
        .padding(.bottom, 26)
        .frame(width: Self.size.width, height: Self.size.height)
        .background { WelcomeBackground() }
        .environment(\.colorScheme, .dark)
    }
}

private struct MacroKindLabel: View {
    let icon: Icon
    let title: String
    let note: String

    var body: some View {
        VStack(spacing: 0) {
            IconView(icon, size: 72).foregroundStyle(Color(hex: 0xffa526))
            Text(title).font(.system(size: 20, weight: .semibold)).foregroundStyle(.white).padding(.top, 14)
            Text(note)
                .font(.system(size: 12))
                .foregroundStyle(Color(hex: 0xa3a7b0))
                .multilineTextAlignment(.center)
                .padding(.top, 6)
        }
        .padding(.horizontal, 20)
        .frame(width: 240, height: 200)
        .accessibilityElement(children: .combine)
    }
}

private struct MacroKindButton: ButtonStyle {
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 24, style: .continuous)
        configuration.label
            .background(Color(hex: isHovered ? 0x363a44 : 0x2b2e36), in: shape)
            .overlay { shape.strokeBorder(isHovered ? Color(hex: 0xffa526) : .white.opacity(0.12)) }
            .brightness(configuration.isPressed ? -0.08 : 0)
            .contentShape(shape)
            .onHover { isHovered = $0 }
    }
}
