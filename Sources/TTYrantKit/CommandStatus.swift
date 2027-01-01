import Foundation

/// How a command ended, as a tab marks it: a failure outranks a success.
public enum CommandOutcome: Comparable, Sendable {
    case succeeded
    case failed
}

/// What the shell in a pane is doing, from the marks its shell integration
/// sends (OSC 133): nothing yet, running a command, or done with one.
public struct CommandStatus: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case idle
        case running(since: Date)
        /// `exitCode` is nil when the shell did not say.
        case finished(exitCode: Int?, took: TimeInterval)
    }

    public private(set) var phase: Phase = .idle

    /// A run this long or longer says so when it ends well; a shorter one ends quietly.
    public static let noteworthyRun: TimeInterval = 10
    /// A run this short shows nothing while it runs, so a quick `ls` does not flicker.
    public static let quietStart: TimeInterval = 1

    public init() {}

    public mutating func commandStarted(at date: Date) {
        phase = .running(since: date)
    }

    /// A finish with no start before it, which the shells do not send, is ignored.
    public mutating func commandFinished(exitCode: Int?, at date: Date) {
        guard case .running(let since) = phase else { return }
        phase = .finished(exitCode: exitCode, took: max(0, date.timeIntervalSince(since)))
    }

    /// How the last command ended, nil while one runs or before any has.
    public var outcome: CommandOutcome? {
        guard case .finished(let exitCode, _) = phase else { return nil }
        return Self.failed(exitCode) ? .failed : .succeeded
    }

    /// Whether an exit status is a failure. Control-C (130, SIGINT) is the
    /// user stopping a command, not the command failing.
    public static func failed(_ exitCode: Int?) -> Bool {
        guard let exitCode else { return false }
        return exitCode != 0 && exitCode != 130
    }

    /// What the status bar shows for the active pane at `now`, or nil for nothing.
    /// A running command's time counts from `runningSince` when there is one,
    /// as from the start of an agent's conversation, which a `/clear` begins
    /// again without a new command.
    public func summary(now: Date, program: String?, runningSince: Date? = nil) -> Summary? {
        switch phase {
        case .idle:
            return nil
        case .running(let since):
            guard now.timeIntervalSince(since) >= Self.quietStart else { return nil }
            let duration = Self.duration(max(0, now.timeIntervalSince(runningSince ?? since)))
            return Summary(kind: .running, text: program.map { "\($0) · \(duration)" } ?? duration)
        case .finished(let exitCode, let took):
            if Self.failed(exitCode), let exitCode {
                return Summary(kind: .failed, text: "Exit \(exitCode)")
            }
            guard took >= Self.noteworthyRun else { return nil }
            return Summary(kind: .succeeded, text: "Done in \(Self.duration(took))")
        }
    }

    /// How long after `now` a running command's `summary` has another second to show; nil when none runs.
    public func untilNextSecond(now: Date, runningSince: Date? = nil) -> TimeInterval? {
        guard case .running(let since) = phase else { return nil }
        let ran = now.timeIntervalSince(since)
        // It shows once the command itself has run long enough, whatever its time counts from.
        return Self.untilNextSecond(after: ran < Self.quietStart ? ran : now.timeIntervalSince(runningSince ?? since))
    }

    /// From `elapsed` to the next whole second.
    public static func untilNextSecond(after elapsed: TimeInterval) -> TimeInterval {
        let elapsed = max(0, elapsed)
        return elapsed.rounded(.down) + 1 - elapsed
    }

    public struct Summary: Equatable, Sendable {
        public enum Kind: Sendable {
            case running
            case succeeded
            case failed
        }

        public let kind: Kind
        public let text: String

        public init(kind: Kind, text: String) {
            self.kind = kind
            self.text = text
        }
    }

    /// A length of time, short: `8s`, `1m 12s`, `2h 5m`.
    public static func duration(_ seconds: TimeInterval) -> String {
        let total = Int(seconds)
        if total < 60 { return "\(total)s" }
        if total < 3600 { return "\(total / 60)m \(total % 60)s" }
        return "\(total / 3600)h \(total % 3600 / 60)m"
    }
}
