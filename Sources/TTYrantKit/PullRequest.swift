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

    public var number: Int
    public var title: String
    public var url: String
    public var state: State
    public var isDraft = false
    /// Nil when it has no checks.
    public var checks: Checks?
    /// GitHub's word on the reviews: `APPROVED`, `CHANGES_REQUESTED`,
    /// `REVIEW_REQUIRED`, or nil when no review is asked for.
    public var review: String?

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
        isDraft = object["isDraft"] as? Bool ?? false
        review = (object["reviewDecision"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        checks = Self.checks(object["statusCheckRollup"] as? [[String: Any]] ?? [])
    }

    /// One answer for all the checks: failing when any has failed, else
    /// running while any has not finished, else passing.
    static func checks(_ rollup: [[String: Any]]) -> Checks? {
        guard !rollup.isEmpty else { return nil }
        var running = false
        for check in rollup {
            // A check run has a status and a conclusion; a commit status has a state.
            let outcome = (check["conclusion"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? check["state"] as? String ?? ""
            switch outcome {
            case "FAILURE", "ERROR", "TIMED_OUT", "CANCELLED", "ACTION_REQUIRED", "STARTUP_FAILURE": return .failing
            case "SUCCESS", "NEUTRAL", "SKIPPED": break
            default: running = true
            }
        }
        return running ? .running : .passing
    }

    public static let fields = "number,title,url,state,isDraft,reviewDecision,statusCheckRollup"

    /// Where `gh` is: an app started from the Dock has no `PATH` of the
    /// user's to look in.
    public static var tool: String? {
        let places = ["/opt/homebrew/bin", "/usr/local/bin"]
            + (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        return places.map { $0 + "/gh" }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Asks GitHub for a branch's pull request. Nil when it has none, and
    /// just as quietly when `gh` is not installed, is not signed in, the
    /// repository is not on GitHub or the network is away. Blocking, over
    /// the network, for ten seconds at most.
    public static func find(branch: String, in directory: String) -> PullRequest? {
        guard !branch.isEmpty else { return nil }
        return view(branch, in: directory)
    }

    /// Asks GitHub how a pull request stands now, by its URL: no working
    /// tree is needed, so one gone since is still found. Nil just as quietly.
    public static func find(url: String) -> PullRequest? {
        guard !urls(in: url).isEmpty else { return nil }
        return view(url, in: NSHomeDirectory())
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

    private static func view(_ target: String, in directory: String) -> PullRequest? {
        guard let tool else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.currentDirectoryURL = URL(fileURLWithPath: directory)
        process.arguments = ["pr", "view", target, "--json", fields]
        var environment = ProcessInfo.processInfo.environment
        // Nobody is there to answer a question.
        environment["GH_PROMPT_DISABLED"] = "1"
        environment["GH_NO_UPDATE_NOTIFIER"] = "1"
        environment["NO_COLOR"] = "1"
        // `gh` runs git, which must be found too.
        environment["PATH"] = (environment["PATH"] ?? "/usr/bin:/bin") + ":/opt/homebrew/bin:/usr/local/bin"
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let deadline = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 10, execute: deadline)
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        deadline.cancel()
        guard process.terminationStatus == 0 else { return nil }
        return PullRequest(json: data)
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
