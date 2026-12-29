import AppKit
import SwiftUI
import TTYrantKit

/// An agent's pull requests and tickets by whether they are still worked on.
/// What is not done stays listed over a `/clear`: work goes on over it. What
/// is done stays with the session it was done in.
struct SessionWork: Equatable {
    struct Pull: Equatable, Identifiable {
        var pull: PullRequest
        /// From before a `/clear`.
        var isEarlier: Bool
        var id: String { pull.url }
    }

    struct Ticket: Equatable, Identifiable {
        var ticket: AgentTicket
        var isEarlier: Bool
        var id: AgentTicket.ID { ticket.id }
    }

    /// Those not done, or only since the user last asked something: whoever
    /// waited for one sees it say so, where they were looking.
    var pulls: [Pull] = []
    var tickets: [Ticket] = []
    /// That of the branch, when it is not known to be a session's.
    var branch: PullRequest?
    /// Those only mentioned, without any that is listed as an earlier one.
    var mentioned: [AgentTicket] = []
    /// Those done in the current session, also when an earlier one began them.
    var donePulls: [Pull] = []
    var doneTickets: [Ticket] = []
    /// Those done before a `/clear`, and the tickets only mentioned before it.
    var earlierPulls: [Pull] = []
    var earlierTickets: [Ticket] = []

    init(agent: Agent, pulls: AgentPulls) {
        /// Whether the user has been told, for something that ended at a time.
        /// One whose end is not known is taken for an old one.
        func isOld(_ ended: Date?) -> Bool {
            guard let ended, let prompted = agent.prompted else { return true }
            return ended <= prompted
        }
        /// Whether something of a session before a `/clear` had ended by then.
        /// What ended since did so in the current session, and stays with it.
        func endedEarlier(_ ended: Date?) -> Bool {
            guard let ended, let started = agent.sessionStarted else { return true }
            return ended <= started
        }
        let listed = pulls.session.map { Pull(pull: $0, isEarlier: false) } + pulls.earlier.map { Pull(pull: $0, isEarlier: true) }
        for item in listed {
            if item.pull.state == .open {
                self.pulls.append(item)
            } else if !item.isEarlier, agent.hides(pullRequest: item.id) {
                continue
            } else if item.isEarlier, endedEarlier(item.pull.ended) {
                earlierPulls.append(item)
            } else if isOld(item.pull.ended) {
                donePulls.append(item)
            } else {
                self.pulls.append(item)
            }
        }
        // Cleared, it does not come back as the branch's.
        branch = pulls.branch.flatMap { $0.state != .open && agent.hides(pullRequest: $0.url) ? nil : $0 }

        let earlier = agent.earlierTickets
        for item in agent.tickets.map({ Ticket(ticket: $0, isEarlier: false) }) + earlier.map({ Ticket(ticket: $0, isEarlier: true) }) {
            if item.ticket.progress != .done {
                tickets.append(item)
            } else if !item.isEarlier, agent.hides(ticket: item.id) {
                continue
            } else if item.isEarlier, endedEarlier(item.ticket.finished) {
                earlierTickets.append(item)
            } else if isOld(item.ticket.finished) {
                doneTickets.append(item)
            } else {
                tickets.append(item)
            }
        }
        // No work goes on over the `/clear` for these, so they are here done or not.
        earlierTickets += agent.earlierMentionedTickets.map { Ticket(ticket: $0, isEarlier: true) }
        let shown = Set(earlier.map(\.id))
        mentioned = agent.mentionedTickets.filter { !shown.contains($0.id) }
    }

    var hasEarlier: Bool { !earlierPulls.isEmpty || !earlierTickets.isEmpty }

    /// Those that can still change, for the heading over them.
    var shownPulls: AgentPulls {
        var shown = AgentPulls()
        shown.session = pulls.map(\.pull)
        shown.branch = branch
        return shown
    }

    /// Such as `3 pull requests, 1 ticket`.
    static func count(pulls: Int, tickets: Int) -> String {
        [
            pulls > 0 ? (pulls == 1 ? "1 pull request" : "\(pulls) pull requests") : nil,
            tickets > 0 ? (tickets == 1 ? "1 ticket" : "\(tickets) tickets") : nil,
        ].compactMap(\.self).joined(separator: ", ")
    }
}

