import Foundation

extension Git {
    /// Fetches, then rebases the branch checked out at `root` onto `base`.
    /// Never stashes; on a conflict the rebase is undone, so the branch is
    /// as it was. Returns what went wrong, and nil when done (including when
    /// there was nothing to do). Blocking.
    public static func rebase(in root: String, onto base: String) -> String? {
        if let problem = fetch(in: root) { return problem }
        let result = change(
            ["rebase", "--quiet", base], in: root, limit: 120,
            environment: ["PATH": toolPath, "GIT_EDITOR": "true", "GIT_SEQUENCE_EDITOR": "true"])
        guard result.status != 0 else { return nil }
        guard isRebasing(root) else { return rebaseProblem(result.errors, status: result.status) }
        let conflicted = run(["diff", "--name-only", "--diff-filter=U", "-z"], in: root)
            .map { String(decoding: $0, as: UTF8.self).split(separator: "\0").map(String.init) } ?? []
        let undone = change(["rebase", "--abort"], in: root, limit: 60).status == 0
        let files = conflicted.isEmpty ? "some files" : conflicted.joined(separator: ", ")
        guard undone else {
            return "Rebasing onto \(base) stopped on conflicts in \(files), and undoing it failed. Finish or abort it in a terminal."
        }
        return "Rebasing onto \(base) ran into conflicts in \(files). The branch is back as it was; rebase it in a terminal to resolve them."
    }

    /// Whether a rebase is under way in the working tree at `root`.
    static func isRebasing(_ root: String) -> Bool {
        ["rebase-merge", "rebase-apply"].contains { name in
            guard let data = run(["rev-parse", "--git-path", name], in: root) else { return false }
            let path = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            let absolute = path.hasPrefix("/") ? path : URL(fileURLWithPath: root).appendingPathComponent(path).path
            return FileManager.default.fileExists(atPath: absolute)
        }
    }

    /// What a rebase that never started said, in a few words when git's are known ones.
    static func rebaseProblem(_ said: String, status: Int32) -> String {
        if said.contains("unstaged changes") || said.contains("uncommitted changes") || said.contains("commit or stash") {
            return "There are uncommitted changes. Commit or discard them first."
        }
        if status == SIGTERM { return "git rebase took more than two minutes and was stopped." }
        return withoutHints(said) ?? "git rebase failed."
    }

    /// Pushes the branch checked out at `root` over its upstream, but only
    /// if the upstream is still where the last fetch saw it. Returns what
    /// went wrong, and nil when done. Blocking.
    public static func forcePush(in root: String) -> String? {
        let result = change(["push", "--quiet", "--force-with-lease"], in: root, limit: 120, environment: ["PATH": toolPath])
        guard result.status != 0 else { return nil }
        if result.errors.contains("stale info") || result.errors.contains("[rejected]") {
            return "The remote branch has moved since the last fetch. Fetch and look at it before forcing."
        }
        if result.status == SIGTERM { return "git push took more than two minutes and was stopped." }
        return withoutHints(result.errors) ?? "git push failed."
    }
}
