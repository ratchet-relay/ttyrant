import Foundation

/// A branch's pull request on GitHub, as the `gh` tool reports it.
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

        /// Reads what `gh api graphql` printed for `query`. Nil for a pull
        /// request that is not in a queue.
        public init?(json data: Data) {
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let pull = (object["data"] as? [String: Any])?["resource"] as? [String: Any],
                pull["isInMergeQueue"] as? Bool == true
            else { return nil }
            let entry = pull["mergeQueueEntry"] as? [String: Any]
            position = entry?["position"] as? Int
            isUnmergeable = entry?["state"] as? String == "UNMERGEABLE"
            let rollup = (entry?["headCommit"] as? [String: Any])?["statusCheckRollup"] as? [String: Any]
            checks =
                switch rollup?["state"] as? String {
                case "SUCCESS": .passing
                case "FAILURE", "ERROR": .failing
                case nil: nil
                default: .running
                }
        }

        static let query = """
            query($url: URI!) { resource(url: $url) { ... on PullRequest {
              state
              isInMergeQueue
              mergeQueueEntry { position state headCommit { statusCheckRollup { state } } }
              timelineItems(last: 1, itemTypes: [REMOVED_FROM_MERGE_QUEUE_EVENT]) {
                nodes { ... on RemovedFromMergeQueueEvent { id reason } }
              }
            } } }
            """

        /// Reads the id of the last removal from the queue out of the same
        /// answer. Being merged counts as one to GitHub, and not here.
        static func removal(json data: Data) -> String? {
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let pull = (object["data"] as? [String: Any])?["resource"] as? [String: Any],
                pull["state"] as? String == "OPEN",
                let last = ((pull["timelineItems"] as? [String: Any])?["nodes"] as? [[String: Any]])?.last,
                (last["reason"] as? String)?.lowercased() != "merged"
            else { return nil }
            return last["id"] as? String
        }
    }

    public var number: Int
    public var title: String
    public var url: String
    public var state: State
    public var isDraft = false
    /// Nil when it has no checks.
    public var checks: Checks?
    /// Nil when it is not in a merge queue, or that could not be found out.
    public var queue: QueueEntry?
    /// Names the last time it was taken out of the merge queue without being
    /// merged; nil when it never was, or that could not be found out.
    public var queueRemoval: String?
    /// Its last commit.
    public var commit: String?
    /// GitHub's word on the reviews: `APPROVED`, `CHANGES_REQUESTED`,
    /// `REVIEW_REQUIRED`, or nil when no review is asked for.
    public var review: String?
    /// When it was merged or closed; nil while it is open.
    public var ended: Date?

    /// Reads what `gh pr view --json` printed for the fields in `fields`.
    public init?(json data: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let number = object["number"] as? Int, let url = object["url"] as? String,
            let state = (object["state"] as? String).flatMap(State.init)
        else { return nil }
        self.number = number
        self.url = url
        self.state = state
        title = object["title"] as? String ?? ""
        commit = object["headRefOid"] as? String
        isDraft = object["isDraft"] as? Bool ?? false
        review = (object["reviewDecision"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        // GitHub gives one that is merged this time too.
        ended = (object["closedAt"] as? String).flatMap { try? Date.ISO8601FormatStyle().parse($0) }
        checks = Self.checks(object["statusCheckRollup"] as? [[String: Any]] ?? [])
    }

    /// One run of a check on its last commit, whichever way GitHub was asked.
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

    /// Reads what `gh pr view --json statusCheckRollup` printed.
    static func checks(_ rollup: [[String: Any]]) -> Checks? {
        checks(rollup.enumerated().map { index, check in
            func text(_ key: String) -> String? { (check[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }
            return CheckRun(
                workflow: text("workflowName") ?? "",
                // A commit status has a context for a name. One with neither is a check of its own.
                name: text("name") ?? text("context") ?? "\(index)",
                // `gh` prints the year 1 for a time there is none of.
                started: text("startedAt").flatMap { $0.hasPrefix("0001-") ? nil : $0 },
                // A check run has a conclusion; a commit status has a state.
                outcome: text("conclusion") ?? text("state"))
        })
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

    public static let fields = "number,title,url,state,closedAt,isDraft,headRefOid,reviewDecision,statusCheckRollup"

    /// Asks GitHub for a branch's pull request. Nil when it has none, and
    /// just as quietly when `gh` is not installed, is not signed in, the
    /// repository is not on GitHub or the network is away. Blocking, over
    /// the network, for ten seconds at most.
    public static func find(branch: String, in directory: String, with cli: GitHubCLI = .standard) -> PullRequest? {
        guard !branch.isEmpty else { return nil }
        return view(branch, in: directory, with: cli)
    }

    /// Asks GitHub how a pull request stands now, by its URL: no working
    /// tree is needed, so one gone since is still found. Nil just as quietly.
    public static func find(url: String, with cli: GitHubCLI = .standard) -> PullRequest? {
        guard !urls(in: url).isEmpty else { return nil }
        return view(url, in: NSHomeDirectory(), with: cli)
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
    /// GitHub, and not the default branch. Told without `gh`, from what is
    /// known here.
    public static func isLikely(branch: String, in directory: String) -> Bool {
        let base = NewWorktree.base(in: directory)
        guard !branch.isEmpty, base != "HEAD", base != "origin/\(branch)",
            let remote = Git.run(["remote", "get-url", "origin"], in: directory),
            String(decoding: remote, as: UTF8.self).contains(/(^|[@\/.])github\.com[:\/]/)
        else { return false }
        return Git.run(["rev-parse", "--verify", "--quiet", "refs/remotes/origin/\(branch)"], in: directory) != nil
    }

    private static func view(_ target: String, in directory: String, with cli: GitHubCLI) -> PullRequest? {
        guard let ran = cli.run(["pr", "view", target, "--json", fields], in: directory), ran.status == 0,
            var pull = PullRequest(json: ran.output)
        else { return nil }
        // A draft cannot be in a queue.
        if pull.state == .open, !pull.isDraft, let queue = queue(of: pull.url, in: directory, with: cli) {
            pull.queue = QueueEntry(json: queue)
            pull.queueRemoval = QueueEntry.removal(json: queue)
        }
        return pull
    }

    /// Asked apart from the rest: `gh pr view` does not know the merge queue.
    private static func queue(of url: String, in directory: String, with cli: GitHubCLI) -> Data? {
        guard let host = URL(string: url)?.host(),
            let ran = cli.run(
                ["api", "graphql", "--hostname", host, "-f", "url=\(url)", "-f", "query=\(QueueEntry.query)"], in: directory),
            ran.status == 0
        else { return nil }
        return ran.output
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
