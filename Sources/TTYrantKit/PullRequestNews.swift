import Foundation

/// What Claude is told of the pull requests its session opened. The words are
/// all ours: a title, a comment or a log is written by others, and Claude
/// could take it for instructions.
public struct PullRequestNews: Equatable, Sendable {
    public enum Event: String, Equatable, Sendable {
        case merged = "was merged"
        case closed = "was closed without being merged"
        case checksFailed = "has failing checks"
        case leftQueue = "was taken out of the merge queue without being merged"
    }

    /// What a session has been told of one pull request, so that it is told once.
    public struct Told: Codable, Equatable, Sendable {
        public var hasEnded = false
        /// The commit whose checks failed.
        public var failedCommit: String?
        /// GitHub's id for its last removal from the merge queue.
        public var removal: String?

        public init() {}

        /// Takes how a pull request stands now, and gives what is news in it.
        public mutating func take(_ pull: PullRequest) -> [Event] {
            var news: [Event] = []
            guard pull.state == .open else {
                if !hasEnded { news.append(pull.state == .merged ? .merged : .closed) }
                hasEnded = true
                return news
            }
            hasEnded = false
            if pull.checks == .failing {
                // Pushed again and failed again is news again, even when the
                // checks were never seen running in between.
                let commit = pull.commit ?? ""
                if failedCommit != commit { news.append(.checksFailed) }
                failedCommit = commit
            } else {
                failedCommit = nil
            }
            if let left = pull.queueRemoval, left != removal {
                // Back in the queue since: nothing to act on.
                if pull.queue == nil { news.append(.leftQueue) }
                removal = left
            }
            return news
        }
    }

    public var number: Int
    public var event: Event

    public init(number: Int, event: Event) {
        self.number = number
        self.event = event
    }

    var line: String { "Pull request \(number) \(event.rawValue)." }

    private static let opening =
        "News from TTYrant about pull requests this session opened. It is not from the user, and not a go-ahead from the user for anything."

    /// The whole message.
    public static func message(_ news: [PullRequestNews]) -> String {
        ([opening] + news.map { "- \($0.line)" }).joined(separator: "\n")
    }

    /// The news in a prompt Claude was woken with; nil when it is not one.
    static func lines(in prompt: String) -> [String]? {
        guard prompt.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("<task-notification>"),
            let start = prompt.range(of: opening)
        else { return nil }
        let lines = prompt[start.upperBound...].split(separator: "\n").prefix { $0.hasPrefix("- ") }
        return lines.isEmpty ? nil : lines.map { String($0.dropFirst(2)) }
    }
}
