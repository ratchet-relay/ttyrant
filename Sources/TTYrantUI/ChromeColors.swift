import AppKit
import Observation
import SwiftUI
import TTYrantKit

/// The colors of the parts of the app, from the theme on show: see
/// `ThemePart`. SwiftUI views that read them redraw on a change; the AppKit
/// views are told by their window controller's `apply(_:)`.
@MainActor
@Observable
final class ChromeColors {
    static let shared = ChromeColors()

    /// The frame around the panels, the strip under the tabs, the selected
    /// tab and the status bar.
    private(set) var border = NSColor.black
    /// Whether the panels are light: system parts in them turn light too.
    private(set) var isLight = false
    /// Every part on every background, worked out once for a theme: rows ask often.
    private var parts: [ThemeSurface: [ThemePart: PartColor]] = [:]
    @ObservationIgnored private var colors: Theme.Colors?

    init() { follow(Theme.standard.dark) }

    func follow(_ appearance: Appearance) { follow(appearance.colors) }

    private func follow(_ colors: Theme.Colors) {
        // A view that read them would redraw though nothing changed.
        guard colors != self.colors else { return }
        self.colors = colors
        border = NSColor(hex: colors.appBorder) ?? .black
        isLight = colors.background(of: .panel).isLight
        var parts: [ThemeSurface: [ThemePart: PartColor]] = [:]
        for surface in ThemeSurface.allCases {
            for part in ThemePart.allCases { parts[surface, default: [:]][part] = colors.color(of: part, on: surface) }
        }
        self.parts = parts
    }

    /// The theme's accent color, moved toward white or black when it could not
    /// be told from the panels. Nil when it is the system's.
    var accentToSee: NSColor? {
        guard let accent = color(.accent).rgb, let colors else { return nil }
        let text = isLight ? RGB(red: 0, green: 0, blue: 0) : RGB(red: 255, green: 255, blue: 255)
        let panel = colors.background(of: .panel)
        return NSColor(hex: (accent.contrast(with: panel) >= 3 ? accent : accent.readable(on: panel, toward: text)).hex)
    }

    func color(_ part: ThemePart, on surface: ThemeSurface = .panel) -> PartColor {
        parts[surface]?[part] ?? PartColor(rgb: nil)
    }
}

extension NSColor {
    /// The color of a part of the app, on what it is drawn on.
    @MainActor static func part(_ part: ThemePart, on surface: ThemeSurface = .panel) -> NSColor {
        ChromeColors.shared.color(part, on: surface).nsColor
    }

    /// Text on a fill in this color.
    @MainActor var textOver: NSColor { hex.flatMap(RGB.init(hex:))?.readsBetterInBlack == false ? .white : .black }

    /// Text or an icon on a fill in a part's color.
    @MainActor static func over(_ part: ThemePart, on surface: ThemeSurface = .panel) -> NSColor {
        // On its own accent color macOS draws white.
        ChromeColors.shared.color(part, on: surface).rgb?.readsBetterInBlack == true ? .black : .white
    }
}

extension Color {
    /// The color of a part of the app, on what it is drawn on.
    @MainActor static func part(_ part: ThemePart, on surface: ThemeSurface = .panel) -> Color {
        let color = ChromeColors.shared.color(part, on: surface)
        return color.rgb == nil ? .accentColor.opacity(color.opacity) : Color(nsColor: color.nsColor)
    }

    /// Text or an icon on a fill in a part's color.
    @MainActor static func over(_ part: ThemePart, on surface: ThemeSurface = .panel) -> Color {
        Color(nsColor: .over(part, on: surface))
    }
}

extension PartColor {
    var nsColor: NSColor {
        let solid = rgb.flatMap { NSColor(hex: $0.hex) } ?? .controlAccentColor
        return opacity == 1 ? solid : solid.withAlphaComponent(opacity)
    }
}

extension EnvironmentValues {
    /// What a view that is used both in the panels and in the center is drawn on.
    @Entry var surface = ThemeSurface.panel
    /// What Settings fills selected rows and switches with, and text on that.
    /// The system's accent color where nothing else is set, as in dialogs.
    @Entry var fillAccent = Color.accentColor
    @Entry var textOverAccent = Color.white
}

extension View {
    /// Gives the selected rows, switches and marks in a view the theme's
    /// accent color. All else keeps the system's colors: a tint or a text
    /// color on the whole view would also reach links, the labels of buttons,
    /// faint fills and what is disabled.
    func accentFills() -> some View {
        let accent = ChromeColors.shared.accentToSee
        return environment(\.fillAccent, accent.map { Color(nsColor: $0) } ?? .accentColor)
            .environment(\.textOverAccent, accent.map { Color(nsColor: $0.textOver) } ?? .white)
            .toggleStyle(AccentToggleStyle())
    }

    /// Puts the system's colors back, for a sheet over such a view.
    func systemFills() -> some View {
        environment(\.fillAccent, .accentColor).environment(\.textOverAccent, .white).toggleStyle(.automatic)
    }

    /// Tints one control, such as a slider, as `accentFills` does switches.
    func accentFill() -> some View { modifier(AccentFill()) }
}

private struct AccentFill: ViewModifier {
    @Environment(\.fillAccent) private var accent
    func body(content: Content) -> some View { content.tint(accent) }
}

private struct AccentToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Toggle(configuration).toggleStyle(.automatic).accentFill()
    }
}
