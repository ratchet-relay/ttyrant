import Foundation

/// A pull request as a plugin tells the app of it. The app defines the
/// fields, so that those of every platform look the same.
public struct PullRequest: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable {
        case open, merged, closed
    }

    /// How the checks on its last commit stand, taken together.
    public enum Checks: String, Codable, Sendable {
        case passing, failing, running
    }

    /// What its reviewers say of it, taken together.
    public enum Review: String, Codable, Sendable {
        case approved
        case changesRequested = "changes_requested"
        /// It needs one, and has none yet.
        case required
    }

    /// Its place in the merge queue, which runs checks of its own.
    public struct QueueEntry: Codable, Equatable, Sendable {
        /// Counted from 1.
        public var position: Int?
        /// The queue found that it cannot be merged.
        public var isUnmergeable: Bool
        /// The queue's checks, on the commit it makes; nil when it has none yet.
        public var checks: Checks?

        public init(position: Int? = nil, isUnmergeable: Bool = false, checks: Checks? = nil) {
            self.position = position
            self.isUnmergeable = isUnmergeable
            self.checks = checks
        }
    }

    public var number: Int
    public var title: String
    public var url: String
    public var state: State
    public var isDraft = false
    /// Nil when it has no checks.
    public var checks: Checks?
    /// Nil when it is not in a merge queue.
    public var queue: QueueEntry?
    /// Names the last time it was taken out of the merge queue without being
    /// merged; nil when it never was.
    public var queueRemoval: String?
    /// Its last commit.
    public var commit: String?
    /// Nil when no review is asked for.
    public var review: Review?
    /// When it was merged or closed; nil while it is open.
    public var ended: Date?

    public init(number: Int, title: String, url: String, state: State) {
        self.number = number
        self.title = title
        self.url = url
        self.state = state
    }
}

/// What a plugin sends in an update of the role `pulls`: either or both.
public struct PullRequestUpdate: Codable, Equatable, Sendable {
    /// The URLs of those that the event the update names as its cause has opened.
    public var opened: [String]?
    public var report: PullRequestReport?

    public init(opened: [String]? = nil, report: PullRequestReport? = nil) {
        self.opened = opened
        self.report = report
    }

    /// Reads the content of an update. Its times are in seconds since 1970, as an event's is.
    public init(_ content: JSON) throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        self = try decoder.decode(Self.self, from: JSONEncoder().encode(content))
    }

    public func content() throws -> JSON {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        return try JSONDecoder().decode(JSON.self, from: encoder.encode(self))
    }
}

/// All a plugin knows of the pull requests in the context. Always whole: one
/// that is not in it has not been asked about yet, or is not the plugin's.
public struct PullRequestReport: Codable, Equatable, Sendable {
    /// Why the platform did not say how one stands.
    public struct Trouble: Codable, Equatable, Sendable {
        public enum Kind: String, Codable, Sendable {
            case signedOut = "signed_out"
            /// The user is signed in, and somebody keeps the app out all the same.
            case refused
            /// Too much was asked for. It goes on by itself.
            case limited
            case unreachable
            case other
        }

        public var kind: Kind
        /// What is wrong and what to do, in a sentence or two for the user.
        public var message: String
        /// Who refuses, as pull requests name their `owner`.
        public var owner: String?
        /// Where the user can do something about it, and what a button that leads there says.
        public var url: String?
        public var button: String?
        /// What puts it right when the user runs it in a terminal, shown for them to copy.
        public var command: String?

        public init(
            _ kind: Kind, _ message: String, owner: String? = nil, url: String? = nil, button: String? = nil,
            command: String? = nil
        ) {
            self.kind = kind
            self.message = message
            self.owner = owner
            self.url = url
            self.button = button
            self.command = command
        }
    }

    public struct Answer: Codable, Equatable, Sendable {
        /// As last known, also while there is trouble. Nil when there is none,
        /// or none for the user to see.
        public var pull: PullRequest?
        public var trouble: Trouble?
        /// When the platform was last asked.
        public var asked: Date
        /// When it was asked and did say; nil when it never has.
        public var checked: Date?
        /// Whose it is, such as an organization, and the repository it is in, in words for the user.
        public var owner: String?
        public var repository: String?

        public init(
            pull: PullRequest? = nil, trouble: Trouble? = nil, asked: Date, checked: Date? = nil, owner: String? = nil,
            repository: String? = nil
        ) {
            self.pull = pull
            self.trouble = trouble
            self.asked = asked
            self.checked = checked
            self.owner = owner
            self.repository = repository
        }
    }

    /// What is known of the pull request of a branch in one of the context's
    /// folders. One that was not asked about yet is left out.
    public struct Branch: Codable, Equatable, Sendable {
        public var folder: String
        public var name: String
        /// Whether one would be expected: the branch is on the platform.
        public var isPushed: Bool
        /// Nil when it cannot be told which branch there is meant.
        public var answer: Answer?

        public init(folder: String, name: String, isPushed: Bool, answer: Answer? = nil) {
            self.folder = folder
            self.name = name
            self.isPushed = isPushed
            self.answer = answer
        }
    }

    /// By the URLs in the context, which one that has moved since is not at any more.
    public var pulls: [String: Answer]
    public var branches: [Branch]
    /// Until when the platform keeps the plugin from asking anything.
    public var limitedUntil: Date?

    public init(pulls: [String: Answer] = [:], branches: [Branch] = [], limitedUntil: Date? = nil) {
        self.pulls = pulls
        self.branches = branches
        self.limitedUntil = limitedUntil
    }
}
