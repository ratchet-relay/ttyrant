import Foundation

/// A pull request, as GitHub reports it.
public struct PullRequest: Equatable, Sendable {
    public enum State: String, Equatable, Sendable {
        case open = "OPEN"
        case merged = "MERGED"
        case closed = "CLOSED"
    }

    /// How the checks on its last commit stand, taken together.
    public enum Checks: Equatable, Sendable {
        case passing, failing, running
    }

    /// Its place in the merge queue, which runs checks of its own.
    public struct QueueEntry: Equatable, Sendable {
        /// Counted from 1.
        public var position: Int?
        /// The queue found that it cannot be merged.
        public var isUnmergeable: Bool
        /// The queue's checks, on the commit it makes; nil when it has none yet.
        public var checks: Checks?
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
    /// GitHub's word on the reviews: `APPROVED`, `CHANGES_REQUESTED`,
    /// `REVIEW_REQUIRED`, or nil when no review is asked for.
    public var review: String?
    /// When it was merged or closed; nil while it is open.
    public var ended: Date?

    public init(number: Int, title: String, url: String, state: State) {
        self.number = number
        self.title = title
        self.url = url
        self.state = state
    }

    /// One run of a check on its last commit.
    struct CheckRun: Equatable {
        /// What runs of the same check share: the workflow and the name.
        var workflow: String
        var name: String
        /// In ISO 8601 and UTC, as GitHub gives it; nil when it has not started.
        var started: String?
        /// GitHub's word for how it ended, such as `SUCCESS`; nil until it has.
        var outcome: String?

        /// Whether it came after another run of the same check. One still
        /// waiting to start is the newest.
        func isNewer(than other: CheckRun) -> Bool {
            func order(_ run: CheckRun) -> (Int, String) {
                if let started = run.started { return (1, started) }
                return (run.outcome == nil ? 2 : 0, "")
            }
            return order(self) >= order(other)
        }
    }

    /// One answer for all the checks: failing when any has failed, else
    /// running while any has not finished, else passing. GitHub lists the
    /// runs of a check that a newer one replaced too, often canceled for it:
    /// only the newest run of each counts.
    static func checks(_ runs: [CheckRun]) -> Checks? {
        guard !runs.isEmpty else { return nil }
        var newest: [[String]: CheckRun] = [:]
        for run in runs {
            let check = [run.workflow, run.name]
            if let known = newest[check], !run.isNewer(than: known) { continue }
            newest[check] = run
        }
        var running = false
        for run in newest.values {
            switch run.outcome {
            case "FAILURE", "ERROR", "TIMED_OUT", "CANCELLED", "ACTION_REQUIRED", "STARTUP_FAILURE": return .failing
            case "SUCCESS", "NEUTRAL", "SKIPPED": break
            default: running = true
            }
        }
        return running ? .running : .passing
    }

    /// The pull requests' URLs in a piece of text, such as what
    /// `gh pr create` printed, in order and each once.
    public static func urls(in text: String) -> [String] {
        let pattern = /https:\/\/github\.com\/[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+\/pull\/[0-9]+/
        var found: [String] = []
        for match in text.matches(of: pattern) where !found.contains(String(match.output)) {
            found.append(String(match.output))
        }
        return found
    }

    /// Its number, from its URL.
    public static func number(of url: String) -> Int? { url.split(separator: "/").last.flatMap { Int($0) } }

    /// Puts pull requests' new URLs, by their old ones, in place of the old
    /// in a session's list and in what is kept by URL. One listed under both
    /// is listed once, where the first of the two was.
    static func follow(
        _ moves: [String: String], in urls: inout [String], titles: inout [String: String], opened: inout [String: Bool],
        hidden: inout Set<String>, removed: inout Set<String>
    ) {
        for (old, new) in moves where old != new && urls.contains(old) {
            let both = urls.contains(new) ? [opened[old], opened[new]] : [opened[old]]
            // Opened under either URL is opened; only worked on must be known of both.
            opened[new] = both.contains(true) ? true : both.contains(nil) ? nil : false
            opened[old] = nil
            titles[new] = titles[new] ?? titles[old]
            titles[old] = nil
            if hidden.remove(old) != nil { hidden.insert(new) }
            if removed.remove(old) != nil { removed.insert(new) }
            var followed: [String] = []
            for url in urls.map({ $0 == old ? new : $0 }) where !followed.contains(url) { followed.append(url) }
            urls = followed
        }
    }

    /// Whether a branch is one a pull request would show for: pushed to
    /// GitHub, and not the default branch. Told from what is known here,
    /// without asking GitHub.
    public static func isLikely(branch: String, in directory: String) -> Bool {
        let base = NewWorktree.base(in: directory)
        guard !branch.isEmpty, base != "HEAD", base != "origin/\(branch)",
            let remote = Git.run(["remote", "get-url", "origin"], in: directory),
            String(decoding: remote, as: UTF8.self).contains(/(^|[@\/.])github\.com[:\/]/)
        else { return false }
        return Git.run(["rev-parse", "--verify", "--quiet", "refs/remotes/origin/\(branch)"], in: directory) != nil
    }
}

/// How far a branch has come from the one it will be merged into.
public struct BranchProgress: Equatable, Sendable {
    /// What it is measured against, such as `origin/main`.
    public var base: String
    public var commits: Int
    public var added: Int
    public var deleted: Int

    /// Measures HEAD against the remote's default branch as it is known
    /// here; nothing is fetched. Nil without a remote, and when HEAD has
    /// no commit of its own.
    public static func load(in directory: String) -> BranchProgress? {
        let base = NewWorktree.base(in: directory)
        guard base != "HEAD",
            let counted = Git.run(["rev-list", "--count", "\(base)..HEAD"], in: directory),
            let commits = Int(String(decoding: counted, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)),
            commits > 0,
            let stat = Git.run(["diff", "--numstat", "\(base)...HEAD"], in: directory)
        else { return nil }
        var progress = BranchProgress(base: base, commits: commits, added: 0, deleted: 0)
        for line in String(decoding: stat, as: UTF8.self).split(separator: "\n") {
            // A binary file has dashes for its counts.
            let fields = line.split(separator: "\t")
            guard fields.count >= 2 else { continue }
            progress.added += Int(fields[0]) ?? 0
            progress.deleted += Int(fields[1]) ?? 0
        }
        return progress
    }
}

extension Agent.Turn {
    /// Puts pull requests' new URLs, by their old ones, in place of the old.
    mutating func follow(movedPullRequests moves: [String: String]) {
        guard let opened = openedPullRequests else { return }
        var now: [String] = []
        for url in opened.map({ moves[$0] ?? $0 }) where !now.contains(url) { now.append(url) }
        openedPullRequests = now
    }
}
