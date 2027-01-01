import Foundation
import GitHubAPI
import LocalGit
import os

/// Where to look for a branch's pull request, worked out from the
/// repository's git settings as `gh pr view` does (`finder.go` and
/// `find_refs_resolution.go` in its source, at 2.108).
struct PullRequestBranch: Hashable, Sendable {
    enum Head: Hashable, Sendable {
        /// A branch by its name on GitHub. `owner` is that of the fork it is
        /// in; nil when it is in `base` itself.
        case branch(String, owner: String?)
        /// `gh pr checkout` leaves this for a fork it could not name.
        case number(Int)
    }

    /// When the branch here got its name, and its commit then.
    struct Start: Hashable, Sendable {
        var date: Date
        var commit: String
    }

    /// The repository pull requests are opened in.
    var base: GitHubRepository
    var head: Head
    /// What tells a new branch from an old one of the same name. Nil when git
    /// does not say, or when the branch was taken from the one on GitHub.
    var start: Start?

    /// A remote on github.com.
    private struct Remote {
        var name: String
        var repository: GitHubRepository
    }

    init(base: GitHubRepository, head: Head) {
        self.base = base
        self.head = head
    }

    /// Nil when it cannot be told for certain: no pull request is better
    /// than somebody else's. Blocking.
    init?(_ branch: String, in directory: String) {
        guard !branch.isEmpty else { return nil }
        let settings = Self.settings(of: branch, in: directory)
        let remotes = Self.remotes(in: directory)
        guard let base = Self.base(among: remotes, in: directory) else { return nil }
        self.base = base

        if let merge = settings["merge"], let match = merge.wholeMatch(of: /refs\/pull\/([0-9]+)\/head/) {
            // The number counts in the repository it was fetched from.
            guard let number = Int(match.1), let remote = settings["remote"],
                Self.repository(remote, among: remotes)?.isSame(as: base) == true
            else { return nil }
            head = .number(number)
            return
        }

        let (remote, name) = Self.pushTarget(of: branch, settings, among: remotes, in: directory)
        start = Self.start(of: branch, named: name, among: remotes, in: directory)
        guard let remote else {
            head = .branch(name, owner: nil)
            return
        }
        guard let repository = Self.repository(remote, among: remotes) else { return nil }
        head = .branch(name, owner: repository.isSame(as: base) ? nil : repository.owner)
    }

    /// Whether a pull request of this name, which ended at `date` with `commit`
    /// as its last, can be this branch's. One that ended before the branch was
    /// made is an older branch's, unless this one was made from its last commit.
    func canHave(endedAt date: Date?, commit: String?) -> Bool {
        guard let start, let date else { return true }
        return start.date <= date || start.commit == commit
    }

    /// Whether a branch that is not the default one would have a pull request
    /// if somebody had opened it: it was pushed to GitHub. Told from what is
    /// known here, without asking GitHub. Blocking.
    static func isPushed(_ branch: String, in directory: String) -> Bool {
        // While the default branch is not known, this one might be it.
        guard let base = text(["symbolic-ref", "--short", "refs/remotes/origin/HEAD"], in: directory),
            base != "origin/\(branch)", let remote = text(["remote", "get-url", "origin"], in: directory),
            remote.contains(/(^|[@\/.])github\.com[:\/]/)
        else { return false }
        return Git.run(["rev-parse", "--verify", "--quiet", "refs/remotes/origin/\(branch)"], in: directory) != nil
    }

