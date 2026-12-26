import AppKit
import Observation
import SwiftUI
import TTYrantKit

/// The window's own colors: the theme's panel background, the shades made
/// from it (see `ChromeShades`), and its app border. They never follow the
/// terminals' background. SwiftUI panels that read them redraw on a change;
/// the AppKit views are told by their window controller's `apply(_:)`.
@MainActor
@Observable
final class ChromeColors {
    static let shared = ChromeColors()

    /// The tab bar, and what floats over the panels.
    private(set) var bar: NSColor
    /// A row or card in a panel that stands out, such as under the pointer.
    private(set) var raised: NSColor
    /// The frame around the panels, the strip under the tabs, the selected
    /// tab and the status bar.
    private(set) var border: NSColor
    /// Whether the panels are light: text and marks on them turn dark.
    private(set) var isLight = false
    /// Whether the border is.
    private(set) var borderIsLight = false

    init() {
        let colors = Theme.standard.dark
        let shades = Self.shades(colors)
        bar = Self.color(shades.bar)
        raised = Self.color(shades.tab)
        border = NSColor(hex: colors.appBorder) ?? .black
    }

    func follow(_ appearance: Appearance) {
        let colors = appearance.colors
        let shades = Self.shades(colors)
        let bar = Self.color(shades.bar)
        let raised = Self.color(shades.tab)
        let border = NSColor(hex: colors.appBorder) ?? .black
        let borderIsLight = RGB(hex: colors.appBorder)?.isLight ?? false
        if bar != self.bar { self.bar = bar }
        if raised != self.raised { self.raised = raised }
        if border != self.border { self.border = border }
        if shades.isLight != isLight { isLight = shades.isLight }
        if borderIsLight != self.borderIsLight { self.borderIsLight = borderIsLight }
    }

    private static func shades(_ colors: Theme.Colors) -> ChromeShades {
        ChromeShades(background: RGB(hex: colors.panelBackground) ?? RGB(red: 0, green: 0, blue: 0))
    }

    private static func color(_ rgb: RGB) -> NSColor { NSColor(hex: rgb.hex) ?? .black }

    /// A gray given as it looks on a dark theme (0 black, 1 white), turned
    /// over on a light one, so the same contrast holds: bright text becomes
    /// dark text, a faint white wash a faint dark one.
    static func level(_ white: Double) -> Double { shared.isLight ? 1 - white : white }
}

extension Color {
    /// A gray for the chrome: see `ChromeColors.level`.
    @MainActor static func ink(_ white: Double, opacity: Double = 1) -> Color {
        Color(white: ChromeColors.level(white), opacity: opacity)
    }
}

extension Color {
    /// A hue made for a dark theme, darkened on a light one so it still
    /// stands out against the light background.
    @MainActor static func hue(red: Double, green: Double, blue: Double) -> Color {
        let scale = ChromeColors.shared.isLight ? 0.62 : 1
        return Color(red: red * scale, green: green * scale, blue: blue * scale)
    }
}

extension NSColor {
    /// A gray for the chrome: see `ChromeColors.level`.
    @MainActor static func ink(_ white: CGFloat, alpha: CGFloat = 1) -> NSColor {
        NSColor(calibratedWhite: ChromeColors.level(white), alpha: alpha)
    }

    /// The same for what is drawn on the app's border, which can be light
    /// on a dark theme and the other way around.
    @MainActor static func inkOnBorder(_ white: CGFloat, alpha: CGFloat = 1) -> NSColor {
        NSColor(calibratedWhite: ChromeColors.shared.borderIsLight ? 1 - white : white, alpha: alpha)
    }
}
