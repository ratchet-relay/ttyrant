import AppKit
import Observation
import SwiftUI
import TTYrantKit

/// What the Agents panel shows: the app's agents, and which one is in the
/// pane this window has the keyboard in.
@MainActor
@Observable
final class AgentsPanelModel {
    let store: AgentStore
    /// The id of this window's active pane.
    var activePane: String? {
        didSet { if activePane != found?.pane { found = nil } }
    }
    /// The turn the search led to, unfolded in the detail with the words
    /// marked, until another pane is active.
    private(set) var found: FoundTurn?
    /// Goes up each time, so the same turn is scrolled to again.
    private(set) var foundCount = 0

    func show(_ turn: FoundTurn) {
        found = turn
        foundCount += 1
    }

    func foldFound() { found = nil }

    var font = NSFont.systemFont(ofSize: 13)
    /// When an agent is marked as due a `/clear`.
    var clearMark = Appearance().agentClearMark
    /// Whether rows and the detail show a bar of usage toward that mark.
    var showsUsageBar = true
    var usageColors = Appearance.defaultAgentUsageColors
    /// How many lines of what an agent is doing its row shows.
    var activityLines = Appearance.defaultAgentActivityLines
    /// Whether a row says how many of its turns are left to review.
    var showsReviewCount = true
    /// The agent clicked last: the one the detail shows when the active
    /// pane has none.
    var selectedPane: String?
    /// The agent the detail stays on, whichever pane is active, until it
    /// is unpinned.
    private(set) var pinnedPane: String?
    /// Whether the detail is on show, for its button in the header.
    var showsDetail = false

    /// The agent the detail is about.
    var detailed: Agent? {
        let roster = store.roster
        return found.flatMap { roster[$0.pane] } ?? pinnedPane.flatMap { roster[$0] } ?? activePane.flatMap { roster[$0] }
            ?? selectedPane.flatMap { roster[$0] } ?? roster.agents.first
    }

    /// Whether the detail is pinned to an agent that is still there.
    var isPinned: Bool { pinnedPane.flatMap { store.roster[$0] } != nil }

    /// Pins the detail to the agent it shows, or unpins it.
    func togglePin() {
        pinnedPane = isPinned ? nil : detailed?.paneID
    }

    /// How far an agent's context has come toward the `/clear` mark, 0 to 1;
    /// nil when the bar is off.
    func clearProgress(_ agent: Agent) -> Double? { showsUsageBar ? clearMark.progress(agent) : nil }

    /// What its bar says beside it: how much is held, of how much.
    func meterLabel(_ agent: Agent) -> String {
        if let tokens = clearMark.tokens {
            return agent.contextTokens.map { "\(UsageColor.short($0)) of \(UsageColor.short(tokens))" } ?? ""
        }
        return agent.contextPercent.map { "\(Int($0.rounded()))% of \(Int(clearMark.percent))%" } ?? ""
    }

    /// The mark's threshold when an agent has reached it, else nil.
    func dueClear(_ agent: Agent) -> String? {
        clearMark.isDue(agent) ? clearMark.threshold : nil
    }

    /// Called with an agent's pane, one of its turns, and the file clicked
    /// if any, to review the turn.
    @ObservationIgnored var onReview: (String, Int, String?) -> Void = { _, _, _ in }

    /// Called by the header's button that shows or hides the detail.
    @ObservationIgnored var onToggleDetail: () -> Void = {}

    /// Called with an agent's pane id when its row is clicked.
    @ObservationIgnored var onSelect: (String) -> Void = { _ in }
    /// Called by the header's button that puts the panel away.
    @ObservationIgnored var onHide: () -> Void = {}
    /// Called by the header's plus button.
    @ObservationIgnored var onNew: () -> Void = {}
    /// Called by the header's button that clears finished turns.
    @ObservationIgnored var onClearFinished: () -> Void = {}
    /// Called with an agent's pane id by the detail's button that clears
    /// that agent's finished turns.
    @ObservationIgnored var onClearFinishedOf: (String) -> Void = { _ in }

    /// What clearing finished turns would take: the active pane's agent's,
    /// or every agent's when that pane has none.
    var clearScopeHelp: String {
        activePane.flatMap { store.roster[$0] } == nil
            ? "Clear Finished Turns of All Sessions…" : "Clear Finished Turns of This Session…"
    }

    init(store: AgentStore) {
        self.store = store
    }
}

