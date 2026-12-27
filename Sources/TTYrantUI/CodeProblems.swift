import AppKit

/// Something wrong with part of the text, as whoever read the text found it.
struct CodeProblem: Equatable {
    enum Severity: Equatable {
        case error, warning
    }

    /// In UTF-16 units of the text it was found in.
    var range: NSRange
    var message: String
    var severity = Severity.error
    /// Of the text it was found in, which the editor's `version` was then.
    /// For a text that has changed since, it is not shown: where it points
    /// is no longer known.
    var version: Int
    /// Whether it stays where it is in the text while that changes, until its
    /// source says otherwise.
    var movesWithText = false
}

/// The problems of an editor's text, from every source that reports some,
/// and how they show: an underline, the line's number in its color, the
/// message when the pointer rests on it, and a rotor and an announcement
/// for VoiceOver.
@MainActor
final class CodeProblems: NSObject, NSViewToolTipOwner, @preconcurrency NSAccessibilityCustomRotorItemSearchDelegate {
    private weak var view: CodeTextView?
    private var bySource: [String: [CodeProblem]] = [:]
    /// What is marked, in the order of the text.
    private(set) var shown: [CodeProblem] = []
    /// What VoiceOver was last asked to say.
    private(set) var announced: String?
    /// Where they are once the change being made is, for those that move with it.
    private var moved: [String: [CodeProblem]]?
    private var areTipsPlaced = false
    private lazy var rotor = NSAccessibilityCustomRotor(label: "Problems", itemSearchDelegate: self)

    init(_ view: CodeTextView) { self.view = view }

    /// Replaces what `source` reported before, and leaves what others did.
    func set(_ problems: [CodeProblem], from source: String) {
        guard let view else { return }
        let length = view.string.utf16.count
        let current = problems.filter { $0.version == view.version && $0.range.length > 0 && NSMaxRange($0.range) <= length }
        guard !current.isEmpty || bySource[source] != nil else { return }
        let had = bySource[source] ?? []
        bySource[source] = current.isEmpty ? nil : current
        show()
        // One that moved with the text was said when it was found.
        let new = current.filter { problem in
            !had.contains { $0 == problem || (problem.movesWithText && $0.message == problem.message) }
        }
        if let first = new.first { announce(new.count == 1 ? first.message : "\(new.count) problems. \(first.message)") }
    }

    /// `range` of the text is about to be `length` long.
    func move(through range: NSRange, to length: Int) {
        guard !bySource.isEmpty else { return }
        moved = (moved ?? bySource).mapValues { problems in
            problems.filter(\.movesWithText).map { problem in
                var problem = problem
                var (start, end) = (problem.range.location, NSMaxRange(problem.range))
                let delta = length - range.length
                if start >= NSMaxRange(range) { start += delta } else if start > range.location { start = range.location + length }
                // What is written right after it is not in it.
                if end > range.location { end = end >= NSMaxRange(range) ? end + delta : range.location }
                problem.range = NSRange(location: start, length: max(0, end - start))
                return problem
            }
        }
    }

    /// The text is another: the problems of the one before go, as nothing
    /// says yet where they are now, but for those that move with it.
    func textChanged() {
        let moved = moved ?? [:]
        self.moved = nil
        guard !bySource.isEmpty, let view else { return }
        for (source, problems) in bySource {
            var current = problems.filter { $0.version == view.version }
            if current.isEmpty {
                current = (moved[source] ?? []).filter { $0.range.length > 0 && NSMaxRange($0.range) <= view.string.utf16.count }
                for index in current.indices { current[index].version = view.version }
            }
            bySource[source] = current.isEmpty ? nil : current
        }
        show()
    }

    /// The rows of the text are others, as after another width or font.
    func layoutChanged() {
        guard !shown.isEmpty, areTipsPlaced else { return }
        areTipsPlaced = false
        // Not while the text is being laid out, which asking for the rows does again.
        Task { @MainActor [weak self] in self?.placeTips() }
    }

    private static func color(_ severity: CodeProblem.Severity) -> NSColor {
        severity == .error ? .systemRed : .systemYellow
    }

    private func show() {
        guard let view, let layout = view.layoutManager else { return }
        let whole = NSRange(location: 0, length: view.string.utf16.count)
        for key in [NSAttributedString.Key.underlineStyle, .underlineColor] {
            layout.removeTemporaryAttribute(key, forCharacterRange: whole)
        }
        // A theme can underline a kind of code, with the same attribute.
        view.coloring.underlineAgain()
        shown = bySource.values.joined().sorted {
            ($0.range.location, $0.range.length, $0.message) < ($1.range.location, $1.range.length, $1.message)
        }
        var lines: [Int: NSColor] = [:]
        mark(within: whole, layout)
        for severity in [CodeProblem.Severity.warning, .error] {
            for problem in shown where problem.severity == severity {
                guard let numbers = view.lineNumbers else { continue }
                for line in numbers.number(at: problem.range.location)...numbers.number(at: NSMaxRange(problem.range) - 1) {
                    lines[line] = Self.color(severity)
                }
            }
        }
        view.lineNumbers?.marks = lines
        view.setAccessibilityCustomRotors(shown.isEmpty ? [] : [rotor])
        placeTips()
    }

