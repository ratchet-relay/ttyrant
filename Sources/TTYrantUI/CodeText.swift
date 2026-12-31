import DatabaseDriver
import SwiftUI
import TTYrantKit

/// Code to read, in the colors the editors have. For what a dialog shows of it.
struct CodeText: View {
    let text: String
    let tokens: [CodeToken]

    init(sql: String, dialect: SQLDialect?) {
        text = sql
        tokens = SQLSyntax(dialect: dialect).read(sql)
    }

    var body: some View {
        Text(Self.colored(text, tokens, ChromeColors.shared.code)).foregroundStyle(Color.part(.text))
    }

    /// The text with its tokens colored; the rest takes the color of the view.
    static func colored(_ text: String, _ tokens: [CodeToken], _ colors: CodeColors) -> AttributedString {
        let length = text.utf16.count
        var result = AttributedString()
        var position = 0
        func piece(_ start: Int, _ end: Int) -> AttributedString {
            let from = String.Index(utf16Offset: start, in: text)
            let to = String.Index(utf16Offset: end, in: text)
            return AttributedString(String(text[from..<to]))
        }
        for token in tokens {
            let start = max(token.range.location, position)
            let end = min(token.range.location + token.range.length, length)
            guard start < end else { continue }
            if start > position { result += piece(position, start) }
            var colored = piece(start, end)
            colored.foregroundColor = colors.color(token.kind)
            if let style = colors.styles[token.kind] {
                var intent: InlinePresentationIntent = []
                if style.contains(.italic) { intent.insert(.emphasized) }
                if style.contains(.bold) { intent.insert(.stronglyEmphasized) }
                if !intent.isEmpty { colored.inlinePresentationIntent = intent }
                if style.contains(.underline) { colored.underlineStyle = .single }
                if style.contains(.strikethrough) { colored.strikethroughStyle = .single }
            }
            result += colored
            position = end
        }
        if position < length { result += piece(position, length) }
        return result
    }
}

/// The SQL a dialog is about to run, to read and copy. It scrolls when it is long.
struct DialogSQL: View {
    let sql: String
    let dialect: SQLDialect?
    var height: CGFloat = 260

    var body: some View {
        ScrollView {
            CodeText(sql: sql, dialect: dialect)
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
        }
        .frame(height: height)
        .background(Color.part(.card), in: RoundedRectangle(cornerRadius: 6))
    }
}