/// Every Claude session in the app and what it is doing. A click goes to
/// its pane.
struct AgentsPanelView: View {
    let model: AgentsPanelModel

    /// The panel as an AppKit view, sized by the dock and not by its contents.
    @MainActor
    static func hosted(_ model: AgentsPanelModel) -> PanelHostingView<AgentsPanelView> {
        let view = PanelHostingView(rootView: AgentsPanelView(model: model))
        view.sizingOptions = []
        return view
    }

    private var font: Font { Font(model.font as CTFont) }

    var body: some View {
        let agents = model.store.roster.agents
        VStack(spacing: 0) {
            HStack {
                Text("Agents")
                    .font(font.weight(.semibold))
                    .foregroundStyle(Color.ink(0.88))
                Spacer()
                PanelHeaderButton(icon: .add, help: "New Agent", action: model.onNew)
                PanelHeaderButton(icon: .delete, help: model.clearScopeHelp, action: model.onClearFinished)
                PanelHeaderButton(
                    icon: .panelRight, help: model.showsDetail ? "Hide Detail" : "Show Detail",
                    action: model.onToggleDetail)
                PanelHeaderButton(icon: .subtract, help: "Hide", action: model.onHide)
            }
            .padding(.leading, 14)
            .padding(.trailing, 8)
            .frame(height: 40)

            if agents.isEmpty {
                Text("No agents.\nRun claude in a pane.")
                    .font(font)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(Color.ink(0.5))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(agents) { agent in
                            AgentRow(
                                agent: agent, git: model.store.git[agent.paneID],
                                isCurrent: agent.paneID == model.activePane, dueClear: model.dueClear(agent),
                                meter: model.clearProgress(agent), meterLabel: model.meterLabel(agent),
                                usageColors: model.usageColors,
                                activityLines: model.activityLines, showsReviewCount: model.showsReviewCount,
                                textFont: model.font,
                                select: {
                                    model.selectedPane = agent.paneID
                                    model.onSelect(agent.paneID)
                                },
                                answer: { model.store.answer(approval: $0, allow: $1) },
                                markAllReviewed: { model.store.markAllReviewed(paneID: agent.paneID) })
                        }
                    }
                    .font(font)
                    .padding(.horizontal, 6)
                    .padding(.bottom, 8)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

extension Agent {
    /// The state as the user reads it: a question is not a permission.
    var stateLabel: String {
        if isWaitingOnTasks { return tasks.count == 1 ? "Waiting on 1 task" : "Waiting on \(tasks.count) tasks" }
        guard state == .blocked, question != nil, approvals.isEmpty else { return state.label }
        return reviewsPlan ? "Plan ready for review" : "Has a question"
    }

    /// The color of its state; a turn that waits on background work has its own.
    @MainActor var stateColor: Color { isWaitingOnTasks ? Agent.tasksColor : state.color }

    /// The color its state's label is written in: a quiet one while it works.
    @MainActor var stateTextColor: Color {
        state == .idle || state == .working ? Color.ink(0.6) : stateColor
    }

    /// The color of a turn that waits on its background work.
    @MainActor static var tasksColor: Color { Color.hue(red: 0.66, green: 0.55, blue: 0.95) }

    /// What hovering the state shows: the background work it waits on.
    var stateHelp: String {
        guard isWaitingOnTasks else { return "" }
        return tasks.map(\.line).joined(separator: "\n")
    }
}

extension Agent.State {
    var label: String {
        switch self {
        case .idle: "Idle"
        case .working: "Working"
        case .blocked: "Needs permission"
        case .done: "Ready"
        }
    }

    @MainActor var color: Color {
        switch self {
        case .idle: Color.ink(0.45)
        case .working: Color.hue(red: 0.36, green: 0.62, blue: 0.95)
        case .blocked: Color.hue(red: 0.93, green: 0.36, blue: 0.34)
        case .done: Color.hue(red: 0.42, green: 0.78, blue: 0.48)
        }
    }
}

/// An agent's state as a dot in its color. A working agent's dot fades in
/// and out, unless motion is to be kept down: then it is steady.
struct StateDot: View {
    let state: Agent.State
    var color: Color?
    let size: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if state == .working, !reduceMotion {
            TimelineView(.animation(minimumInterval: 1.0 / 30)) { context in
                dot.opacity(LampIcon.pulse(at: context.date))
            }
        } else {
            dot
        }
    }

    private var dot: some View { Circle().fill(color ?? state.color).frame(width: size, height: size) }
}

extension Agent {
    /// The color of a warning, such as a context due a /clear.
    @MainActor static var warningColor: Color { Color.hue(red: 0.95, green: 0.68, blue: 0.26) }
}

enum AgentTime {
    /// How long, in the two largest units worth showing: `8s`, `3m`, `1h 4m`.
    static func elapsed(_ seconds: TimeInterval) -> String {
        let seconds = max(0, Int(seconds))
        if seconds < 60 { return "\(seconds)s" }
        if seconds < 3600 { return "\(seconds / 60)m" }
        return "\(seconds / 3600)h \(seconds % 3600 / 60)m"
    }
}

/// How long something has run, counting up each second until it ends. Only
/// this ticks: a clock around more draws all of it again every second.
struct ElapsedTime: View {
    let since: Date
    var until: Date?

    var body: some View {
        if let until {
            text(at: until)
        } else {
            TimelineView(.periodic(from: .now, by: 1)) { text(at: $0.date) }
        }
    }

    private func text(at date: Date) -> some View {
        Text(AgentTime.elapsed(date.timeIntervalSince(since))).monospacedDigit()
    }
}

/// A branch and what has changed on it: `main  3 files +12 -4`.
struct AgentGitLine: View {
    let git: AgentGit

    var body: some View {
        HStack(spacing: 5) {
            IconView(.branch, size: 14)
                .help("Branch")
            Text(git.branch)
                .lineLimit(1)
                .truncationMode(.middle)
            if git.added > 0 {
                Text("+\(git.added)").foregroundStyle(Color.hue(red: 0.45, green: 0.78, blue: 0.5)).fixedSize()
            }
            if git.deleted > 0 {
                Text("-\(git.deleted)").foregroundStyle(Color.hue(red: 0.93, green: 0.45, blue: 0.43)).fixedSize()
            }
        }
        .monospacedDigit()
        .foregroundStyle(Color.ink(0.5))
    }
}

/// The tool calls an agent asks to make, each with its answer: the same
/// yes or no Claude asks for in the pane.
struct ApprovalList: View {
    let approvals: [Agent.Approval]
    let answer: (String, Bool) -> Void
    /// How many lines of a call to show.
    var lines = 2
    /// How many more wait beyond `approvals`, shown beside the buttons.
    var more = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(approvals) { approval in
                VStack(alignment: .leading, spacing: 5) {
                    Text(approval.line)
                        .lineLimit(lines)
                        .truncationMode(.middle)
                        .foregroundStyle(Color.ink(0.85))
                    HStack(spacing: 6) {
                        Button("Allow") { answer(approval.id, true) }
                            .buttonStyle(.borderedProminent)
                        Button("Deny") { answer(approval.id, false) }
                            .buttonStyle(.bordered)
                        if more > 0, approval.id == approvals.last?.id {
                            Text("+\(more) more")
                                .foregroundStyle(Color.ink(0.5))
                        }
                    }
                    .controlSize(.small)
                }
            }
        }
    }
}

