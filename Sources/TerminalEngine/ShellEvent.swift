/// What the shell says about its own prompt and commands, sent as OSC 133
/// by the shell integration.
public enum ShellEvent: Equatable, Sendable {
    /// The shell is about to draw a prompt (`A`).
    case promptStarted
    /// A command line was accepted and is starting to run (`C`).
    case commandStarted
    /// The command ended (`D`), with its exit status when the shell gave one.
    case commandFinished(exitCode: Int?)

    /// Reads the part of an OSC 133 sequence after `133;`. Marks we have no
    /// use for, such as `B`, give nil.
    public init?(osc133 payload: some Sequence<UInt8>) {
        let fields = String(decoding: Array(payload), as: UTF8.self)
            .split(separator: ";", omittingEmptySubsequences: false)
        switch fields.first {
        case "A": self = .promptStarted
        case "C": self = .commandStarted
        case "D": self = .commandFinished(exitCode: fields.count > 1 ? Int(fields[1]) : nil)
        default: return nil
        }
    }
}
