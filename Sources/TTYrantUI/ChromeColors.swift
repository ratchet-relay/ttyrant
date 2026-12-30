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
    /// Behind the panels, Settings and the dialogs.
    private(set) var panel = NSColor.black
    /// Whether the panels are light: system parts in them turn light too.
    private(set) var isLight = false
    /// Every part on every background, worked out once for a theme: rows ask often.
    private var parts: [ThemeSurface: [ThemePart: PartColor]] = [:]
    @ObservationIgnored private var colors: Theme.Colors?
    /// The same on the selected rows drawn so far, by the color of their fill.
    @ObservationIgnored private var rows: [RGB: [ThemePart: PartColor]] = [:]
    /// The accent color of macOS, which rows are filled with in a theme without its own.
    private var systemAccent = RGB(red: 0, green: 122, blue: 255)

    init() {
        follow(Theme.standard.dark)
        NotificationCenter.default.addObserver(
            forName: NSColor.systemColorsDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.readSystemAccent() }
        }
    }

    func follow(_ appearance: Appearance) { follow(appearance.colors) }

    private func follow(_ colors: Theme.Colors) {
        // A view that read them would redraw though nothing changed.
        guard colors != self.colors else { return }
        self.colors = colors
        border = NSColor(hex: colors.appBorder) ?? .black
        panel = NSColor(hex: colors.panelBackground) ?? .black
        isLight = colors.background(of: .panel).isLight
        var parts: [ThemeSurface: [ThemePart: PartColor]] = [:]
        for surface in ThemeSurface.allCases {
            for part in ThemePart.allCases { parts[surface, default: [:]][part] = colors.color(of: part, on: surface) }
        }
        self.parts = parts
        rows = [:]
        readSystemAccent()
    }

    private func readSystemAccent() {
        var color: NSColor?
        NSAppearance(named: isLight ? .aqua : .darkAqua)?.performAsCurrentDrawingAppearance {
            color = NSColor.controlAccentColor.usingColorSpace(.sRGB)
        }
        guard let accent = color.map(RGB.init(sRGB:)), accent != systemAccent else { return }
        systemAccent = accent
    }

    /// What a selected row's text is drawn on: the panel, under a fill in
    /// this color.
    func row(_ fill: PartColor) -> ThemeSurface {
        guard let colors else { return .panel }
        return .row(fill.solid(on: colors.background(of: .panel), accent: systemAccent))
    }

    /// Whether text on it is dark.
    func isLight(on surface: ThemeSurface) -> Bool {
        guard case .row(let fill) = surface, let colors else { return isLight }
        return colors.takesDarkText(onRow: fill)
    }

    /// The theme's accent color, moved when it could not be told from the
    /// panels. Nil when it is the system's.
    var accentToSee: NSColor? { colorToSee(.accent) }

    /// The color of a part, moved toward white or black when it could not be
    /// told from the panels, as one made for another background may be. Nil
    /// when it is the system's accent color.
    func colorToSee(_ part: ThemePart) -> NSColor? {
        guard let color = color(part).rgb, let colors else { return nil }
        let text = isLight ? RGB(red: 0, green: 0, blue: 0) : RGB(red: 255, green: 255, blue: 255)
        let panel = colors.background(of: .panel)
        return NSColor(hex: (color.contrast(with: panel) >= 3 ? color : color.readable(on: panel, toward: text)).hex)
    }

    func color(_ part: ThemePart, on surface: ThemeSurface = .panel) -> PartColor {
        if let color = parts[surface]?[part] { return color }
        guard case .row(let fill) = surface, let colors else { return PartColor(rgb: nil) }
        if rows[fill] == nil {
            rows[fill] = Dictionary(uniqueKeysWithValues: ThemePart.allCases.map { ($0, colors.color(of: $0, on: surface)) })
        }
        return rows[fill]?[part] ?? PartColor(rgb: nil)
    }
}

extension ThemeSurface {
    /// What a row of a panel is drawn on: the panel, or the fill it has while
    /// it is selected. `strength` is how much of that shows.
    @MainActor static func row(_ fill: ThemePart, isSelected: Bool, strength: Double = 1) -> ThemeSurface {
        guard isSelected else { return .panel }
        var color = ChromeColors.shared.color(fill)
        color.opacity *= strength
        return ChromeColors.shared.row(color)
    }

    /// The same for a row filled with a workspace's color, or with the accent
    /// color when it has none.
    @MainActor static func row(_ fill: WorkspaceColor?, isSelected: Bool, strength: Double) -> ThemeSurface {
        guard let hex = fill?.nsColor.hex else { return row(.accent, isSelected: isSelected, strength: strength) }
        return isSelected ? ChromeColors.shared.row(PartColor(rgb: RGB(hex: hex), opacity: strength)) : .panel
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

    /// The color of a part in a dialog, where it is text that must be read.
    @MainActor static func dialogPart(_ part: ThemePart) -> Color {
        ChromeColors.shared.colorToSee(part).map { Color(nsColor: $0) } ?? .part(part)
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
    /// The system's accent color where nothing else is set.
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

    /// Gives what a dialog shows the theme's background and accent color, as
    /// Settings has them. Light or dark comes from the window it is on.
    func themedDialog() -> ModifiedContent<Self, ThemedDialog> { modifier(ThemedDialog()) }

    /// Tints one control, such as a slider, as `accentFills` does switches.
    func accentFill() -> some View { modifier(AccentFill()) }
}

/// A modifier, so that an open dialog follows a change of the theme.
struct ThemedDialog: ViewModifier {
    func body(content: Content) -> some View {
        content
            .accentFills()
            .background { Color(nsColor: ChromeColors.shared.panel).ignoresSafeArea() }
    }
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