/// Room for `lines` lines of text in the current font, whether or not the
/// content fills it; content taller than that still gets its height.
private struct Reserved<Content: View>: View {
    let lines: Int
    @ViewBuilder let content: Content

    var body: some View {
        ZStack(alignment: .topLeading) {
            Text(String(repeating: "\n", count: lines - 1) + " ")
                .lineLimit(lines)
                .hidden()
            content
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }
}

/// The color of usage toward the `/clear` mark, from the settings' three.
enum UsageColor {
    static func at(_ fill: Double, in colors: UsageColors) -> NSColor {
        NSColor(hex: colors.at(fill).hex) ?? .gray
    }

    /// A count of tokens in a few characters, such as `12k`.
    static func short(_ tokens: Int) -> String {
        tokens >= 1000 ? "\(tokens / 1000)k" : "\(tokens)"
    }
}

/// A bar of how far an agent's context has come toward its `/clear` mark,
/// under a "Usage" label, colored from green through yellow to red.
struct ContextMeter: View {
    /// From 0 to 1.
    let fill: Double
    let colors: UsageColors
    /// How much is held, of how much, such as `12k of 180k`.
    let label: String

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text("Usage").foregroundStyle(Color.ink(0.5))
                Spacer(minLength: 4)
                Text(label).monospacedDigit().foregroundStyle(Color(nsColor: UsageColor.at(fill, in: colors)))
            }
            .font(.system(size: 10, weight: .medium))
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.ink(0.1))
                    Capsule()
                        .fill(Color(nsColor: UsageColor.at(fill, in: colors)))
                        .frame(width: max(6, geometry.size.width * fill))
                }
            }
            .frame(height: 6)
        }
        .padding(.trailing, 8)
        .animation(.easeOut(duration: 0.3), value: fill)
    }
}

