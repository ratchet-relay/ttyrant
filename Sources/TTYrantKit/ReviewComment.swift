import Foundation

/// A note the user left on one line of a turn's changes, for Claude.
public struct ReviewComment: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    /// The working tree and the file, relative to it, that the line is in.
    public var root: String
    public var path: String
    /// The line's number in the file after the turn; nil for a deleted line.
    public var line: Int?
    /// Its number before the turn; nil for an added line.
    public var oldLine: Int?
    /// The line as it read in the diff, quoted back to Claude.
    public var code: String
    /// Whether the line was added or deleted, or is context: "+", "-" or " ".
    public var sign: String
    public var text: String
    public var created: Date
    /// When it went to Claude; nil while it waits to be sent.
    public var sent: Date?

    public init(
        id: UUID = UUID(), root: String, path: String, line: Int?, oldLine: Int?, code: String, sign: String, text: String,
        created: Date = Date()
    ) {
        self.id = id
        self.root = root
        self.path = path
        self.line = line
        self.oldLine = oldLine
        self.code = code
        self.sign = sign
        self.text = text
        self.created = created
    }

    /// Whether it sits on a diff line with these numbers: by the new number,
    /// or by the old one for a deleted line.
    public func isOn(line new: Int?, old: Int?) -> Bool {
        if let line { return line == new }
        return new == nil && oldLine == old
    }

    /// Where the line is, as Claude reads it: `path:12`, or for a deleted
    /// line `path, deleted line 12`.
    public func location(showingRoot: Bool) -> String {
        let file = showingRoot ? (root as NSString).appendingPathComponent(path) : path
        if let line { return "\(file):\(line)" }
        return oldLine.map { "\(file), deleted line \($0)" } ?? file
    }

    /// One prompt holding every comment, in the order given: the place, the
    /// line quoted, then the comment. Files in more than one working tree
    /// are named in full.
    public static func prompt(_ comments: [ReviewComment]) -> String {
        guard !comments.isEmpty else { return "" }
        let showingRoot = Set(comments.map(\.root)).count > 1
        let heading =
            comments.count == 1
            ? "I reviewed your changes and left a comment on a line:"
            : "I reviewed your changes and left comments on these lines:"
        let items = comments.map { comment in
            let code = comment.code.isEmpty ? "" : "\n> \(comment.sign == " " ? "" : comment.sign)\(comment.code)"
            return "\(comment.location(showingRoot: showingRoot))\(code)\n\(comment.text.trimmingCharacters(in: .whitespacesAndNewlines))"
        }
        return ([heading] + items).joined(separator: "\n\n")
    }
}
