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

    /// The installed families a terminal can use, by name. The first use
    /// opens every installed font, so Settings starts it off the main thread:
    /// only Core Text here, no AppKit.
    static let monospacedFamilies: [String] = {
        let listed = CTFontManagerCopyAvailableFontFamilyNames() as? [String] ?? []
        // macOS comes with Courier but leaves it out of its lists.
        return Set(listed + ["Courier"])
            .filter { !$0.hasPrefix(".") && isMonospaced(family: $0) }
            .sorted()
    }()

    /// Whether the family is installed and its regular font is monospaced.
    static func isMonospaced(family: String) -> Bool {
        let descriptor = CTFontDescriptorCreateWithAttributes([kCTFontFamilyNameAttribute: family] as CFDictionary)
        let font = CTFontCreateWithFontDescriptor(descriptor, 12, nil)
        // For a family that is not installed Core Text opens another one.
        return CTFontCopyFamilyName(font) as String == family && isMonospaced(font)
    }

    /// Whether the font says that it is monospaced or gives all of ASCII one width.
    /// Patched fonts with wide icons, such as most Nerd Fonts, do not say so.
    static func isMonospaced(_ font: CTFont) -> Bool {
        if CTFontGetSymbolicTraits(font).contains(.traitMonoSpace) { return true }

        let characters = (UniChar(0x20)...0x7E).map { $0 }
        var glyphs = [CGGlyph](repeating: 0, count: characters.count)
        guard CTFontGetGlyphsForCharacters(font, characters, &glyphs, characters.count) else { return false }
        var advances = [CGSize](repeating: .zero, count: glyphs.count)
        CTFontGetAdvancesForGlyphs(font, .horizontal, glyphs, &advances, glyphs.count)
        let width = advances[0].width
        return width > 0 && advances.allSatisfy { abs($0.width - width) < 0.01 }
    }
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
