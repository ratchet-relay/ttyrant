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
    var activePane: String?
    var font = NSFont.systemFont(ofSize: 13)

    /// Called with an agent's pane id when its row is clicked.
    @ObservationIgnored var onSelect: (String) -> Void = { _ in }
    /// Called by the header's button that puts the panel away.
    @ObservationIgnored var onHide: () -> Void = {}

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
    static func hosted(_ model: AgentsPanelModel) -> NSView {
        let view = NSHostingView(rootView: AgentsPanelView(model: model))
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
                    .foregroundStyle(Color(white: 0.88))
                Spacer()
                PanelHeaderButton(symbol: "minus", help: "Hide", action: model.onHide)
            }
            .padding(.leading, 14)
            .padding(.trailing, 8)
            .frame(height: 40)

            if agents.isEmpty {
                Text("No agents.\nRun claude in a pane.")
                    .font(font)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(Color(white: 0.5))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    // The times in state tick; nothing else changes by itself.
                    TimelineView(.periodic(from: .now, by: 1)) { timeline in
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(agents) { agent in
                                AgentRow(
                                    agent: agent, now: timeline.date, isCurrent: agent.paneID == model.activePane,
                                    select: { model.onSelect(agent.paneID) })
                            }
                        }
                        .font(font)
                        .padding(.horizontal, 6)
                        .padding(.bottom, 8)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

extension Agent.State {
    var label: String {
        switch self {
        case .idle: "Idle"
        case .working: "Working"
        case .blocked: "Needs permission"
        case .done: "Waiting on you"
        }
    }

    var color: Color {
        switch self {
        case .idle: Color(white: 0.45)
        case .working: Color(red: 0.36, green: 0.62, blue: 0.95)
        case .blocked: Color(red: 0.93, green: 0.36, blue: 0.34)
        case .done: Color(red: 0.95, green: 0.68, blue: 0.26)
        }
    }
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

private struct AgentRow: View {
    let agent: Agent
    let now: Date
    /// Whether it runs in the pane that has the keyboard.
    let isCurrent: Bool
    let select: () -> Void
    @State private var isHovered = false

    private var detail: String? {
        switch agent.state {
        case .working, .blocked: agent.toolLine
        case .done, .idle: agent.lastMessage?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Circle()
                    .fill(agent.state.color)
                    .frame(width: 8, height: 8)
                Text(agent.title)
                    .fontWeight(.medium)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(Color(white: 0.92))
                Spacer(minLength: 4)
                if let percent = agent.contextPercent {
                    Text("\(Int(percent.rounded()))%")
                        .monospacedDigit()
                        .fixedSize()
                        .foregroundStyle(percent >= 80 ? Agent.State.done.color : Color(white: 0.5))
                        .help("Context used")
                }
                // Says which agent it is, and dances while it works.
                switch agent.kind {
                case .claude:
                    ClaudeMark(isDancing: agent.state == .working)
                        .frame(width: 16, height: 16)
                        .help(agent.state == .working ? "Claude, thinking" : "Claude")
                }
            }
            HStack(spacing: 4) {
                Text(agent.state.label)
                    .foregroundStyle(agent.state == .idle || agent.state == .working ? Color(white: 0.6) : agent.state.color)
                Text(AgentTime.elapsed(now.timeIntervalSince(agent.since)))
                    .monospacedDigit()
                    .foregroundStyle(Color(white: 0.5))
            }
            .lineLimit(1)
            .padding(.leading, 14)
            if let detail, !detail.isEmpty {
                Text(detail)
                    .lineLimit(agent.state == .done ? 3 : 1)
                    .truncationMode(.tail)
                    .foregroundStyle(Color(white: 0.6))
                    .padding(.leading, 14)
            }
            if let denied = agent.denied {
                Text("Denied \(denied)")
                    .lineLimit(1)
                    .foregroundStyle(Agent.State.blocked.color)
                    .padding(.leading, 14)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(
                    isCurrent
                        ? Color.accentColor.opacity(0.35)
                        : Color(nsColor: isHovered ? TabBarView.tabColor : .clear))
        )
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .onTapGesture(perform: select)
        .help([agent.directory, agent.model].compactMap { $0 }.joined(separator: "\n"))
    }
}

/// Claude's spark, drawn by hand: a burst of uneven rays in its orange.
/// While the agent works it dances, a hop with a sway and a spin; otherwise
/// it stands still and dim.
struct ClaudeMark: View {
    let isDancing: Bool

    static let color = Color(red: 0.85, green: 0.47, blue: 0.34)

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !isDancing)) { timeline in
            let time = isDancing ? timeline.date.timeIntervalSinceReferenceDate : 0
            // Two hops a second; the sway takes two hops, the spin eight.
            let beat = time * 2 * .pi * 2
            let hop = abs(sin(beat / 2))
            ClaudeSpark()
                .stroke(Self.color, style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
                .rotationEffect(.radians(isDancing ? sin(beat / 2) * 0.45 + time * .pi / 2 : 0))
                .scaleEffect(x: 1 + 0.12 * (1 - hop), y: 1 - 0.14 * (1 - hop), anchor: .bottom)
                .offset(y: isDancing ? -2.5 * hop + 1 : 0)
                .opacity(isDancing ? 1 : 0.55)
        }
    }
}

/// The rays of the spark, from near the center out to uneven lengths.
struct ClaudeSpark: Shape {
    /// Each ray's length, as a part of the radius.
    private static let rays: [CGFloat] = [1, 0.78, 0.94, 0.72, 1, 0.8, 0.92, 0.74, 0.98, 0.76, 0.9, 0.7]

    func path(in rect: CGRect) -> Path {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let radius = min(rect.width, rect.height) / 2 - 1
        var path = Path()
        for (index, length) in Self.rays.enumerated() {
            let angle = CGFloat(index) / CGFloat(Self.rays.count) * 2 * .pi - .pi / 2
            let direction = CGPoint(x: cos(angle), y: sin(angle))
            path.move(to: CGPoint(x: center.x + direction.x * radius * 0.22, y: center.y + direction.y * radius * 0.22))
            path.addLine(
                to: CGPoint(x: center.x + direction.x * radius * length, y: center.y + direction.y * radius * length))
        }
        return path
    }
}
