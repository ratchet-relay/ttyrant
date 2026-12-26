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
    /// Empty for a line outside the diff, from a file shown whole.
    public var sign: String
    /// Whether the line is far from any change, so the agent's diff does not have it.
    public var isOutsideDiff: Bool { sign.isEmpty && action == nil }
    public var text: String
    public var created: Date
    /// When it went to Claude; nil while it waits to be sent.
    public var sent: Date?
    /// When Send typed it into Claude's prompt without submitting it. The
    /// next prompt submitted settles it: sent if that prompt holds it,
    /// waiting to be sent again if not.
    public var typed: Date?

    /// Neither sent nor typed into Claude's prompt.
    public var isUnsent: Bool { sent == nil && typed == nil }

    /// Whether a submitted prompt still holds it: a comment's text, or a
    /// note's file on a line of its own. Spacing may differ, as the prompt
    /// may have been edited before it was sent.
    public func isIn(prompt: String) -> Bool {
        if action != nil {
            return prompt.split(whereSeparator: \.isNewline).contains { line in
                let item = line.trimmingCharacters(in: .whitespaces)
                return item.hasPrefix("- ") && (item == "- " + path || item.hasSuffix("/" + path))
            }
        }
        let squeezed = { (text: String) in text.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        let words = squeezed(text)
        return !words.isEmpty && squeezed(prompt).contains(words)
    }
    /// Set when this is no comment on a line but word of what the user did
    /// to the whole file, told to Claude with the comments.
    public var action: Action?

    public enum Action: String, Codable, Sendable {
        /// The file was put back as it was before the turn.
        case reverted
        /// The turn's version of a reverted file was put back.
        case putBack
    }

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

    /// Word of what the user did to a whole file.
    public static func note(_ action: Action, root: String, path: String, created: Date = Date()) -> ReviewComment {
        var note = ReviewComment(root: root, path: path, line: nil, oldLine: nil, code: "", sign: " ", text: "", created: created)
        note.action = action
        return note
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

    /// One prompt holding every comment, in the order given: first the
    /// files reverted or put back, then for each line its place, the line
    /// quoted, and the comment. Files in more than one working tree are
    /// named in full.
    public static func prompt(_ comments: [ReviewComment]) -> String {
        guard !comments.isEmpty else { return "" }
        let showingRoot = Set(comments.map(\.root)).count > 1
        var sections: [String] = []
        let headings: [(Action, String)] = [
            (
                .reverted,
                "I reverted your changes to these files, back to how they were before you made them. Leave them as they are, and check whether anything else you changed depended on them:"
            ),
            (.putBack, "I put back your changes to these files, which I had reverted:"),
        ]
        for (action, heading) in headings {
            let files = comments.filter { $0.action == action }.map { note in
                "- " + (showingRoot ? (note.root as NSString).appendingPathComponent(note.path) : note.path)
            }
            if !files.isEmpty { sections.append(([heading] + files).joined(separator: "\n")) }
        }
        let lines = comments.filter { $0.action == nil }
        if !lines.isEmpty {
            let heading =
                lines.count == 1
                ? "I reviewed your changes and left a comment on a line:"
                : "I reviewed your changes and left comments on these lines:"
            let items = lines.map { comment in
                let code = comment.code.isEmpty ? "" : "\n> \(comment.sign == " " ? "" : comment.sign)\(comment.code)"
                return "\(comment.location(showingRoot: showingRoot))\(comment.isOutsideDiff ? " (not in your diff)" : "")\(code)\n\(comment.text.trimmingCharacters(in: .whitespacesAndNewlines))"
            }
            sections.append(([heading] + items).joined(separator: "\n\n"))
        }
        return sections.joined(separator: "\n\n")
    }
}