    /// The remote `git push` would push to, by name or URL, and the branch
    /// there. No remote when git's settings name none.
    private static func pushTarget(
        of branch: String, _ settings: [String: String], among remotes: [Remote], in directory: String
    ) -> (remote: String?, branch: String) {
        if let tracked = text(["rev-parse", "--verify", "--quiet", "--symbolic-full-name", "\(branch)@{push}"], in: directory) {
            // Both names may have slashes in them.
            let names = remotes.map(\.name).filter { tracked.hasPrefix("refs/remotes/\($0)/") }
            if let name = names.max(by: { $0.count < $1.count }) {
                return (name, String(tracked.dropFirst("refs/remotes/\(name)/".count)))
            }
        }
        var name = branch
        if ["upstream", "tracking"].contains(text(["config", "push.default"], in: directory)),
            let merge = settings["merge"], merge.hasPrefix("refs/heads/")
        {
            name = String(merge.dropFirst("refs/heads/".count))
        }
        let remote = settings["pushremote"] ?? text(["config", "remote.pushDefault"], in: directory) ?? settings["remote"]
        // `.` is this repository: the branch follows a local one.
        return (remote == "." ? nil : remote, name)
    }

    /// From the branch's reflog, which goes when the branch is deleted. `name` is the branch's on GitHub.
    private static func start(of branch: String, named name: String, among remotes: [Remote], in directory: String) -> Start? {
        // A new name only here leaves the one on GitHub as it was.
        let renamed = name == branch ? ["--grep-reflog=^Branch: renamed "] : []
        let entry = text(
            [
                "log", "--walk-reflogs", "--max-count=1", "--no-show-signature", "--date=unix", "--format=%H %gd %gs", "--basic-regexp",
                "--grep-reflog=^branch: Created from ", "--grep-reflog=^branch: Reset to ",
            ] + renamed + ["refs/heads/\(branch)", "--"], in: directory)
        guard let match = entry?.wholeMatch(of: /([0-9a-f]+) \S+@\{([0-9]+)\} (.*)/), let seconds = TimeInterval(match.2) else { return nil }
        // Checked out again, it may be behind its pull request.
        let source = match.3.split(separator: " ").last.map(String.init)
        let isFromGitHub = remotes.contains { remote in
            ["", "remotes/", "refs/remotes/"].contains { source == "\($0)\(remote.name)/\(name)" }
        }
        return isFromGitHub ? nil : Start(date: Date(timeIntervalSince1970: seconds), commit: String(match.1))
    }

    /// `branch.<name>.*`, by the last part of each key, in lower case.
    private static func settings(of branch: String, in directory: String) -> [String: String] {
        let prefix = "branch.\(branch)."
        var settings: [String: String] = [:]
        for (key, value) in config(#"^branch\..*\.(remote|merge|pushremote)$"#, in: directory) where key.hasPrefix(prefix) {
            settings[String(key.dropFirst(prefix.count))] = value
        }
        return settings
    }

