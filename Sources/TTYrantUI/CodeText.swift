import DatabaseDriver
import SwiftUI
import TTYrantKit

/// Code to read, in the colors the editors have. For what a dialog shows of it.
struct CodeText: View {
    let text: String
    let tokens: [CodeToken]
    /// Where the database says it is wrong.
    let mark: NSRange?

    init(sql: String, dialect: SQLDialect?, mark: NSRange? = nil) {
        text = sql
        self.mark = mark
        tokens = SQLSyntax(dialect: dialect).read(sql)
    }

    var body: some View {
        Text(shown).foregroundStyle(Color.part(.text))
    }

    /// The text with its colors, the line that is wrong tinted and the mark underlined.
    var shown: AttributedString {
        var shown = Self.colored(text, tokens, ChromeColors.shared.code)
        guard let mark else { return shown }
        if let line = Range((text as NSString).lineRange(for: mark), in: shown) {
            shown[line].backgroundColor = Color.part(.failure).opacity(0.18)
        }
        if let range = Range(mark, in: shown) {
            shown[range].underlineStyle = Text.LineStyle(pattern: .solid, color: .part(.failure))
        }
        return shown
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
    /// Where the database says it is wrong. It is scrolled to.
    var mark: NSRange?
    /// From a refusal until the user scrolls, the mark is kept in sight.
    @State private var isFollowing = false

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                CodeText(sql: sql, dialect: dialect, mark: mark)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(alignment: .topLeading) { end }
                    .font(.system(.callout, design: .monospaced))
                    .padding(10)
            }
            .onChange(of: mark) { _, mark in
                isFollowing = mark != nil
                follow(scroll)
            }
            // A scroll bar that appears makes the text narrower, so lines before the mark wrap again and move it.
            .onScrollGeometryChange(for: CGSize.self) { $0.contentSize } action: { _, _ in follow(scroll) }
            .onScrollPhaseChange { _, phase in
                if phase == .tracking || phase == .interacting { isFollowing = false }
            }
        }
        .frame(height: height)
        .background(Color.part(.card), in: RoundedRectangle(cornerRadius: 6))
    }

    private func follow(_ scroll: ScrollViewProxy) {
        guard isFollowing else { return }
        // Once it is laid out where the mark is now.
        Task {
            if isFollowing { scroll.scrollTo(Self.end, anchor: .center) }
        }
    }

    private static let end = "end of the mark"

    /// What to scroll to: the last line of the text up to the end of the mark, which wraps as the text itself does.
    /// Gone once the user scrolls: on a busy main queue SwiftUI can still hold on to it then, and would scroll back.
    private var end: some View {
        Text(mark.map { (sql as NSString).substring(to: NSMaxRange($0)) } ?? "")
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .hidden()
            .overlay(alignment: .bottom) {
                if isFollowing { Color.clear.frame(height: 14).id(Self.end) }
            }
            .accessibilityHidden(true)
    }
}
