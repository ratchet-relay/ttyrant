import AppKit
import PluginKit
import SwiftUI
import TTYrantKit

/// An agent's tickets in its detail: those its session works on, those only
/// mentioned in its prompts, and those from before a `/clear`.
struct TicketsBlock: View {
    let agent: Agent
    let store: AgentStore
    @State private var isAdding = false

    private var finder: TicketFinder { store.tickets }

    /// Whether there is anything to show, or a ticket could be added.
    static func isShown(for agent: Agent, finder: TicketFinder) -> Bool {
        agent.sessionID != nil && finder.isAvailable || !agent.tickets.isEmpty || !agent.mentionedTickets.isEmpty
            || !agent.earlierTickets.isEmpty || agent.canUndoClearingTickets
    }

    var body: some View {
        DetailBlock("Tickets") {
            if finder.isAvailable, agent.sessionID != nil {
                HeadingButton(title: "Add", icon: .add, help: "Add a ticket by its link, key or number") { isAdding.toggle() }
            }
        } content: {
            if isAdding {
                TicketField { await finder.add(pasted: $0, pane: agent.paneID) } close: { isAdding = false }
            }
            ForEach(agent.tickets) { ticket in
                TicketRow(ticket: ticket, remove: { remove(ticket, earlier: false) })
            }
            if !agent.mentionedTickets.isEmpty {
                MentionedTickets(
                    tickets: agent.mentionedTickets, link: { store.link(ticket: $0.id, paneID: agent.paneID) },
                    remove: { remove($0, earlier: false) })
            }
            earlier
            if let note = finder.note(for: agent) {
                TicketNote(standing: note) { finder.dismiss(note) }
            }
        }
        // Kept current while it is on screen.
        .task {
            while !Task.isCancelled {
                finder.retry(pane: agent.paneID)
                finder.refresh(pane: agent.paneID)
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    @ViewBuilder private var earlier: some View {
        let tickets = agent.earlierTickets
        let undoes = agent.canUndoClearingTickets
        if !tickets.isEmpty || undoes {
            HStack(spacing: 6) {
                Text("Before /clear").foregroundStyle(Color.ink(0.4))
                Spacer(minLength: 0)
                if undoes {
                    HeadingButton(title: "Undo", icon: .undo, help: "Bring back the tickets just cleared") {
                        store.undoClearingTickets(paneID: agent.paneID)
                    }
                } else {
                    HeadingButton(title: "Clear", help: "Take these off the list. Search still finds them.") {
                        store.hideEarlierTickets(paneID: agent.paneID)
                    }
                }
            }
            .font(.system(size: 10, weight: .semibold))
            .padding(.top, 4)
            ForEach(tickets) { ticket in
                TicketRow(ticket: ticket, remove: { remove(ticket, earlier: true) })
            }
        }
    }

    private func remove(_ ticket: AgentTicket, earlier: Bool) {
        store.remove(ticket: ticket.id, earlier: earlier, paneID: agent.paneID)
    }
}

/// Where the user pastes a ticket.
private struct TicketField: View {
    /// Gives what went wrong.
    let add: (String) async -> String?
    let close: () -> Void
    @State private var text = ""
    @State private var problem: String?
    @State private var isBusy = false
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            TextField("Paste a ticket", text: $text)
                .textFieldStyle(.roundedBorder)
                .focused($isFocused)
                .disabled(isBusy)
                .onSubmit(submit)
                .onExitCommand(perform: close)
                .onChange(of: text) { problem = nil }
            if let problem {
                Text(problem)
                    .foregroundStyle(Agent.warningColor)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear { isFocused = true }
    }

    private func submit() {
        guard !isBusy, !text.allSatisfy(\.isWhitespace) else { return }
        isBusy = true
        Task {
            problem = await add(text)
            isBusy = false
            if problem == nil { close() } else { isFocused = true }
        }
    }
}

/// The tickets only mentioned, in one line until it is opened.
private struct MentionedTickets: View {
    let tickets: [AgentTicket]
    let link: (AgentTicket) -> Void
    let remove: (AgentTicket) -> Void
    @State private var isOpen = false
    @State private var isHovered = false

    var body: some View {
        Button { isOpen.toggle() } label: {
            HStack(spacing: 4) {
                IconView(isOpen ? .chevronDown : .chevronRight, size: 12)
                Text("\(tickets.count) mentioned").monospacedDigit()
            }
            .foregroundStyle(Color.ink(isHovered ? 0.85 : 0.5))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .textSelection(.disabled)
        .onHover { isHovered = $0 }
        .help(isOpen ? "Collapse" : "Expand")
        .accessibilityValue(isOpen ? "Expanded" : "Collapsed")
        if isOpen {
            ForEach(tickets) { ticket in
                TicketRow(ticket: ticket, link: { link(ticket) }, remove: { remove(ticket) })
            }
            .padding(.leading, 16)
        }
    }
}

/// A ticket's key and how it stands, with its title below: a key can be long.
private struct TicketRow: View {
    let ticket: AgentTicket
    /// Nil for one that is linked.
    var link: (() -> Void)?
    let remove: () -> Void
    @State private var isHovered = false
    @State private var isOverKey = false

    private var color: Color {
        switch ticket.progress {
        case .toDo: Color.hue(red: 0.45, green: 0.78, blue: 0.5)
        case .inProgress: Color.hue(red: 0.9, green: 0.75, blue: 0.4)
        case .done: Color.hue(red: 0.69, green: 0.55, blue: 0.95)
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            VStack(alignment: .leading, spacing: 1) {
                Button(action: open) {
                    HStack(spacing: 6) {
                        Text(ticket.key)
                            .underline(isOverKey)
                            .monospacedDigit()
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(ticket.status).foregroundStyle(color).lineLimit(1).fixedSize()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { isOverKey = $0 }
                .accessibilityAddTraits(.isLink)
                Text(ticket.title)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .foregroundStyle(Color.ink(0.6))
            }
            .help(ticket.title)
            Spacer(minLength: 0)
            // Always there, so that nothing moves on hover.
            HStack(spacing: 6) {
                if let link {
                    RowButton(icon: .link, help: "Link: this session works on it", action: link)
                }
                RowButton(icon: .delete, help: "Remove from this session. Search will no longer find it here.", action: remove)
            }
            .opacity(isHovered ? 1 : 0)
            .allowsHitTesting(isHovered)
            .accessibilityHidden(true)
        }
        // Selectable text would answer a right click with a menu of its own.
        .textSelection(.disabled)
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .contextMenu {
            if let link { Button("Link", action: link) }
            Button("Remove", action: remove)
        }
        .accessibilityActions {
            if let link { Button("Link", action: link) }
            Button("Remove", action: remove)
        }
    }

    private func open() {
        if let url = URL(string: ticket.url), ["https", "http"].contains(url.scheme?.lowercased()) { NSWorkspace.shared.open(url) }
    }
}

private struct RowButton: View {
    let icon: Icon
    let help: String
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            IconView(icon, size: 14)
                .foregroundStyle(Color.ink(isHovered ? 0.95 : 0.55))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(help)
    }
}

/// Why tickets could not be looked up, and where to do something about it.
private struct TicketNote: View {
    let standing: TicketStanding
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(standing.message ?? "")
                    .foregroundStyle(Color.ink(0.6))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                PanelHeaderButton(icon: .dismiss, help: "Dismiss", action: dismiss)
            }
            if let url = standing.url.flatMap(URL.init(string:)), url.scheme == "https" {
                Button("Open in Browser") { NSWorkspace.shared.open(url) }
                    .help(url.absoluteString)
            }
        }
        .textSelection(.disabled)
    }
}
