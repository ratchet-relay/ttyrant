import AppKit
import PluginKit
import SwiftUI
import TTYrantKit

/// An agent's tickets in its detail: those its session works on, those only
/// mentioned in its prompts, and those from before a `/clear`.
struct TicketsBlock: View {
    let agent: Agent
    let store: AgentStore
    /// Shows a ticket in the Tickets panel.
    let show: (AgentTicket) -> Void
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
                TicketField(finder: finder) { await finder.add(pasted: $0, pane: agent.paneID) } close: { isAdding = false }
                    // Room under the heading's button.
                    .padding(.top, 4)
            }
            ForEach(agent.tickets) { ticket in
                TicketRow(ticket: ticket, mark: finder.mark(ticket.plugin), show: { show(ticket) }, remove: { remove(ticket, earlier: false) })
            }
            if !agent.mentionedTickets.isEmpty {
                MentionedTickets(
                    tickets: agent.mentionedTickets, finder: finder, show: show, link: { store.link(ticket: $0.id, paneID: agent.paneID) },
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
                TicketRow(ticket: ticket, mark: finder.mark(ticket.plugin), show: { show(ticket) }, remove: { remove(ticket, earlier: true) })
            }
        }
    }

    private func remove(_ ticket: AgentTicket, earlier: Bool) {
        store.remove(ticket: ticket.id, earlier: earlier, paneID: agent.paneID)
    }
}

/// Where the user pastes a ticket.
private struct TicketField: View {
    let finder: TicketFinder
    /// Gives what went wrong.
    let add: (String) async -> String?
    let close: () -> Void
    @State private var text = ""
    @State private var problem: String?
    /// Who would be asked for the text; nil until that is known.
    @State private var takers: [TicketFinder.Taker]?
    @State private var isBusy = false
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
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
            } else if let takers {
                TicketTakers(takers: takers, mark: finder.mark)
            }
        }
        // A turn later: asked at once, the terminal kept the keyboard in the app, though not in a test's window.
        .onAppear { Task { isFocused = true } }
        .task(id: text) {
            let found = await finder.takers(of: text)
            if !Task.isCancelled { takers = found }
        }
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

/// The plugins that would be asked for a ticket, and what each takes it for: a line each.
struct TicketTakers: View {
    let takers: [TicketFinder.Taker]
    let mark: (String) -> NSImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if takers.isEmpty { Text(TicketFinder.noTicket) }
            ForEach(takers) { taker in
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    TicketMark(mark: mark(taker.id), size: 12)
                    Text(([taker.name] + taker.labels).joined(separator: " · ")).fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(Color.ink(0.5))
        .padding(.leading, 2)
        .textSelection(.disabled)
    }
}

/// The mark of a ticket's plugin in the color around it, or a ticket for a plugin that has none.
struct TicketMark: View {
    let mark: NSImage?
    let size: CGFloat

    var body: some View {
        Group {
            if let mark {
                Image(nsImage: mark).renderingMode(.template).resizable().scaledToFit().frame(width: size, height: size)
                    .alignmentGuide(.firstTextBaseline) { $0.height * 0.85 }
            } else {
                IconView(.ticket, size: size)
            }
        }
        .accessibilityHidden(true)
    }
}

/// The tickets only mentioned, in one line until it is opened.
private struct MentionedTickets: View {
    let tickets: [AgentTicket]
    let finder: TicketFinder
    let show: (AgentTicket) -> Void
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
                TicketRow(ticket: ticket, mark: finder.mark(ticket.plugin), show: { show(ticket) }, link: { link(ticket) }, remove: { remove(ticket) })
            }
            .padding(.leading, 16)
        }
    }
}

/// A ticket's key and how it stands, with its title below: a key can be long.
private struct TicketRow: View {
    let ticket: AgentTicket
    /// Its plugin's.
    let mark: NSImage?
    let show: () -> Void
    /// Nil for one that is linked.
    var link: (() -> Void)?
    let remove: () -> Void
    @State private var isHovered = false
    @State private var isOverKey = false

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            VStack(alignment: .leading, spacing: 1) {
                Button(action: show) {
                    HStack(spacing: 6) {
                        TicketMark(mark: mark, size: 13).foregroundStyle(Color.ink(0.55))
                        Text(ticket.key)
                            .underline(isOverKey)
                            .monospacedDigit()
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(ticket.status).foregroundStyle(ticket.progress.color).lineLimit(1).fixedSize()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { isOverKey = $0 }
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
            Button("Open in Browser", action: ticket.openInBrowser)
            if let link { Button("Link", action: link) }
            Button("Remove", action: remove)
        }
        .accessibilityActions {
            Button("Open in Browser", action: ticket.openInBrowser)
            if let link { Button("Link", action: link) }
            Button("Remove", action: remove)
        }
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
