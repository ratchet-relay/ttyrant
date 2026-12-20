import Foundation

/// Taking a working tree away once its work is merged: the directory, its
/// branch, and the branch on the remote. Offered only when nothing would be
/// lost, and never for the main working tree.
public enum WorktreeCleanup {
    /// What removing a working tree would do, as it was found to be safe.
    public struct Plan: Equatable, Sendable {
        public var path: String
        /// The branch to delete with it, or nil with a detached HEAD.
        public var branch: String?
        /// Where the branch pointed when it was found merged.
        public var tip: String?
        /// What it is merged into.
        public var base: String
        /// Where `origin` has the branch, when it has it and that is merged too.
        public var remoteTip: String?
    }

    public enum Outcome: Equatable, Sendable {
        case ready(Plan)
        case refused(String)
    }

    /// Looks at a working tree and says what removing it would do, or why
    /// it stays. Blocking; fetches from the remote when there is one.
    public static func plan(for worktree: GitWorktree, main: String) -> Outcome {
        guard worktree.path != main else { return .refused("The main working tree stays.") }
        guard !worktree.isLocked else { return .refused("The working tree is locked.") }
        let base = NewWorktree.base(in: main)
        if base.hasPrefix("origin/") {
            // What is merged is decided on the remote; a fetch that fails is
            // let go, and the answer comes from what is known here.
            _ = Git.change(["fetch", "--quiet", "--prune", "origin"], in: main, limit: 20)
        }
        if !worktree.isPrunable {
            guard let changes = Git.run(["status", "--porcelain"], in: worktree.path) else {
                return .refused("Could not read the working tree's status.")
            }
            guard changes.isEmpty else {
                return .refused("It has changes that are not committed. Commit or discard them first.")
            }
        }
        let ref = worktree.branch.map { "refs/heads/\($0)" } ?? worktree.commit
        guard let ref, let tip = text(["rev-parse", "--verify", "--quiet", "\(ref)^{commit}"], in: main) else {
            return .refused("Could not find what is checked out there.")
        }
        guard isMerged(tip, into: base, in: main) else {
            return .refused("\(worktree.name) is not merged into \(base == "HEAD" ? "the main working tree's branch" : base).")
        }
        var plan = Plan(path: worktree.path, branch: worktree.branch, tip: tip, base: base)
        if let branch = worktree.branch,
            let remote = text(["rev-parse", "--verify", "--quiet", "refs/remotes/origin/\(branch)^{commit}"], in: main),
            remote == tip || isMerged(remote, into: base, in: main)
        {
            plan.remoteTip = remote
        }
        return .ready(plan)
    }

    /// True when a commit's work is in the base: merged, squashed into one
    /// commit there, or rebased onto it.
    public static func isMerged(_ commit: String, into base: String, in repository: String) -> Bool {
        if Git.run(["merge-base", "--is-ancestor", commit, base], in: repository) != nil { return true }
        // Rebased: every commit has one in the base that makes the same change.
        if let cherry = text(["cherry", base, commit], in: repository),
            cherry.split(separator: "\n").allSatisfy({ $0.hasPrefix("-") })
        {
            return true
        }
        // Squashed: the whole branch as one commit has its match in the base.
        guard let fork = text(["merge-base", base, commit], in: repository),
            let squashed = text(
                [
                    "-c", "user.name=TTYrant", "-c", "user.email=ttyrant@localhost",
                    "commit-tree", "\(commit)^{tree}", "-p", fork, "-m", "squashed",
                ], in: repository),
            let cherry = text(["cherry", base, squashed], in: repository)
        else { return false }
        return cherry.hasPrefix("-")
    }

    /// Carries a plan out. Returns what went wrong, and nil when it is done.
    /// Blocking. Refuses when the branch has moved since it was looked at.
    public static func remove(_ plan: Plan, main: String, deleteRemote: Bool) -> String? {
        if let branch = plan.branch,
            text(["rev-parse", "--verify", "--quiet", "refs/heads/\(branch)^{commit}"], in: main) != plan.tip
        {
            return "\(branch) has changed since it was checked. Nothing was removed."
        }
        // Git itself refuses a working tree with changes.
        let removed = Git.change(["worktree", "remove", plan.path], in: main, limit: 60)
        guard removed.status == 0 else { return said(removed.errors, or: "git worktree remove failed.") }
        guard let branch = plan.branch else { return nil }
        // Capital D: a squashed branch is merged, and git cannot tell.
        let deleted = Git.change(["branch", "-D", branch], in: main, limit: 20)
        guard deleted.status == 0 else {
            return "The working tree is removed, but not the branch: " + said(deleted.errors, or: "git branch failed.")
        }
        guard deleteRemote, let remoteTip = plan.remoteTip else { return nil }
        // Only while the remote still has what was found merged.
        let pushed = Git.change(
            ["push", "--quiet", "--force-with-lease=refs/heads/\(branch):\(remoteTip)", "origin", ":refs/heads/\(branch)"],
            in: main, limit: 30)
        guard pushed.status == 0 else {
            return "Removed here, but not on origin: " + said(pushed.errors, or: "git push failed.")
        }
        return nil
    }

    private static func said(_ errors: String, or fallback: String) -> String {
        let said = errors.trimmingCharacters(in: .whitespacesAndNewlines)
        return said.isEmpty ? fallback : said
    }

    private static func text(_ arguments: [String], in directory: String) -> String? {
        Git.run(arguments, in: directory).map {
            String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
}
