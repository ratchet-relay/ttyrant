import AppKit
import SwiftUI
import TTYrantKit

/// Everything known about one agent: the right dock's panel. It follows
/// the active pane, and shows the agent clicked last when that pane has none.
struct AgentDetailView: View {
    let model: AgentsPanelModel

    /// The panel as an AppKit view, sized by the dock and not by its contents.
    @MainActor
    static func hosted(_ model: AgentsPanelModel) -> NSView {
        let view = NSHostingView(rootView: AgentDetailView(model: model))
        view.sizingOptions = []
        return view
    }

    private var font: Font { Font(model.font as CTFont) }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Agent")
                    .font(font.weight(.semibold))
                    .foregroundStyle(Color(white: 0.88))
                Spacer()
                PanelHeaderButton(symbol: "minus", help: "Hide", action: model.onToggleDetail)
            }
            .padding(.leading, 14)
            .padding(.trailing, 8)
            .frame(height: 40)

            if let agent = model.detailed {
                ScrollView {
                    TimelineView(.periodic(from: .now, by: 1)) { timeline in
                        AgentDetailBody(
                            agent: agent, git: model.store.git[agent.paneID], now: timeline.date,
                            isDueClear: model.isDueClear(agent),
                            answer: { model.store.answer(approval: $0, allow: $1) },
                            findPrompt: { model.onFindPrompt(agent.paneID, $0) })
                            .font(font)
                            .padding(.horizontal, 14)
                            .padding(.bottom, 14)
                    }
                }
            } else {
                Text("No agent to show.")
                    .font(font)
                    .foregroundStyle(Color(white: 0.5))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

private struct AgentDetailBody: View {
    let agent: Agent
    let git: AgentGit?
    let now: Date
    let isDueClear: Bool
    var answer: (String, Bool) -> Void = { _, _ in }
    var findPrompt: (PromptSearch) -> Void = { _ in }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                ClaudeMark(isDancing: agent.state == .working)
                    .frame(width: 26, height: 16)
                VStack(alignment: .leading, spacing: 2) {
                    Text(agent.title)
                        .fontWeight(.semibold)
                        .foregroundStyle(Color(white: 0.95))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    HStack(spacing: 4) {
                        Circle().fill(agent.state.color).frame(width: 7, height: 7)
                        Text(agent.state.label)
                            .foregroundStyle(
                                agent.state == .idle || agent.state == .working ? Color(white: 0.65) : agent.state.color)
                        Text(AgentTime.elapsed(now.timeIntervalSince(agent.since)))
                            .monospacedDigit()
                            .foregroundStyle(Color(white: 0.5))
                    }
                }
                Spacer(minLength: 0)
            }

            facts

            if let denied = agent.denied {
                block("Denied by auto mode") {
                    Text(denied).foregroundStyle(Agent.State.blocked.color)
                }
            }
            if !agent.approvals.isEmpty {
                block("Asking to run") {
                    ApprovalList(
                        approvals: agent.approvals, answer: answer, lines: 12)
                }
            } else if agent.state == .working || agent.state == .blocked, let tool = agent.toolLine {
                block(agent.state == .blocked ? "Asking to run" : "Running") {
                    Text(tool).foregroundStyle(Color(white: 0.85))
                }
            }
            if !agent.subagents.isEmpty {
                block("Subagents") {
                    ForEach(agent.subagents) { subagent in
                        HStack {
                            Text(subagent.type ?? "Subagent").foregroundStyle(Color(white: 0.85))
                            Spacer()
                            Text(AgentTime.elapsed(now.timeIntervalSince(subagent.since)))
                                .monospacedDigit()
                                .foregroundStyle(Color(white: 0.5))
                        }
                    }
                }
            }
            if let prompt = agent.prompt?.trimmingCharacters(in: .whitespacesAndNewlines), !prompt.isEmpty {
                block("You asked") {
                    Text(prompt)
                        .lineLimit(8)
                        .foregroundStyle(Color(white: 0.85))
                }
            }
            if let message = agent.lastMessage?.trimmingCharacters(in: .whitespacesAndNewlines), !message.isEmpty {
                block("Last message") {
                    Text(message).foregroundStyle(Color(white: 0.85))
                }
            }
            if !agent.prompts.isEmpty {
                block("Your prompts") {
                    ForEach(Array(agent.prompts.enumerated()).reversed(), id: \.element.id) { index, prompt in
                        PromptLine(prompt: prompt, now: now) {
                            if let search = PromptSearch(prompts: agent.prompts, index: index) { findPrompt(search) }
                        }
                    }
                }
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var facts: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 5) {
            if let directory = agent.directory {
                fact("Directory") {
                    Text(PathDisplay.abbreviated(directory, home: NSHomeDirectory()))
                        .lineLimit(2)
                        .truncationMode(.head)
                }
            }
            if let git {
                fact("Branch") { Text(git.branch).lineLimit(1).truncationMode(.middle) }
                if let worktree = git.worktree {
                    fact("Worktree") { Text(worktree).lineLimit(1).truncationMode(.middle) }
                }
                fact("Changes") {
                    if git.files == 0 {
                        Text("None")
                    } else {
                        HStack(spacing: 6) {
                            Text(git.files == 1 ? "1 file" : "\(git.files) files")
                            Text("+\(git.added)").foregroundStyle(Color(red: 0.45, green: 0.78, blue: 0.5))
                            Text("-\(git.deleted)").foregroundStyle(Color(red: 0.93, green: 0.45, blue: 0.43))
                        }
                        .monospacedDigit()
                    }
                }
                if let progress = git.progress {
                    fact("Commits") {
                        HStack(spacing: 6) {
                            Text("\(progress.commits) past \(progress.base)").lineLimit(1).truncationMode(.middle)
                            Text("+\(progress.added)").foregroundStyle(Color(red: 0.45, green: 0.78, blue: 0.5))
                            Text("-\(progress.deleted)").foregroundStyle(Color(red: 0.93, green: 0.45, blue: 0.43))
                        }
                        .monospacedDigit()
                        .help("What the branch has committed that \(progress.base) does not have, as known here")
                    }
                }
                if let pull = git.pull {
                    fact("Pull Request") { PullRequestLink(pull: pull) }
                }
            }
            if let model = agent.model {
                fact("Model") { Text(model).lineLimit(1) }
            }
            if let percent = agent.contextPercent {
                fact("Context") {
                    HStack(spacing: 6) {
                        Text("\(Int(percent.rounded()))% used")
                            .monospacedDigit()
                            .foregroundStyle(isDueClear ? Agent.State.done.color : Color(white: 0.85))
                        if isDueClear { ClearBadge() }
                    }
                }
            }
            if let mode = agent.permissionMode {
                fact("Permissions") { Text(mode) }
            }
            if let session = agent.sessionID {
                fact("Session") { Text(session).lineLimit(1).truncationMode(.middle) }
            }
        }
        .foregroundStyle(Color(white: 0.85))
    }

    private func fact(_ name: String, @ViewBuilder _ value: () -> some View) -> some View {
        GridRow {
            Text(name)
                .foregroundStyle(Color(white: 0.5))
                .gridColumnAlignment(.leading)
            value()
        }
    }

    private func block(_ title: String, @ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title.uppercased())
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Color(white: 0.45))
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// One of the user's prompts. A click scrolls the pane to it.
private struct PromptLine: View {
    let prompt: Agent.Prompt
    let now: Date
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        // A button: the detail view's text is selectable, and selectable
        // text takes the click for itself.
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(prompt.text)
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .foregroundStyle(Color(white: isHovered ? 0.95 : 0.8))
                Spacer(minLength: 4)
                Text(AgentTime.elapsed(now.timeIntervalSince(prompt.date)))
                    .monospacedDigit()
                    .fixedSize()
                    .foregroundStyle(Color(white: 0.45))
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .textSelection(.disabled)
        .onHover { isHovered = $0 }
        .help("Scroll to it in the pane")
    }
}

