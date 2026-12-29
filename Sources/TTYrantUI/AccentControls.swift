import SwiftUI
import TTYrantKit

extension View {
    /// A filled button in the theme's accent color, with a label that reads on
    /// it. Without this macOS fills it with the accent color of System Settings.
    func accentButton() -> some View { buttonStyle(AccentButtonStyle()) }

    /// A button that looks like a link, in the theme's accent color.
    func accentLink() -> some View { modifier(AccentLink()) }
}

extension Color {
    /// What a link is drawn in: the theme's accent color, or the system's
    /// color for links when the theme has none of its own.
    @MainActor static func link(on surface: ThemeSurface = .panel) -> Color {
        ChromeColors.shared.color(.accent, on: surface).rgb == nil ? Color(nsColor: .linkColor) : .part(.accent, on: surface)
    }
}

/// The system's filled button, tinted. The label's color is set on the label
/// itself: set on the button, macOS draws it white whenever the fill is shown.
private struct AccentButtonStyle: PrimitiveButtonStyle {
    @Environment(\.surface) private var surface
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.controlActiveState) private var activeState

    func makeBody(configuration: Configuration) -> some View {
        let moved = surface == .panel ? ChromeColors.shared.accentToSee : nil
        Button(role: configuration.role, action: configuration.trigger) {
            // A disabled one keeps the system's dimmed label. So does one in a window that is
            // not active: macOS draws its fill without the tint, and a label for the accent
            // may not read on that.
            if isEnabled, activeState != .inactive {
                configuration.label.foregroundStyle(moved.map { Color(nsColor: $0.textOver) } ?? .over(.accent, on: surface))
            } else {
                configuration.label
            }
        }
        .buttonStyle(.borderedProminent)
        .tint(moved.map { Color(nsColor: $0) } ?? .part(.accent, on: surface))
    }
}

private struct AccentLink: ViewModifier {
    @Environment(\.surface) private var surface

    func body(content: Content) -> some View {
        content.buttonStyle(.link).foregroundStyle(Color.link(on: surface))
    }
}