/// The mark on an agent whose context is full enough to start over.
struct ClearBadge: View {
    /// The threshold it passed, such as `180k tokens`.
    let threshold: String

    var body: some View {
        Text("/clear")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.black)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Capsule().fill(Agent.warningColor))
            .fixedSize()
            .help("The context is past \(threshold): a /clear is due")
    }
}

private struct AgentRow: View {
    let agent: Agent
    let git: AgentGit?
    /// Whether it runs in the pane that has the keyboard.
    let isCurrent: Bool
    let dueClear: String?
    /// How far its context has come toward the `/clear` mark.
    let meter: Double?
    let meterLabel: String
    var usageColors = Appearance.defaultAgentUsageColors
    /// The lines kept for what it is doing.
    let activityLines: Int
    /// Whether it says how many of its turns are left to review.
    var showsReviewCount = true
    /// The panel's font, which Claude's Markdown is set in.
    var textFont = NSFont.systemFont(ofSize: 13)
    let select: () -> Void
    var answer: (String, Bool) -> Void = { _, _ in }
    var markAllReviewed: () -> Void = {}
    @State private var isHovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                StateDot(state: agent.state, color: agent.stateColor, size: 8)
                Text(agent.title)
                    .fontWeight(.medium)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(Color.ink(0.92))
                Spacer(minLength: 4)
                if let dueClear { ClearBadge(threshold: dueClear) }
                if let percent = agent.contextPercent {
                    Text("\(Int(percent.rounded()))%")
                        .monospacedDigit()
                        .fixedSize()
                        .foregroundStyle(dueClear != nil ? Agent.warningColor : Color.ink(0.5))
                        .help("Context used")
                }
                // Says which agent it is, and dances while it works.
                switch agent.kind {
                case .claude:
                    ClaudeMark(isDancing: agent.state == .working)
                        .frame(width: 22, height: 14)
                        .help(agent.state == .working ? "Claude, thinking" : "Claude")
                }
            }
            HStack(spacing: 4) {
                Text(agent.stateLabel)
                    .foregroundStyle(agent.stateTextColor)
                    .help(agent.stateHelp)
                ElapsedTime(since: agent.since)
                    .foregroundStyle(Color.ink(0.5))
                let toReview = agent.toReview
                if showsReviewCount, toReview > 0 {
                    Spacer(minLength: 4)
                    Text("\(toReview) to review")
                        .monospacedDigit()
                        .foregroundStyle(TurnCard.reviewColor)
                        .help("Turns that changed files and are not yet reviewed")
                }
            }
            .lineLimit(1)
            .padding(.leading, 14)
            // Every row keeps room for all it can show, so rows do not
            // grow and shrink under the pointer as the agents work.
            Reserved(lines: 1) {
                if let git { AgentGitLine(git: git) }
            }
            .padding(.leading, 14)
            if let meter {
                ContextMeter(fill: meter, colors: usageColors, label: meterLabel)
                    .padding(.leading, 14)
                    .padding(.top, 2)
            }
            // A denial takes the last of the lines.
            Reserved(lines: activityLines) {
                VStack(alignment: .leading, spacing: 0) {
                    if let first = agent.approvals.first {
                        ApprovalList(approvals: [first], answer: answer, lines: 1, more: agent.approvals.count - 1)
                    } else if let question = agent.question {
                        // Answered in the pane: its choices are Claude's to show.
                        Text(question)
                            .lineLimit(activityLines)
                            .foregroundStyle(Color.ink(0.85))
                    } else {
                        let lines = agent.denied == nil ? activityLines : activityLines - 1
                        if lines > 0 { preview(lines: lines) }
                    }
                    if let denied = agent.denied, agent.approvals.isEmpty {
                        Text("Denied \(denied)")
                            .lineLimit(1)
                            .foregroundStyle(Agent.State.blocked.color)
                    }
                }
            }
            .padding(.leading, 14)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(
                    isCurrent
                        ? Color.accentColor.opacity(0.35)
                        : Color(nsColor: isHovered ? ChromeColors.shared.tab : .clear))
        )
        // Outlined in the badge's color while the panel's badge counts it:
        // red while blocked on the user, orange while a finished turn is
        // unread.
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(
                    Color(nsColor: (agent.attention ?? .unread).color),
                    lineWidth: agent.attention == .blocked ? 1.5 : 1
                )
                .opacity(agent.attention == nil ? 0 : 1)
        )
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .onTapGesture(perform: select)
        .contextMenu {
            if agent.toReview > 0 {
                Button("Mark All as Reviewed", action: markAllReviewed)
            }
        }
        .help([agent.directory, agent.model].compactMap { $0 }.joined(separator: "\n"))
    }
}

