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
                // The slot stays when it is not thinking, so the numbers line up.
                Image(systemName: "ellipsis")
                    .symbolEffect(.variableColor.iterative.dimInactiveLayers, isActive: agent.state == .working)
                    .foregroundStyle(Agent.State.working.color)
                    .frame(width: 16)
                    .opacity(agent.state == .working ? 1 : 0)
                    .help("Thinking")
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
