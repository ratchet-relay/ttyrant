import AppKit
import TerminalEngine
import TTYrantKit

extension Appearance {
    /// The font these settings ask for, or the system monospaced one when
    /// the family is not installed.
    var font: NSFont {
        let size = CGFloat(fontSize)
        if let fontFamily, let font = NSFont(descriptor: NSFontDescriptor().withFamily(fontFamily), size: size),
            font.familyName == fontFamily
        {
            return font
        }
        return .monospacedSystemFont(ofSize: size, weight: .regular)
    }

    /// The font for the app's own text, or the system font when the family
    /// is not installed.
    /// The terminal's background, which the window's islands share.
    var backgroundColor: NSColor {
        NSColor(hex: background ?? Appearance.defaultBackground) ?? .black
    }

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
        guard let resolved else { return nil }
        func byte(_ component: CGFloat) -> UInt8 { UInt8((min(max(component, 0), 1) * 255).rounded()) }
        return RGB(red: byte(resolved.redComponent), green: byte(resolved.greenComponent), blue: byte(resolved.blueComponent)).hex
    }
}
