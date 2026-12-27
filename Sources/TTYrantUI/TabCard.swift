import Foundation
import TTYrantKit

/// What the card under a tab says while the pointer is over the tab: what
/// the tab is, where it works, and below a line what it is doing now.
struct TabCard: Equatable {
    /// How a query tab's last run ended.
    enum Run: Equatable {
        case finished
        case failed
        /// The user stopped it, which is no failure.
        case canceled
    }

    /// What color the state is written in.
    enum Tone: Equatable {
        /// Nothing that calls for the eye: at work, or with nothing to do.
        case quiet
        case blocked
        case done
        case tasks
        case success
        case failure

        var part: ThemePart {
            switch self {
            case .quiet: .secondaryText
            case .blocked: .blocked
            case .done: .done
            case .tasks: .tasks
            case .success: .success
            case .failure: .failure
            }
        }
    }

    var title: String
    /// Under the title: where the tab works, or what kind of tab it is.
    var detail: String?
    /// What it is doing, in a word or two, first below the line.
    var state: String?
    var tone = Tone.quiet
    /// More about what it is doing, under the state.
    var lines: [String] = []

    /// Whether there is anything below the line.
    var hasStatus: Bool { state != nil || !lines.isEmpty }

    /// The longest text a line is given: a card is for a glance.
    static let longestLine = 200

    /// Text on one line, cut to what a card has room for.
    static func line(_ text: String) -> String? {
        let words = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !words.isEmpty else { return nil }
        return words.count > longestLine ? words.prefix(longestLine - 1) + "…" : words
    }

    /// Where a tab works: its directory from the user's home, and the branch
    /// checked out there once it is known.
    static func place(directory: String?, branch: String?, home: String) -> String? {
        guard let directory else { return nil }
        return [PathDisplay.abbreviated(directory, home: home), branch].compactMap { $0 }.joined(separator: " · ")
    }
}

extension TabCard {
    /// A terminal's card: the command it runs and for how long, or how its
    /// last one ended. `program` is what runs in front, which also tells of
    /// a command in a shell that sends no marks.
    static func terminal(title: String, place: String?, command: CommandStatus.Phase, program: String?, now: Date) -> TabCard {
        var card = TabCard(title: title, detail: place)
        let program = program.flatMap { $0.isEmpty ? nil : $0 }
        switch command {
        case .running(let since):
            card.state = "Running"
            let time = CommandStatus.duration(max(0, now.timeIntervalSince(since)))
            card.lines = [[program, time].compactMap { $0 }.joined(separator: " · ")]
        case .finished(let exitCode, let took):
            let time = CommandStatus.duration(took)
            if CommandStatus.failed(exitCode), let exitCode {
                card.state = "Failed"
                card.tone = .failure
                card.lines = ["Exit \(exitCode) · \(time)"]
            } else {
                card.state = "Finished"
                card.tone = .success
                card.lines = ["Took \(time)"]
            }
        case .idle:
            if let program {
                card.state = "Running"
                card.lines = [program]
            }
        }
        return card
    }

    /// An agent's card: its state as the Agents panel words it, what it is
    /// doing or asking, and its model with how full its context is.
    static func agent(_ agent: Agent, title: String, place: String?) -> TabCard {
        var card = TabCard(title: title, detail: place, state: agent.stateLabel)
        card.tone =
            if agent.isWaitingOnTasks {
                .tasks
            } else {
                switch agent.state {
                case .idle, .working: .quiet
                case .blocked: .blocked
                case .done: .done
                }
            }
        let doing: String? =
            if agent.state == .blocked, let asked = agent.approvals.first {
                asked.line
            } else if agent.state == .blocked, let question = agent.question {
                question
            } else {
                switch agent.preview {
                case .working(let tool, let prompt): tool ?? prompt
                case .message(let text), .prompt(let text), .tools(let text): text
                case .nothing: nil
                }
            }
        let percent = agent.contextPercent.map { "\(Int($0.rounded()))%" }
        let model = [agent.model, percent].compactMap { $0 }.joined(separator: " · ")
        card.lines = [doing.flatMap(line), line(model)].compactMap { $0 }
        return card
    }

    /// A query tab's card: where it runs, and what it waits on and for how
    /// long, or what its last run came to. `place` is nil when the title
    /// already says where; `waiting` is the label of the line under the
    /// grid, such as `Running…`.
    static func query(
        title: String, kind: String, place: String?, waiting: (label: String, elapsed: Duration)?,
        lastRun: (text: String, outcome: Run)?
    ) -> TabCard {
        var card = TabCard(title: title, detail: place.flatMap { $0.isEmpty || $0 == title ? nil : $0 } ?? kind)
        if let waiting {
            card.state = waiting.label.trimmingCharacters(in: CharacterSet(charactersIn: "….")).trimmingCharacters(in: .whitespaces)
            if waiting.elapsed >= .seconds(1) { card.lines = [QueryText.waited(waiting.elapsed)] }
        } else if let lastRun {
            switch lastRun.outcome {
            case .finished:
                card.state = "Finished"
                card.tone = .success
            case .failed:
                card.state = "Failed"
                card.tone = .failure
            case .canceled:
                card.state = "Canceled"
            }
            card.lines = [line(lastRun.text)].compactMap { $0 }
        }
        return card
    }

    /// A subagent's card: what it is, whether it still runs, for how long,
    /// and the call it made last.
    static func subagent(_ subagent: Agent.Subagent, now: Date) -> TabCard {
        let type = subagent.type.flatMap { $0 == subagent.title ? nil : $0 }
        let detail = [type, subagent.model].compactMap { $0 }.joined(separator: " · ")
        var card = TabCard(title: subagent.title, detail: detail.isEmpty ? "Subagent" : detail)
        card.state = subagent.isRunning ? "Running" : "Done"
        card.tone = subagent.isRunning ? .quiet : .done
        let time = CommandStatus.duration(max(0, (subagent.ended ?? now).timeIntervalSince(subagent.started)))
        let calls = subagent.toolCount == 1 ? "1 tool call" : "\(subagent.toolCount) tool calls"
        card.lines = ["\(time) · \(calls)"] + [subagent.tools.last.flatMap { line($0.line) }].compactMap { $0 }
        return card
    }
}
