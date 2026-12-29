import Foundation
import PluginKit
import SwiftUI
import TTYrantKit

/// When their platforms last said how the pull requests stand. Apart from the
/// store, as this changes with every answer: only the small views that show it read it.
@MainActor
@Observable
final class PullRequestChecks {
    /// A platform's limit on what may be asked, which keeps all its pull requests from being checked.
    struct Limit: Equatable {
        var until: Date
        /// The name of the plugin that has reached it.
        var name: String
    }

    struct Check: Equatable {
        /// When the platform last did say; nil when that is not known.
        var checked: Date?
        /// Why it has not said since, when it was asked again.
        var trouble: PullRequestReport.Trouble?
        var limit: Limit?
    }

    /// By the URL of the pull request.
    private(set) var checks: [String: Check] = [:]
    /// The panes whose pull requests the user has asked to be checked, and when.
    private(set) var checking: [String: Date] = [:]

    /// Takes what the plugins know, each with its name.
    func take(_ reports: [(name: String, report: PullRequestReport)]) {
        var now: [String: Check] = [:]
        for (name, report) in reports {
            let limit = report.limitedUntil.map { Limit(until: $0, name: name) }
            for (url, check) in Self.checks(from: report) where now[url] == nil {
                now[url] = Check(checked: check.checked, trouble: check.trouble, limit: limit)
            }
        }
        if checks != now { checks = now }
    }

    func start(pane: String, at date: Date) { checking[pane] = date }
    func end(pane: String) { if checking[pane] != nil { checking[pane] = nil } }

    /// A pull request can be told of in more than one place, such as by its
    /// URL and by its branch: the last time any of them told counts.
    static func checks(from report: PullRequestReport) -> [String: Check] {
        var found: [String: [(answer: PullRequestReport.Answer, isByURL: Bool)]] = [:]
        for (own, answer) in report.pulls {
            guard let url = answer.pull?.url ?? (answer.trouble == nil ? nil : own) else { continue }
            found[url, default: []].append((answer, true))
        }
        for answer in report.branches.compactMap(\.answer) {
            if let url = answer.pull?.url { found[url, default: []].append((answer, false)) }
        }
        return found.mapValues { found in
            let checked = found.compactMap(\.answer.checked).max()
            // That its branch could not be asked is no trouble of one asked about by its URL.
            let isByURL = found.contains(where: \.isByURL)
            let failed = found.filter { $0.isByURL == isByURL }.map(\.answer)
                .filter { $0.trouble != nil && $0.asked > checked ?? .distantPast }
            return Check(checked: checked, trouble: failed.max { $0.asked < $1.asked }?.trouble)
        }
    }
}

/// The trouble that notes under the pull requests tell of already.
struct PullRequestTrouble: Equatable {
    var isSignedOut = false
    var refusals: [PullRequestReport.Trouble] = []

    /// Whether a pull request's own line has to say that its check failed.
    /// A limit is everyone's, and said once, in the heading.
    func leavesUnsaid(_ trouble: PullRequestReport.Trouble) -> Bool {
        switch trouble.kind {
        case .limited: false
        case .signedOut: !isSignedOut
        case .refused: !refusals.contains(trouble)
        case .unreachable, .other: true
        }
    }
}

/// What the heading of the pull requests says of their checks.
enum PullRequestStanding: Equatable {
    case checking
    /// With when they were last checked.
    case limited(PullRequestChecks.Limit, checked: Date?)
    case checked(Date)
    /// Nothing that is not said elsewhere.
    case silent

    @MainActor
    init(of pulls: AgentPulls, pane: String, in checks: PullRequestChecks, at now: Date) {
        let all = pulls.session + pulls.earlier + (pulls.branch.map { [$0] } ?? [])
        // One that has ended is not looked at again by itself: how long ago it
        // was counts only where there is nothing else.
        let open = all.filter { $0.state == .open }
        let counted = (open.isEmpty ? all : open).map { checks.checks[$0.url] ?? .init() }
        // The line of one that failed says how old it is. The oldest of the others, to promise no more than is so.
        let oldest = counted.filter { $0.trouble == nil || $0.trouble?.kind == .limited }.compactMap(\.checked).min()
        if let limit = counted.compactMap(\.limit).first, limit.until > now {
            self = .limited(limit, checked: oldest)
        } else if checks.checking[pane] != nil {
            self = .checking
        } else if let oldest {
            self = .checked(oldest)
        } else {
            self = .silent
        }
    }

