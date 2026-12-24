import Foundation
import PluginKit

/// What a plugin's tickets look like, from its manifest. The app does the
/// matching, so that the plugin gets the matched text and never the rest.
public struct TicketPattern: Equatable, Sendable {
    /// Where the app looks.
    public enum Place: String, CaseIterable, Sendable {
        case prompt
        case branch
        /// The title of a pull request the session opened.
        case title
        /// What the user pasted to add a ticket by hand.
        case pasted
    }

    /// What it finds, in words for the user.
    public var label: String
    /// A regular expression. With a group named `ticket`, that is what is
    /// sent, and the rest is only what has to be around it.
    ///
    /// It can have blanks, such as `{project}`, for the running plugin to fill.
    public var expression: String
    public var places: Set<Place>

    /// The names of its blanks. Until all are filled it matches nothing.
    public var blanks: Set<String> { Set(Self.blanks(in: expression).map(\.name)) }

    public init(label: String, expression: String, places: Set<Place>) {
        self.label = label
        self.expression = expression
        self.places = places
    }

    /// Not a quantifier, which has digits, nor the braces of `\p{Lu}`, `\N{...}` or `\x{...}`.
    private static let blank = try! NSRegularExpression(pattern: #"(?<!\\[pPNx])\{([a-z]+)\}"#)

    private static func blanks(in expression: String) -> [(name: String, range: Range<String.Index>)] {
        blank.matches(in: expression, range: NSRange(expression.startIndex..., in: expression)).compactMap {
            guard let whole = Range($0.range, in: expression), let name = Range($0.range(at: 1), in: expression)
            else { return nil }
            return (String(expression[name]), whole)
        }
    }

    /// The expression with its blanks filled, each value taken literally; nil
    /// while one has no values.
    func filled(with values: [String: [String]]) throws -> NSRegularExpression? {
        var filled = expression
        for blank in Self.blanks(in: expression).reversed() {
            let plain = (values[blank.name] ?? []).filter(Self.isPlain)
            guard !plain.isEmpty else { return nil }
            let choices = plain.map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|")
            filled.replaceSubrange(blank.range, with: "(?:\(choices))")
        }
        return try NSRegularExpression(pattern: filled)
    }

    private static func isPlain(_ value: String) -> Bool {
        !value.isEmpty && value.count <= 100 && !value.contains(where: \.isWhitespace)
    }
}

// MARK: Reading the manifest

extension TicketPattern {
    /// Leaves out the places this build does not know, and a pattern for none but those.
    static func read(_ json: JSON?) throws -> [TicketPattern] {
        guard let json else { return [] }
        guard case .array(let entries) = json else {
            throw PluginManifest.Problem("The \"patterns\" of its tickets are not a list.")
        }
        return try entries.compactMap { entry in
            guard let label = entry["label"]?.text, !label.isEmpty else {
                throw PluginManifest.Problem("One of its ticket patterns has no label.")
            }
            guard let expression = entry["match"]?.text, !expression.isEmpty else {
                throw PluginManifest.Problem("Its ticket pattern \"\(label)\" has no \"match\".")
            }
            guard case .array(let names) = entry["in"], !names.isEmpty else {
                throw PluginManifest.Problem("Its ticket pattern \"\(label)\" does not say where to look.")
            }
            let pattern = TicketPattern(
                label: label, expression: expression, places: Set(names.compactMap { $0.text.flatMap(Place.init) }))
            let examples = Dictionary(uniqueKeysWithValues: pattern.blanks.map { ($0, ["x"]) })
            guard (try? pattern.filled(with: examples)) != nil else {
                throw PluginManifest.Problem("Its ticket pattern \"\(label)\" is not a valid regular expression.")
            }
            return pattern.places.isEmpty ? nil : pattern
        }
    }
}
