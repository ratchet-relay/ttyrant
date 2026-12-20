import AppKit
import Observation
import TTYrantKit

/// The window's own colors, which follow the terminal background (see
/// `ChromeShades`). SwiftUI panels that read them redraw on a change; the
/// AppKit views are told by their window controller's `apply(_:)`.
@MainActor
@Observable
final class ChromeColors {
    static let shared = ChromeColors()

    private(set) var bar: NSColor
    private(set) var tab: NSColor

    private init() {
        let shades = ChromeShades(background: RGB(hex: Theme.standard.background) ?? RGB(red: 0, green: 0, blue: 0))
        bar = Self.color(shades.bar)
        tab = Self.color(shades.tab)
    }

    func follow(_ appearance: Appearance) {
        let background = RGB(hex: appearance.backgroundHex) ?? RGB(red: 0, green: 0, blue: 0)
        let shades = ChromeShades(background: background)
        let bar = Self.color(shades.bar)
        let tab = Self.color(shades.tab)
        if bar != self.bar { self.bar = bar }
        if tab != self.tab { self.tab = tab }
    }

    private static func color(_ rgb: RGB) -> NSColor { NSColor(hex: rgb.hex) ?? .black }
}