    private static func base(among remotes: [Remote], in directory: String) -> GitHubRepository? {
        let chosen = Dictionary(config(#"^remote\..*\.gh-resolved$"#, in: directory)) { $1 }
        for remote in remotes {
            guard let choice = chosen["remote.\(remote.name).gh-resolved"] else { continue }
            if choice == "base" { return remote.repository }
            let parts = choice.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
            return GitHubRepository(owner: String(parts[0]), name: String(parts[1]))
        }
        return remotes.first?.repository
    }

    /// Those on github.com, in the order `gh` prefers them.
    private static func remotes(in directory: String) -> [Remote] {
        var urls: [(name: String, fetch: String?, push: String?)] = []
        for line in (text(["remote", "-v"], in: directory) ?? "").split(separator: "\n") {
            guard let match = line.firstMatch(of: /^([^\t]+)\t(.*) \((fetch|push)\)/) else { continue }
            let name = String(match.1)
            if urls.last?.name != name { urls.append((name, nil, nil)) }
            if match.3 == "fetch" {
                urls[urls.count - 1].fetch = String(match.2)
            } else {
                urls[urls.count - 1].push = urls[urls.count - 1].push ?? String(match.2)
            }
        }
        func rank(_ name: String) -> Int {
            ["upstream": 0, "github": 1, "origin": 2][name.lowercased()] ?? 3
        }
        return urls.compactMap { remote in
            [remote.fetch, remote.push].lazy.compactMap { $0.flatMap(repository(at:)) }.first
                .map { Remote(name: remote.name, repository: $0) }
        }
        .enumerated().sorted { (rank($0.element.name), $0.offset) < (rank($1.element.name), $1.offset) }.map(\.element)
    }

    private static func repository(_ remote: String, among remotes: [Remote]) -> GitHubRepository? {
        remotes.first { $0.name == remote }?.repository ?? (remote.contains(":") ? repository(at: remote) : nil)
    }

    private static func repository(at url: String) -> GitHubRepository? {
        if let repository = GitHubRepository(remote: url) { return repository }
        // The host may be a name of the user's own for github.com, from their
        // ssh settings: often one for each account.
        let parts =
            url.wholeMatch(of: /ssh:\/\/(?:[^@\/]+@)?([A-Za-z0-9_][A-Za-z0-9_.-]*)(?::[0-9]+)?\/(.+)/)
            ?? url.wholeMatch(of: /(?:[^@\/:]+@)?([A-Za-z0-9_][A-Za-z0-9_.-]*):\/?([^\/].*)/)
        guard let parts, let host = SSHHosts.shared.name(of: String(parts.1)) else { return nil }
        return GitHubRepository(remote: "ssh://git@\(host)/\(parts.2)")
    }

    private static func config(_ pattern: String, in directory: String) -> [(String, String)] {
        guard let output = Git.run(["config", "-z", "--get-regexp", pattern], in: directory) else { return [] }
        return output.split(separator: 0).compactMap { entry in
            let parts = String(decoding: entry, as: UTF8.self).split(separator: "\n", maxSplits: 1)
            return parts.count == 2 ? (String(parts[0]), String(parts[1])) : nil
        }
    }

    private static func text(_ arguments: [String], in directory: String) -> String? {
        guard let output = Git.run(arguments, in: directory) else { return nil }
        let text = String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
}

extension GitHubRepository {
    /// GitHub's names are the same in capitals and in small letters.
    func isSame(as other: GitHubRepository) -> Bool {
        owner.caseInsensitiveCompare(other.owner) == .orderedSame && name.caseInsensitiveCompare(other.name) == .orderedSame
    }
}

/// What the user's ssh settings make of a host's name.
final class SSHHosts: Sendable {
    static let shared = SSHHosts()

    private struct Answer {
        var name: String?
        var date: Date
    }
    /// How long an answer is kept, as the settings seldom change and are
    /// asked about at every lookup.
    private static let keeps: TimeInterval = 5 * 60
    private let answers = OSAllocatedUnfairLock<[String: Answer]>(initialState: [:])
    private let ask: @Sendable (String) -> String?

    init(ask: @escaping @Sendable (String) -> String? = { SSHHosts.askSSH($0) }) { self.ask = ask }

    /// The real name of the host; nil when ssh cannot say. Blocking, for
    /// five seconds at most.
    func name(of host: String, at date: Date = Date()) -> String? {
        if let known = answers.withLock({ $0[host] }), date.timeIntervalSince(known.date) < Self.keeps { return known.name }
        let name = ask(host)
        answers.withLock { $0[host] = Answer(name: name, date: date) }
        return name
    }

    /// Connects to nothing, but runs the commands of any `Match exec`.
    private static func askSSH(_ host: String) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = ["-G", "--", host]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let exit = ProcessExit(of: process)
        guard (try? process.run()) != nil else { return nil }
        let limit = DispatchWorkItem { process.terminate() }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5, execute: limit)
        let data = output.fileHandleForReading.readDataToEndOfFile()
        exit.wait()
        limit.cancel()
        guard process.terminationReason == .exit, process.terminationStatus == 0 else { return nil }
        return String(decoding: data, as: UTF8.self).split(separator: "\n")
            .first { $0.hasPrefix("hostname ") }
            .map { String($0.dropFirst("hostname ".count)) }
    }
}
