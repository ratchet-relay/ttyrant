import Foundation

/// Making a working tree for a new agent: a new branch in a new directory
/// beside the repository, never a change to a checkout that exists.
public enum NewWorktree {
    /// Where a branch's working tree goes by default: beside the main one,
    /// named after it with a suffix. The suffix is `b` and the issue number
    /// when the branch names one (`bugfix/49-hold-a-lost-copy` gives
    /// `repo-b49`), and otherwise the first words of its description.
    public static func folder(forBranch branch: String, mainWorktree: String) -> String {
        let main = URL(fileURLWithPath: mainWorktree)
        let description = branch.split(separator: "/").last.map(String.init) ?? ""
        let words = description.split(whereSeparator: { !($0.isLetter || $0.isNumber) }).map(String.init)
        let suffix: String
        if let first = words.first, first.allSatisfy(\.isNumber) {
            suffix = "b\(first)"
        } else {
            suffix = words.prefix(3).joined(separator: "-").lowercased()
        }
        let name = suffix.isEmpty ? main.lastPathComponent : "\(main.lastPathComponent)-\(suffix)"
        return main.deletingLastPathComponent().appendingPathComponent(name).path
    }

    /// What a new branch starts from: the remote's default branch when the
    /// repository has one, and otherwise wherever it is now.
    public static func base(in repository: String) -> String {
        let remote = Git.run(["symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD"], in: repository)
            .map { String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
        if let remote, !remote.isEmpty { return remote }
        return "HEAD"
    }

    /// Makes the branch and its working tree. Returns what git said when it
    /// refused, and nil when it is done. Blocking.
    ///
    /// A base on the remote is fetched first, so the branch starts from what
    /// the remote has now; a fetch that fails or takes too long is let go,
    /// and the branch starts from what is known here.
    public static func create(branch: String, at path: String, from base: String, in repository: String) -> String? {
        let branch = branch.trimmingCharacters(in: .whitespaces)
        guard !branch.isEmpty else { return "Give the branch a name." }
        guard !path.isEmpty else { return "Give the working tree a folder." }
        guard !FileManager.default.fileExists(atPath: path) else { return "\(path) already exists." }
        if base.hasPrefix("origin/") {
            _ = Git.change(["fetch", "--quiet", "origin", String(base.dropFirst("origin/".count))], in: repository, limit: 20)
        }
        let result = Git.change(["worktree", "add", "-b", branch, path, base], in: repository, limit: 60)
        guard result.status != 0 else { return nil }
        let said = result.errors.trimmingCharacters(in: .whitespacesAndNewlines)
        return said.isEmpty ? "git worktree add failed." : said
    }
}

extension Git {
    /// Runs a git command that may write, and keeps what it complained of.
    static func change(
        _ arguments: [String], in directory: String, limit: TimeInterval, environment extra: [String: String] = [:]
    ) -> (status: Int32, errors: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Git.executable)
        process.arguments = ["-C", directory] + arguments
        var environment = ProcessInfo.processInfo.environment
        environment["LC_ALL"] = "C"
        // Nobody is there to answer a question.
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment.merge(extra) { $1 }
        process.environment = environment
        let errors = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errors
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return (-1, "Could not run git: \(error.localizedDescription)")
        }
        let deadline = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + limit, execute: deadline)
        let data = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        deadline.cancel()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}
