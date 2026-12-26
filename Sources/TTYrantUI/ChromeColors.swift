import AppKit
import Observation
import SwiftUI
import TTYrantKit

/// The window's own colors, which follow the theme's background (see
/// `ChromeShades`), not one the user set for the terminals alone. SwiftUI panels that read them redraw on a change; the
/// AppKit views are told by their window controller's `apply(_:)`.
@MainActor
@Observable
final class ChromeColors {
    static let shared = ChromeColors()

    private(set) var bar: NSColor
    private(set) var tab: NSColor
    /// Whether the theme is light: text and marks on the chrome turn dark.
    private(set) var isLight = false

    private init() {
        let shades = ChromeShades(background: RGB(hex: Theme.standard.background) ?? RGB(red: 0, green: 0, blue: 0))
        bar = Self.color(shades.bar)
        tab = Self.color(shades.tab)
    }

    func follow(_ appearance: Appearance) {
        let background = RGB(hex: appearance.theme.background) ?? RGB(red: 0, green: 0, blue: 0)
        let shades = ChromeShades(background: background)
        let bar = Self.color(shades.bar)
        let tab = Self.color(shades.tab)
        if bar != self.bar { self.bar = bar }
        if tab != self.tab { self.tab = tab }
        if shades.isLight != isLight { isLight = shades.isLight }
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
}
