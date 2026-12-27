import Foundation
import PluginKit

/// The same on both sides: what a plugin tells of is what the app shows.
public typealias PullRequest = PluginKit.PullRequest

extension PullRequest {
    /// Its number, from its URL: the last part of it, whatever the platform.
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
