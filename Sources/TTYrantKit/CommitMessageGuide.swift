import Foundation

/// What the commit box says of a message's shape, when asked to: git's
/// habit of a short summary line, a blank line, then a body wrapped short.
public enum CommitMessageGuide {
    /// The first thing that breaks the habit, in a few words; nil when
    /// nothing does.
    public static func problem(
        in message: String, subjectLength: Int = Appearance.commitSubjectLength,
        bodyLength: Int = Appearance.commitBodyLength
    ) -> String? {
        let lines = message.split(separator: "\n", omittingEmptySubsequences: false)
        guard let subject = lines.first else { return nil }
        if subject.count > subjectLength {
            return "The summary is \(subject.count) characters; keep it to \(subjectLength)."
        }
        if lines.count > 1, !lines[1].trimmingCharacters(in: .whitespaces).isEmpty {
            return "Leave line 2 blank, between the summary and the body."
        }
        if let index = lines.indices.dropFirst(2).first(where: { lines[$0].count > bodyLength }) {
            return "Line \(index + 1) is \(lines[index].count) characters; wrap at \(bodyLength)."
        }
        return nil
    }
}
