import AppKit
import TTYrantKit

/// The colors an editor draws code in, whatever its language, and the styles
/// with them: the theme's own for code, or else from its sixteen colors, so
/// that code follows the theme as the terminal does.
struct EditorColors: Equatable {
    var text: NSColor
    var keyword: NSColor
    var string: NSColor
    var number: NSColor
    var comment: NSColor
    var quotedIdentifier: NSColor
    var parameter: NSColor
    var typeName: NSColor
    var variable: NSColor
    var command: NSColor
    var option: NSColor
    /// The kinds drawn in more than a color.
    var styles: [CodeToken.Kind: CodeStyle]

    init(_ appearance: Appearance) {
        let text = NSColor(hex: appearance.textHex) ?? .textColor
        let colors = appearance.colors
        func color(_ kind: CodeToken.Kind) -> NSColor { NSColor(hex: colors.codeColor(of: kind)) ?? text }
        self.text = text
        keyword = color(.keyword)
        string = color(.string)
        number = color(.number)
        comment = color(.comment)
        quotedIdentifier = color(.quotedName)
        parameter = color(.parameter)
        typeName = color(.typeName)
        variable = color(.variable)
        command = color(.command)
        option = color(.option)
        styles = colors.codeStyles
    }

    func color(_ kind: CodeToken.Kind) -> NSColor {
        switch kind {
        case .keyword: keyword
        case .string: string
        case .number: number
        case .variable: variable
        case .comment: comment
        case .quotedName: quotedIdentifier
        case .option: option
        case .parameter: parameter
        case .typeName: typeName
        case .command: command
        }
    }

}

extension CodeStyle {
    /// `font` in this style, where its family has one.
    func font(from font: NSFont) -> NSFont {
        var styled = font
        if contains(.bold) { styled = NSFontManager.shared.convert(styled, toHaveTrait: .boldFontMask) }
        if contains(.italic) { styled = NSFontManager.shared.convert(styled, toHaveTrait: .italicFontMask) }
        return styled
    }

    /// What an editor draws it with over the text, in the color of its kind.
    /// A font in the text itself is laid out again, and AppKit then takes
    /// 1.4 to 5 ms longer for every key (measured 2026-12-27); as a temporary
    /// attribute a font is not drawn at all. So italic is the font's letters
    /// slanted and bold is the letters with a line around them, which cost nothing.
    func painted(in color: NSColor) -> [NSAttributedString.Key: Any] {
        var painted = lines
        if contains(.italic) { painted[.obliqueness] = 0.2 }
        if contains(.bold) {
            // Negative fills the letters too. In hundredths of the font's size: 4 is as heavy as the system font's bold.
            painted[.strokeWidth] = -4.0
            painted[.strokeColor] = color
        }
        return painted
    }

    /// Every key `painted(in:)` can give, and the color.
    static let paintedKeys: [NSAttributedString.Key] = [
        .foregroundColor, .underlineStyle, .strikethroughStyle, .obliqueness, .strokeWidth, .strokeColor,
    ]

    /// The lines it draws, which are no matter of the font.
    var lines: [NSAttributedString.Key: Any] {
        var lines: [NSAttributedString.Key: Any] = [:]
        if contains(.underline) { lines[.underlineStyle] = NSUnderlineStyle.single.rawValue }
        if contains(.strikethrough) { lines[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        return lines
    }
}