extension AgentRow {
    /// What the agent is at or left behind, in `lines` lines. The user's
    /// own words are marked and dimmer, apart from the agent's.
    @ViewBuilder
    fileprivate func preview(lines: Int) -> some View {
        switch agent.preview {
        case .working(let tool, let prompt):
            if let tool {
                Text(tool)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(Color.ink(0.6))
            }
            if let prompt, tool == nil || lines > 1 {
                Self.asked(prompt, lines: tool == nil ? lines : lines - 1)
            }
        case .message(let message):
            MarkdownPreview(markdown: message, font: textFont)
                .equatable()
                .lineLimit(lines)
                .truncationMode(.tail)
                .foregroundStyle(Color.ink(0.6))
        case .prompt(let prompt):
            Self.asked(prompt, lines: lines)
        case .tools(let tools):
            Text(tools)
                .lineLimit(lines)
                .truncationMode(.tail)
                .foregroundStyle(Color.ink(0.45))
        case .nothing:
            EmptyView()
        }
    }

    private static func asked(_ prompt: String, lines: Int) -> some View {
        Text("› \(prompt)")
            .lineLimit(lines)
            .truncationMode(.tail)
            .foregroundStyle(Color.ink(0.45))
    }
}

/// Claude Code's little figure, drawn by hand from the one it prints at
/// startup. While the agent works it dances, hopping from foot to foot with
/// a sway; otherwise it stands still and dim.
struct ClaudeMark: View {
    let isDancing: Bool

    static let color = Color(red: 0.85, green: 0.47, blue: 0.34)

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !isDancing)) { timeline in
            let time = isDancing ? timeline.date.timeIntervalSinceReferenceDate : 0
            // Two hops a second, a step with each, and a sway every two.
            let beat = time * 2 * .pi * 2
            let hop = abs(sin(beat / 2))
            ClaudeFigure(feetIn: isDancing && Int(time * 2) % 2 == 1)
                .fill(Self.color)
                .rotationEffect(.radians(isDancing ? sin(beat / 4) * 0.22 : 0), anchor: .bottom)
                .scaleEffect(x: 1 + 0.08 * (1 - hop), y: 1 - 0.1 * (1 - hop), anchor: .bottom)
                .offset(y: isDancing ? -2.5 * hop + 1 : 0)
                .opacity(isDancing ? 1 : 0.6)
        }
    }
}

/// The figure as squares on a grid: a wide head with two eyes, an arm out
/// each side, four feet. A square is twice as tall as it is wide, as the
/// quarter of a terminal cell it is copied from.
struct ClaudeFigure: Shape {
    /// Whether the feet are a step closer together.
    var feetIn = false

    private static let body = [
        "...############...",
        "...##.######.##...",
        ".################.",
        "...############...",
    ]
    private static let feetApart = "....#.#....#.#...."
    private static let feetTogether = ".....#.#..#.#....."

    func path(in rect: CGRect) -> Path {
        let rows = Self.body + [feetIn ? Self.feetTogether : Self.feetApart]
        let columns = CGFloat(rows[0].count)
        let unit = min(rect.width / columns, rect.height / (CGFloat(rows.count) * 2))
        let origin = CGPoint(
            x: rect.midX - columns * unit / 2, y: rect.midY - CGFloat(rows.count) * unit)
        var path = Path()
        for (row, line) in rows.enumerated() {
            for (column, mark) in line.enumerated() where mark == "#" {
                path.addRect(
                    CGRect(
                        x: origin.x + CGFloat(column) * unit, y: origin.y + CGFloat(row) * unit * 2,
                        // A hair over, so neighbors leave no seam between them.
                        width: unit + 0.3, height: unit * 2 + 0.3))
            }
        }
        return path
    }
}
