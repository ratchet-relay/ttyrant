import Foundation

extension Git {
    /// The system's `PATH` with the usual places for installed tools added:
    /// an app started from the Dock has no other, and hooks, signing and
    /// credential helpers (`gh`) live there.
    static var toolPath: String {
        var path = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        for tools in ["/opt/homebrew/bin", "/usr/local/bin"] where !path.split(separator: ":").contains(Substring(tools)) {
            path += ":" + tools
        }
        return path
    }

    /// The repository's remotes, in git's order.
    public static func remotes(in root: String) -> [String] {
        guard let data = run(["remote"], in: root) else { return [] }
        return String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
    }

    /// Pushes the branch checked out at `root`. With `remote`, publishes it
    /// there under its own name and makes that its upstream; without, pushes
    /// to the upstream it has. Never forces. Returns what went wrong, and nil
    /// when the push is done. Blocking, for as long as the network and the
    /// pre-push hook take.
    public static func push(in root: String, publishingTo remote: String? = nil) -> String? {
        let arguments = remote.map { ["push", "--quiet", "--set-upstream", $0, "HEAD"] } ?? ["push", "--quiet"]
        let result = change(arguments, in: root, limit: 120, environment: ["PATH": toolPath])
        guard result.status != 0 else { return nil }
        return pushProblem(result.errors, status: result.status)
    }

    /// Fetches from every remote, dropping branches deleted there, so the
    /// ahead and behind counts are current. Returns what went wrong, and nil
    /// when done or when there is no remote. Blocking.
    public static func fetch(in root: String) -> String? {
        guard !remotes(in: root).isEmpty else { return nil }
        let result = change(["fetch", "--all", "--prune", "--quiet"], in: root, limit: 60, environment: ["PATH": toolPath])
        guard result.status != 0 else { return nil }
        if result.status == SIGTERM { return "git fetch took more than a minute and was stopped." }
        return withoutHints(result.errors) ?? "git fetch failed."
    }

    /// Fetches, then fast-forwards the branch checked out at `root` to its
    /// upstream. Never merges, rebases or stashes: when the branch has
    /// commits of its own, or uncommitted changes stand in the way, it stops
    /// and says so. Returns what went wrong, and nil when done (including
    /// when there was nothing to pull). Blocking.
    public static func pull(in root: String) -> String? {
        if let problem = fetch(in: root) { return problem }
        let result = change(["merge", "--ff-only", "--quiet", "@{upstream}"], in: root, limit: 120, environment: ["PATH": toolPath])
        guard result.status != 0 else { return nil }
        return pullProblem(result.errors, status: result.status)
    }

    /// What a failed fast-forward said, in a few words when git's are known ones.
    static func pullProblem(_ said: String, status: Int32) -> String {
        if said.contains("Not possible to fast-forward") || said.contains("not possible to fast-forward") {
            return "This branch and its upstream have both moved on, so it cannot fast-forward. Rebase or merge it in a terminal."
        }
        if said.contains("would be overwritten by merge") {
            let files = overwrittenFiles(said)
            return "Uncommitted changes to \(files.isEmpty ? "some files" : files.joined(separator: ", ")) would be overwritten. Commit or discard them first."
        }
        if said.contains("untracked working tree files would be overwritten") {
            let files = overwrittenFiles(said)
            return "Untracked \(files.isEmpty ? "files" : files.joined(separator: ", ")) would be overwritten. Move or delete them first."
        }
        if said.contains("no upstream") || said.contains("No upstream") {
            return "This branch has no upstream to pull from."
        }
        if status == SIGTERM { return "git pull took more than two minutes and was stopped." }
        return withoutHints(said) ?? "git pull failed."
    }

    /// The files git lists, one per tab-indented line, after "would be overwritten".
    private static func overwrittenFiles(_ said: String) -> [String] {
        said.split(separator: "\n").filter { $0.hasPrefix("\t") }.map { $0.trimmingCharacters(in: .whitespaces) }
    }

    /// git's error without the hints that repeat it at length; nil when
    /// nothing is left.
    static func withoutHints(_ said: String) -> String? {
        let lines = said.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("hint:") }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    /// What a failed push said, in a few words when git's are known ones.
    static func pushProblem(_ said: String, status: Int32) -> String {
        if said.contains("[rejected]") && (said.contains("fetch first") || said.contains("non-fast-forward")) {
            return "The remote has commits this branch does not. Pull them first."
        }
        // Killed at the time limit.
        if status == SIGTERM {
            return "git push took more than two minutes and was stopped."
        }
        return withoutHints(said) ?? "git push failed."
    }
}
