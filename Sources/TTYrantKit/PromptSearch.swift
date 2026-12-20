import Foundation

/// How to find a prompt the user gave Claude in its pane's scrollback.
/// Claude draws each past prompt on its own line after a `>` mark and wraps
/// it itself, so only the start of its first line is sure to be on one
/// terminal line.
public struct PromptSearch: Equatable, Sendable {
    /// Regular expressions to try in turn: the prompt after Claude's mark,
    /// then the bare words, in case the mark is drawn another way.
    public let patterns: [String]
    /// How many later matches to pass over, counting up from the bottom:
    /// the later prompts that start the same way.
    public let skipping: Int

    /// The most characters of the prompt to look for: fewer than the
    /// narrowest pane gives a line.
    static let keyLength = 32

    /// The search for `prompts[index]`. Nil when there is nothing to find.
    public init?(prompts: [Agent.Prompt], index: Int) {
        guard prompts.indices.contains(index), let key = Self.key(prompts[index].text) else { return nil }
        let words = key.split(separator: " ").map { NSRegularExpression.escapedPattern(for: String($0)) }
        let body = words.joined(separator: "\\s+")
        patterns = ["^\\s*[>❯›]\\s+" + body, body]
        skipping = prompts[(index + 1)...].filter { Self.key($0.text)?.hasPrefix(key) == true }.count
    }

    /// The first words of the prompt's first line, as many as fit in
    /// `keyLength` (the first word whole however long).
    static func key(_ text: String) -> String? {
        let firstLine = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        var key = ""
        for word in firstLine.split(whereSeparator: \.isWhitespace) {
            if key.isEmpty {
                key = String(word)
            } else if key.count + 1 + word.count <= keyLength {
                key += " " + word
            } else {
                break
            }
        }
        return key.isEmpty ? nil : key
    }
}
