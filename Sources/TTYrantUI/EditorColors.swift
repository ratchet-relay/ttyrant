import AppKit
import TTYrantKit

/// The colors an editor draws code in, whatever its language: from the
/// theme's sixteen colors, so that code follows the theme as the terminal does.
struct EditorColors: Equatable {
    var text: NSColor
    var keyword: NSColor
    var string: NSColor
    var number: NSColor
    var comment: NSColor
    var quotedIdentifier: NSColor
    var parameter: NSColor
    var typeName: NSColor

    init(_ appearance: Appearance) {
        let text = NSColor(hex: appearance.textHex) ?? .textColor
        let palette = appearance.ansiHexes
        func color(_ index: Int, _ fallback: NSColor) -> NSColor {
            palette.indices.contains(index) ? NSColor(hex: palette[index]) ?? fallback : fallback
        }
        self.text = text
        keyword = color(12, .systemBlue)
        string = color(2, .systemGreen)
        number = color(3, .systemYellow)
        comment = color(8, text.withAlphaComponent(0.5))
        quotedIdentifier = color(6, .systemTeal)
        // Some light themes have a pink too pale to read on their background.
        if let own = palette.indices.contains(13) ? RGB(hex: palette[13]) : nil,
            let background = RGB(hex: appearance.backgroundHex), let ink = RGB(hex: appearance.textHex)
        {
            parameter = NSColor(hex: own.readable(on: background, toward: ink).hex) ?? .systemPurple
        } else {
            parameter = .systemPurple
        }
        typeName = color(14, .systemCyan)
    }

    func color(_ kind: CodeToken.Kind) -> NSColor {
        switch kind {
        case .keyword: keyword
        case .string: string
        case .number, .variable: number
        case .comment: comment
        case .quotedName, .option: quotedIdentifier
        case .parameter: parameter
        case .typeName, .command: typeName
        }
    }
}
