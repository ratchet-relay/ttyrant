import AppKit
import DatabaseDriver

/// All that a run said, in the order the server sent it: its messages, the counts between them, and its errors.
struct RunMessages: Equatable {
    struct Line: Equatable {
        enum Kind: Equatable { case message, count, error }
        var kind: Kind
        var text: String
        /// Where in the editor's text an error is, as it was when it ran.
        var place: NSRange?
    }

    private(set) var lines: [Line] = []

    init() {}

    /// Only what the app has to say, or nothing.
    init(note: String?) { lines = note.map { [Line(kind: .message, text: $0)] } ?? [] }

    /// With an error after it that is not the run's own, such as of a connection that could not be made.
    func adding(problem: String?) -> RunMessages {
        var all = self
        if let problem { all.lines.append(Line(kind: .error, text: problem)) }
        return all
    }

    /// `error` is what ended the run, `before` what the editor has before `sql`, and `note` what the app adds at the end.
    init(_ results: [QueryResult], error: DatabaseError? = nil, sql: String, after before: String, note: String? = nil) {
        let positions = results.flatMap(\.messages).compactMap(\.position) + [error?.position].compactMap { $0 }
        let places = Self.places(of: Set(positions), in: sql, after: before)
        let last = error.map {
            Line(
                kind: $0.kind == .canceled ? .message : .error, text: QueryText.describe($0, in: sql, after: before),
                place: $0.kind == .canceled ? nil : $0.position.flatMap { places[$0]?.range })
        }
        var count = 0
        var isLastIn = last == nil
        // Each result and message is counted, shown or not, as `DatabaseError.place` does.
        func add(_ line: Line?) {
            if !isLastIn, let last, count == error?.place {
                lines.append(last)
                isLastIn = true
            }
            count += 1
            if let line { lines.append(line) }
        }
        func add(_ message: ServerMessage) {
            let found = message.position.flatMap { places[$0] }
            add(Line(kind: message.level == .error ? .error : .message, text: message.text + (found?.name ?? ""), place: found?.range))
        }
        for result in results {
            result.messages.prefix(result.messagesBefore).forEach(add)
            // One that is there only to hold messages did nothing to count.
            let isHolder = result.columns.isEmpty && result.rowsAffected == nil && !result.messages.isEmpty
            add(isHolder ? nil : Line(kind: .count, text: QueryText.count(result)))
            result.messages.dropFirst(result.messagesBefore).forEach(add)
        }
        if !isLastIn, let last { lines.append(last) }
        if let note { lines.append(Line(kind: .message, text: note)) }
    }

    /// Finds all of them in one pass, as a script can be large and fail a thousand times.
    private static func places(of positions: Set<Int>, in sql: String, after before: String) -> [Int: (range: NSRange, name: String)] {
        guard !positions.isEmpty else { return [:] }
        var found: [Int: (range: NSRange, name: String)] = [:]
        var line = 1, column = 1, location = 0
        func pass(_ scalar: Unicode.Scalar) {
            location += UTF16.width(scalar)
            if scalar == "\n" { (line, column) = (line + 1, 1) } else { column += 1 }
        }
        before.unicodeScalars.forEach(pass)
        for (index, scalar) in sql.unicodeScalars.enumerated() {
            if positions.contains(index + 1) {
                found[index + 1] = (NSRange(location: location, length: UTF16.width(scalar)), "\nAt line \(line), column \(column).")
                if found.count == positions.count { break }
            }
            pass(scalar)
        }
        return found
    }
}

/// What a run said, to scroll, select and copy: errors in red, and a click on one goes to its place.
@MainActor
final class MessageText: NSObject, NSTextViewDelegate {
    let scrollView = NSTextView.scrollableTextView()
    /// An error with a place was clicked.
    var onOpen: ((RunMessages.Line) -> Void)?
    private var textColor = NSColor.textColor
    private var font = NSFont.systemFont(ofSize: 12)
    private var shown = RunMessages()
    /// Whether the editor still has the text that ran, so that the places are right.
    private(set) var hasPlaces = false

    private var textView: NSTextView? { scrollView.documentView as? NSTextView }
    var text: String { textView?.string ?? "" }

    override init() {
        super.init()
        scrollView.borderType = .noBorder
        textView?.isEditable = false
        textView?.isRichText = false
        textView?.usesFindBar = true
        textView?.layoutManager?.allowsNonContiguousLayout = true
        textView?.textContainerInset = NSSize(width: PaddedView.padding - 5, height: 6)
        textView?.setAccessibilityLabel("Messages")
        // Red as other errors are, and not the blue of a link.
        textView?.linkTextAttributes = [.cursor: NSCursor.pointingHand]
        textView?.delegate = self
    }

    func apply(font: NSFont, text: NSColor, background: NSColor) {
        (self.font, textColor) = (font, text)
        scrollView.backgroundColor = background
        textView?.backgroundColor = background
        fill()
    }

    func show(_ messages: RunMessages, hasPlaces: Bool) {
        self.hasPlaces = hasPlaces
        shown = messages
        fill()
        textView?.scroll(.zero)
    }

    func scrollToEnd() { textView?.scrollToEndOfDocument(nil) }

    /// The text that ran was edited: where the errors are in it is no longer known.
    func forgetPlaces() {
        guard hasPlaces else { return }
        hasPlaces = false
        guard let storage = textView?.textStorage else { return }
        storage.removeAttribute(.link, range: NSRange(location: 0, length: storage.length))
    }

    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        if let index = (link as? String).flatMap(Int.init), shown.lines.indices.contains(index) { onOpen?(shown.lines[index]) }
        return true
    }

    private func fill() {
        let text = NSMutableAttributedString()
        for (number, line) in shown.lines.enumerated() {
            if number > 0 { text.append(NSAttributedString(string: "\n", attributes: [.font: font])) }
            let color = switch line.kind {
            case .message: textColor
            case .count: textColor.withAlphaComponent(0.6)
            case .error: NSColor.systemRed
            }
            var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
            if hasPlaces, line.place != nil { attributes[.link] = "\(number)" }
            text.append(NSAttributedString(string: line.text, attributes: attributes))
        }
        textView?.textStorage?.setAttributedString(text)
    }
}
