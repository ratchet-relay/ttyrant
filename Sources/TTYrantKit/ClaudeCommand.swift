import Foundation

/// Tells a running Claude session from other programs by its arguments.
public enum ClaudeCommand {
    /// Flags that have Claude print something and leave.
    private static let printing: Set<String> = ["-p", "--print", "-v", "--version", "-h", "--help"]
    /// What `claude` runs in place of a session when its first argument names it.
    /// `attach` is left out: it opens a session.
    private static let subcommands: Set<String> = [
        "accept-program", "agents", "auth", "auto-mode", "config", "doctor", "gateway", "import", "install", "kill",
        "logs", "mcp", "migrate-installer", "plugin", "plugins", "purge", "respawn", "rm", "setup-token", "stop",
        "ultrareview", "update", "upgrade",
    ]

    /// Whether these are the arguments, the program's name first, of a
    /// `claude` the user talks to: itself, or a script run by node or a shell.
    public static func isSession(arguments: [String]) -> Bool {
        guard let name = arguments.prefix(2).firstIndex(where: { ($0 as NSString).lastPathComponent == "claude" })
        else { return false }
        // `vim claude` is not Claude: only what runs scripts can come first.
        if name == 1 {
            let runner = (arguments[0] as NSString).lastPathComponent
            guard ["node", "bun", "sh", "bash", "zsh"].contains(runner) else { return false }
        }
        let rest = arguments[(name + 1)...].prefix { $0 != "--" }
        // Our stand-in puts its --settings before what the user typed.
        var typed = Array(rest)
        if typed.first == "--settings" { typed.removeFirst(min(2, typed.count)) }
        if let first = typed.first, subcommands.contains(first) { return false }
        return !typed.contains { printing.contains($0) }
    }
}