    /// Underlines the part of each problem that is in `range`, over what a
    /// theme underlines there.
    private func mark(within range: NSRange, _ layout: NSLayoutManager) {
        // An error's color is over a warning's, where they meet.
        for severity in [CodeProblem.Severity.warning, .error] {
            for problem in shown where problem.severity == severity {
                let part = NSIntersectionRange(problem.range, range)
                guard part.length > 0 else { continue }
                layout.removeTemporaryAttribute(.underlineColor, forCharacterRange: part)
                layout.addTemporaryAttributes(
                    [.underlineStyle: NSUnderlineStyle.thick.rawValue, .underlineColor: Self.color(severity)], forCharacterRange: part)
            }
        }
    }

    /// The text of these ranges was colored again, which took its marks off.
    func markAgain(in ranges: [NSRange]) {
        guard !shown.isEmpty, let view, let layout = view.layoutManager else { return }
        let whole = NSRange(location: 0, length: view.string.utf16.count)
        for range in ranges { mark(within: NSIntersectionRange(range, whole), layout) }
    }

    // MARK: The message under the pointer

    private func placeTips() {
        guard let view, let layout = view.layoutManager, let container = view.textContainer else { return }
        view.removeAllToolTips()
        areTipsPlaced = true
        let origin = view.textContainerOrigin
        for problem in shown {
            let glyphs = layout.glyphRange(forCharacterRange: problem.range, actualCharacterRange: nil)
            layout.enumerateEnclosingRects(
                forGlyphRange: glyphs, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: container
            ) { rect, _ in
                view.addToolTip(rect.offsetBy(dx: origin.x, dy: origin.y), owner: self, userData: nil)
            }
        }
    }

    /// What is wrong where `point` is, in the editor: every message there, each in its line.
    func message(at point: NSPoint) -> String? {
        guard let view, let layout = view.layoutManager, let container = view.textContainer, !shown.isEmpty else { return nil }
        let origin = view.textContainerOrigin
        let inText = NSPoint(x: point.x - origin.x, y: point.y - origin.y)
        let glyph = layout.glyphIndex(for: inText, in: container, fractionOfDistanceThroughGlyph: nil)
        guard layout.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container).contains(inText)
        else { return nil }
        let at = layout.characterIndexForGlyph(at: glyph)
        let messages = shown.filter { NSLocationInRange(at, $0.range) }.map(\.message)
        return messages.isEmpty ? nil : messages.joined(separator: "\n")
    }

    func view(
        _ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData data: UnsafeMutableRawPointer?
    ) -> String {
        message(at: point) ?? ""
    }

    // MARK: VoiceOver

    private func announce(_ text: String) {
        guard let view else { return }
        announced = text
        NSAccessibility.post(
            element: view, notification: .announcementRequested,
            userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    /// Each place with a problem, once, with all that is wrong there.
    private var places: [(range: NSRange, label: String)] {
        var places: [(range: NSRange, label: String)] = []
        for problem in shown {
            let label = (problem.severity == .error ? "Error: " : "Warning: ") + problem.message
            if let last = places.indices.last, places[last].range == problem.range {
                places[last].label += "\n" + label
            } else {
                places.append((problem.range, label))
            }
        }
        return places
    }

    /// The place after the one VoiceOver is at, or before it, and the first or the last one from nowhere.
    func place(from current: NSRange?, forward: Bool) -> (range: NSRange, label: String)? {
        let places = places
        guard let current, current.location != NSNotFound else { return forward ? places.first : places.last }
        func isAfter(_ range: NSRange) -> Bool { (range.location, range.length) > (current.location, current.length) }
        func isBefore(_ range: NSRange) -> Bool { (range.location, range.length) < (current.location, current.length) }
        return forward ? places.first { isAfter($0.range) } : places.last { isBefore($0.range) }
    }

    func rotor(
        _ rotor: NSAccessibilityCustomRotor, resultFor searchParameters: NSAccessibilityCustomRotor.SearchParameters
    ) -> NSAccessibilityCustomRotor.ItemResult? {
        guard let view,
            let place = place(from: searchParameters.currentItem?.targetRange, forward: searchParameters.searchDirection == .next)
        else { return nil }
        let result = NSAccessibilityCustomRotor.ItemResult(targetElement: view)
        result.targetRange = place.range
        result.customLabel = place.label
        return result
    }
}
