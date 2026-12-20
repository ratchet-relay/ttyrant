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

    /// What a failed push said, in a few words when git's are known ones.
    static func pushProblem(_ said: String, status: Int32) -> String {
        if said.contains("[rejected]") && (said.contains("fetch first") || said.contains("non-fast-forward")) {
            return "The remote has commits this branch does not. Pull them first."
        }
        // Killed at the time limit.
        if status == SIGTERM {
            return "git push took more than two minutes and was stopped."
        }
        // git's hints repeat its error at length; the error is enough.
        let lines = said.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("hint:") }
        return lines.isEmpty ? "git push failed." : lines.joined(separator: "\n")
    }
}