    var text: String? {
        switch self {
        case .checking: "Checking…"
        case .limited(let limit, _): "Rate limited until \(limit.until.formatted(date: .omitted, time: .shortened))"
        case .checked, .silent: nil
        }
    }

    var help: String {
        switch self {
        case .limited(let limit, let checked):
            "\(limit.name)’s rate limit is reached. Checks go on by themselves \(PullRequestMark.moment(limit.until))."
                + (checked.map { " Last checked \(PullRequestMark.moment($0))." } ?? "")
        case .checked: "When these were last checked"
        default: ""
        }
    }

    var canCheck: Bool {
        switch self {
        case .checking, .limited: false
        case .checked, .silent: true
        }
    }
}

/// Beside the pull requests' title: when they were last checked, and a button
/// to check now. As high whatever it says, so that nothing under it moves.
struct PullRequestChecksHeading: View {
    let pulls: AgentPulls
    let pane: String
    let checks: PullRequestChecks
    /// Nil when nothing keeps up with them.
    let check: (() -> Void)?

    var body: some View {
        HStack(spacing: 0) {
            if !pulls.isEmpty, let check {
                // Its time passes, and a rate limit ends, with nothing else to draw it again.
                TimelineView(.periodic(from: .now, by: 1)) { timeline in
                    let now = timeline.date
                    line(.init(of: pulls, pane: pane, in: checks, at: now), at: now, check)
                }
            }
        }
        .frame(height: 20)
    }

    private func line(_ standing: PullRequestStanding, at now: Date, _ check: @escaping () -> Void) -> some View {
        HStack(spacing: 4) {
            Group {
                if case .checked(let date) = standing {
                    Text("Checked \(AgentTime.elapsed(now.timeIntervalSince(date))) ago")
                } else if let text = standing.text {
                    Text(text)
                }
            }
            .font(.system(size: 10))
            .monospacedDigit()
            .lineLimit(1)
            .foregroundStyle(Color.part(.faintText))
            .help(standing.help)
            Button(action: check) {
                IconView(.refresh, size: 14)
                    .foregroundStyle(Color.part(standing.canCheck ? .text : .faintText))
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!standing.canCheck)
            .help("Check Now")
            .accessibilityLabel("Check Now")
        }
    }
}

/// In the line of a pull request whose last check failed: how old what the
/// line says is. Nothing in the others.
struct PullRequestMark: View {
    let url: String
    let checks: PullRequestChecks
    let trouble: PullRequestTrouble

    var body: some View {
        if let check = checks.checks[url], let failure = check.trouble, trouble.leavesUnsaid(failure) {
            HStack(spacing: 3) {
                IconView(.warning, size: 12)
                if let checked = check.checked {
                    HStack(spacing: 0) {
                        ElapsedTime(since: checked)
                        Text(" ago")
                    }
                }
            }
            .foregroundStyle(Color.part(.warning))
            .fixedSize()
            .help(Self.help(failure, checked: check.checked))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Self.help(failure, checked: check.checked))
        }
    }

    static func help(_ trouble: PullRequestReport.Trouble, checked: Date?) -> String {
        "Last check failed. \(trouble.message)" + (checked.map { "\nThis is how it stood \(moment($0))." } ?? "")
    }

    /// `at 2:32 PM`, with the day when it is not today.
    nonisolated static func moment(_ date: Date) -> String {
        Calendar.current.isDateInToday(date)
            ? "at \(date.formatted(date: .omitted, time: .shortened))"
            : "on \(date.formatted(date: .abbreviated, time: .shortened))"
    }
}