/// Rows of an agent's detail that fold, by the session they are shown for:
/// the next one starts with all of them folded.
struct DetailFold: Hashable {
    enum Rows { case donePulls, doneTickets, mentioned, earlier }

    var pane: String
    var session: String?
    var rows: Rows
}

extension AgentStore {
    func isOpen(_ rows: DetailFold.Rows, of agent: Agent) -> Binding<Bool> {
        let fold = DetailFold(pane: agent.paneID, session: agent.sessionID, rows: rows)
        return Binding { self.openFolds.contains(fold) } set: { self.set(fold, isOpen: $0) }
    }
}

/// The line that rows are folded under.
struct FoldLine: View {
    let title: String
    @Binding var isOpen: Bool
    @State private var isHovered = false

    var body: some View {
        Button { isOpen.toggle() } label: {
            HStack(spacing: 4) {
                FoldArrow(isOpen: isOpen, isLit: isHovered)
                Text(title).monospacedDigit().lineLimit(1)
            }
            .foregroundStyle(Color.part(isHovered ? .text : .faintText))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .textSelection(.disabled)
        .onHover { isHovered = $0 }
        .help(isOpen ? "Collapse" : "Expand")
        .foldState(isOpen: isOpen)
    }
}

/// Rows that are listed as they are while they are few, and in one line until
/// it is opened when they are many.
struct FewOrFolded<Item: Identifiable, Row: View>: View {
    /// How many are listed without a fold.
    static var few: Int { 3 }

    let items: [Item]
    /// What the line says after their number, such as `done`.
    let word: String
    @Binding var isOpen: Bool
    @ViewBuilder let row: (Item) -> Row

    var body: some View {
        if items.count <= Self.few {
            ForEach(items) { row($0) }
        } else {
            FoldLine(title: "\(items.count) \(word)", isOpen: $isOpen)
            if isOpen { ForEach(items) { row($0) }.padding(.leading, 16) }
        }
    }
}

/// The pull requests and tickets done before a `/clear`, and the tickets only
/// mentioned before it, in one line until it is opened. Once cleared, the line offers them back.
struct EarlierBlock: View {
    let work: SessionWork
    /// How many the user has just cleared.
    let clearedPulls: Int
    let clearedTickets: Int
    /// Whether something keeps up with the pull requests.
    var areKept = true
    /// What says of a pull request, by its URL, that its last check failed.
    let pullMark: (String) -> PullRequestMark
    /// The mark of a plugin, by its id.
    let ticketMark: (String) -> NSImage?
    let show: (AgentTicket) -> Void
    /// Each removes one from the sessions before a `/clear`.
    let removePull: (String) -> Void
    let removeTicket: (AgentTicket.ID) -> Void
    let clear: () -> Void
    let undo: () -> Void
    @Binding var isOpen: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                if work.hasEarlier {
                    let count = SessionWork.count(pulls: work.earlierPulls.count, tickets: work.earlierTickets.count)
                    FoldLine(title: "Before /clear: \(count)", isOpen: $isOpen)
                    Spacer(minLength: 0)
                    HeadingButton(title: "Clear", help: "Take these off the list. Search still finds them.") {
                        isOpen = false
                        clear()
                    }
                } else {
                    Text("Cleared \(SessionWork.count(pulls: clearedPulls, tickets: clearedTickets))")
                        .foregroundStyle(Color.part(.faintText))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    HeadingButton(title: "Undo", icon: .undo, help: "Bring back what was just cleared", action: undo)
                }
            }
            .monospacedDigit()
            if isOpen, work.hasEarlier {
                Group {
                    ForEach(work.earlierPulls) { item in
                        PullRequestRow(pull: item.pull, mark: pullMark(item.id), isKept: areKept) { removePull(item.id) }
                    }
                    ForEach(work.earlierTickets) { item in
                        TicketRow(
                            ticket: item.ticket, mark: ticketMark(item.ticket.plugin), show: { show(item.ticket) },
                            remove: { removeTicket(item.id) })
                    }
                }
                .padding(.leading, 16)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
