import Foundation

/// The man page of a command named in a terminal.
public enum ManPage {
    /// The command that opens the page for the selected text, when that is
    /// one word a command could be called. The word goes on a shell's command
    /// line, so nothing a shell would read as something else gets through,
    /// nor a leading dash, which `man` would take for an option.
    public static func command(for selection: String) -> String? {
        let word = selection.trimmingCharacters(in: .whitespacesAndNewlines)
        guard word.wholeMatch(of: /[A-Za-z0-9_][A-Za-z0-9_.+:\-]*/) != nil, word.contains(where: \.isLetter) else { return nil }
        return "man \(word)"
    }
}