/// A pull request in a line: its number, how it stands and how its checks
/// do. A click opens it in the browser.
private struct PullRequestLink: View {
    let pull: PullRequest
    @State private var isHovered = false

    private var standing: (text: String, color: Color) {
        switch pull.state {
        case .merged: ("Merged", Color(red: 0.69, green: 0.55, blue: 0.95))
        case .closed: ("Closed", Color(red: 0.93, green: 0.45, blue: 0.43))
        case .open:
            if pull.isDraft {
                ("Draft", Color(white: 0.6))
            } else if pull.review == "APPROVED" {
                ("Approved", Color(red: 0.45, green: 0.78, blue: 0.5))
            } else if pull.review == "CHANGES_REQUESTED" {
                ("Changes requested", Color(red: 0.93, green: 0.45, blue: 0.43))
            } else {
                ("Open", Color(red: 0.45, green: 0.78, blue: 0.5))
            }
        }
    }

    private var checks: (symbol: String, color: Color, meaning: String)? {
        switch pull.checks {
        case .passing: ("checkmark.circle.fill", Color(red: 0.45, green: 0.78, blue: 0.5), "Checks pass")
        case .failing: ("xmark.circle.fill", Color(red: 0.93, green: 0.45, blue: 0.43), "Checks fail")
        case .running: ("clock.fill", Color(red: 0.9, green: 0.75, blue: 0.4), "Checks are running")
        case nil: nil
        }
    }

    var body: some View {
        // A button, not a tap on text: the detail view's text is
        // selectable, and selectable text takes the click for itself.
        Button(action: open) {
            HStack(spacing: 6) {
                Text("PR \(pull.number)").underline(isHovered).monospacedDigit()
                Text(standing.text).foregroundStyle(standing.color).lineLimit(1)
                if let checks {
                    Image(systemName: checks.symbol)
                        .imageScale(.small)
                        .foregroundStyle(checks.color)
                        .help(checks.meaning)
                        .accessibilityLabel(checks.meaning)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .textSelection(.disabled)
        .onHover { isHovered = $0 }
        .help(pull.title.isEmpty ? pull.url : pull.title)
        .accessibilityAddTraits(.isLink)
    }

    private func open() {
        if let url = URL(string: pull.url), url.scheme == "https" { NSWorkspace.shared.open(url) }
    }
}
