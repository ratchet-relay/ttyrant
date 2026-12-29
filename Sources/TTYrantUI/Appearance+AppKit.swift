import AppKit
import TerminalEngine
import TTYrantKit

extension Appearance {
    /// The font these settings ask for, or the system monospaced one when
    /// the family is not installed.
    var font: NSFont {
        let size = CGFloat(terminalFont.size)
        if let family = terminalFont.family,
            let font = NSFont(descriptor: NSFontDescriptor().withFamily(family), size: size), font.familyName == family
        {
            return font
        }
        return .monospacedSystemFont(ofSize: size, weight: .regular)
    }

    /// The terminal's background, which the other panes in the center share.
    var backgroundColor: NSColor {
        NSColor(hex: backgroundHex) ?? .black
    }

    /// Behind the docks' panels, whatever the terminals' background is.
    var panelColor: NSColor {
        NSColor(hex: colors.panelBackground) ?? .black
    }

    /// Light or dark as the theme's panels are, for a window's menus, text
    /// fields and other system parts.
    var windowAppearance: NSAppearance? {
        NSAppearance(named: colors.background(of: .panel).isLight ? .aqua : .darkAqua)
    }

    /// The font for the app's own text, or the system font when the family
    /// is not installed.
    var appFont: NSFont {
        let size = CGFloat(appFontSize)
        if let appFontFamily,
            let font = NSFont(descriptor: NSFontDescriptor().withFamily(appFontFamily), size: size),
            font.familyName == appFontFamily
        {
            return font
        }
        return .systemFont(ofSize: size)
    }

    /// The font of diffs, or the system monospaced one when the family
    /// is not installed.
    var diffFont: NSFont {
        let size = CGFloat(diffFontSize)
        if let font = NSFont(descriptor: NSFontDescriptor().withFamily(diffFontFamily), size: size),
            font.familyName == diffFontFamily
        {
            return font
        }
        return .monospacedSystemFont(ofSize: size, weight: .regular)
    }

    /// Every installed family, by name.
    static let allFamilies: [String] = NSFontManager.shared.availableFontFamilies
        .filter { !$0.hasPrefix(".") }
        .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }

    var terminalCursor: TerminalCursor {
        let shape: TerminalCursor.Shape =
            switch cursorShape {
            case .block: .block
            case .box: .box
            case .bar: .bar
            case .underline: .underline
            }
        return TerminalCursor(shape: shape, blinks: cursorBlinks)
    }

    /// The installed families a terminal can use, by name.
    static let monospacedFamilies: [String] = {
        let names = NSFontManager.shared.availableFontNames(with: .fixedPitchFontMask) ?? []
        let families = Set(names.compactMap { NSFont(name: $0, size: 12)?.familyName })
        return families.filter { !$0.hasPrefix(".") }.sorted()
    }()
}

extension NSColor {
    convenience init?(hex: String) {
        guard let rgb = RGB(hex: hex) else { return nil }
        self.init(
            srgbRed: CGFloat(rgb.red) / 255, green: CGFloat(rgb.green) / 255, blue: CGFloat(rgb.blue) / 255, alpha: 1)
    }

    /// `#rrggbb` in sRGB, resolved for the look the app has now.
    @MainActor
    var hex: String? {
        var resolved: NSColor?
        NSApp.effectiveAppearance.performAsCurrentDrawingAppearance {
            resolved = usingColorSpace(.sRGB)
        }
        return resolved.map { RGB(sRGB: $0).hex }
    }
}

extension RGB {
    /// From a color in the sRGB color space.
    init(sRGB color: NSColor) {
        func byte(_ component: CGFloat) -> UInt8 { UInt8((min(max(component, 0), 1) * 255).rounded()) }
        self.init(red: byte(color.redComponent), green: byte(color.greenComponent), blue: byte(color.blueComponent))
    }
}
