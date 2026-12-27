import Foundation

/// How an editor of code indents in one language: with tabs or with spaces,
/// and how wide. The width is how wide a tab looks, how many spaces one
/// indent is written with, and how many spaces of a line count as one.
public struct CodeIndent: Equatable, Sendable {
    public var usesSpaces: Bool
    public var width: Int

    /// What every language has until the user chooses otherwise.
    public static let standard = CodeIndent()
    public static let widths = 1...16

    public init(usesSpaces: Bool = false, width: Int = 4) {
        self.usesSpaces = usesSpaces
        self.width = width
    }

    /// One indent, as it is written.
    public var text: String { usesSpaces ? String(repeating: " ", count: width) : "\t" }

    /// What Tab writes at a column: a tab, or the spaces up to where a tab
    /// would end.
    public func tab(atColumn column: Int) -> String {
        usesSpaces ? String(repeating: " ", count: width - column % width) : "\t"
    }

    /// The column of `location`, counted from the start of its line in UTF-16
    /// units, with each tab taken to where it ends.
    public func column(of location: Int, in text: NSString) -> Int {
        var at = text.lineRange(for: NSRange(location: location, length: 0)).location
        var column = 0
        while at < location {
            column += text.character(at: at) == 9 ? width - column % width : 1
            at += 1
        }
        return column
    }

    /// How long the first indent of a line is: a tab with the few spaces
    /// before it, or as many spaces as one takes, or those there are. It goes
    /// by what the line has, whichever of the two is written here.
    public func firstIndent(of line: NSRange, in text: NSString) -> Int {
        var length = 0
        while length < min(line.length, width) {
            switch text.character(at: line.location + length) {
            case 9: return length + 1
            case 32: length += 1
            default: return length
            }
        }
        return length
    }

    /// How long the last indent of a line's indentation is, the one Return
    /// adds at its end: what is written here when it ends in that, else a
    /// tab, or the spaces back to where a tab would have started.
    public func lastIndent(of indentation: NSRange, in text: NSString) -> Int {
        let end = NSMaxRange(indentation)
        let one = self.text as NSString
        if indentation.length >= one.length,
            text.substring(with: NSRange(location: end - one.length, length: one.length)) == one as String
        {
            return one.length
        }
        guard indentation.length > 0 else { return 0 }
        if text.character(at: end - 1) == 9 { return 1 }
        var spaces = 0
        while spaces < indentation.length, text.character(at: end - 1 - spaces) == 32 { spaces += 1 }
        return min(spaces, (column(of: end, in: text) - 1) % width + 1)
    }
}
