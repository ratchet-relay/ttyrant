import AppKit
import SwiftUI
import Testing
import TTYrantKit
@testable import TTYrantUI

@MainActor
@Suite struct SessionWorkTests {
    private let then = Date(timeIntervalSince1970: 1_000_000)

    private func pull(_ number: Int, _ state: PullRequest.State, _ title: String = "", ended: Date? = nil) -> PullRequest {
        var pull = PullRequest(number: number, title: title, url: "https://github.com/o/r/pull/\(number)", state: state)
        pull.ended = ended
        return pull
    }

    private func ticket(
        _ number: Int, _ progress: AgentTicket.Progress, _ title: String = "", reason: AgentTicket.Reason = .branch
    ) -> AgentTicket {
        AgentTicket(
            plugin: "p", ticket: "\(number)", key: "KEY-\(number)", title: title, url: "https://example.com/\(number)",
            status: progress == .done ? "Done" : "In progress", progress: progress, reason: reason)
    }

    private func apply(_ name: String, _ session: String, _ rest: String = "", at date: Date, to roster: inout AgentRoster) throws {
        let json = #"{"hook_event_name":"\#(name)","session_id":"\#(session)"\#(rest)}"#
        roster.apply(try #require(AgentEvent(paneID: "p", payload: Data(json.utf8))), at: date)
    }

    private func roster(tickets: [AgentTicket]) throws -> AgentRoster {
        var roster = AgentRoster()
        try apply("SessionStart", "s1", #","source":"startup""#, at: then, to: &roster)
        try apply("UserPromptSubmit", "s1", #","prompt":"go""#, at: then, to: &roster)
        roster.change(ticketsOf: "s1", paneID: "p") { held in tickets.forEach { held.add($0) } }
        return roster
    }

    private func work(_ roster: AgentRoster, _ pulls: AgentPulls = AgentPulls()) throws -> SessionWork {
        SessionWork(agent: try #require(roster["p"]), pulls: pulls)
    }

    /// A `/clear` partway through the work leaves its rows as they were.
    @Test func whatIsNotDoneKeepsItsRowOverAClear() throws {
        var roster = try roster(tickets: [ticket(1, .inProgress), ticket(2, .done)])
        var before = AgentPulls(), after = AgentPulls()
        before.session = [pull(1, .open), pull(2, .merged)]
        after.earlier = before.session
        let first = try work(roster, before)
        try apply("SessionStart", "s2", #","source":"clear""#, at: then + 1, to: &roster)
        let second = try work(roster, after)
        for work in [first, second] {
            #expect(work.pulls.map(\.pull.number) == [1])
            #expect(work.tickets.map(\.ticket.key) == ["KEY-1"])
        }
        #expect(first.donePulls.map(\.pull.number) == [2] && first.doneTickets.map(\.ticket.key) == ["KEY-2"])
        #expect(!first.hasEarlier)
        #expect(second.earlierPulls.map(\.pull.number) == [2] && second.earlierTickets.map(\.ticket.key) == ["KEY-2"])
        #expect(second.donePulls.isEmpty && second.doneTickets.isEmpty)
        #expect(!first.tickets[0].isEarlier && second.tickets[0].isEarlier)

        // Found again by its branch, it is still listed once, and so it is when only mentioned.
        roster.change(ticketsOf: "s2", paneID: "p") { $0.add(ticket(1, .inProgress, reason: .prompt)) }
        #expect(try work(roster).tickets.count == 1 && work(roster).mentioned.isEmpty)
        roster.change(ticketsOf: "s2", paneID: "p") { $0.add(ticket(1, .inProgress)) }
        #expect(try work(roster).tickets.map(\.isEarlier) == [false])
    }

    /// Whoever waits for one sees it say so, until they ask something new.
    @Test func whatIsJustDoneStaysUntilTheNextPrompt() throws {
        var roster = try roster(tickets: [ticket(1, .inProgress)])
        roster.update(ticket: ticket(1, .done).id, from: ticket(1, .done))
        var pulls = AgentPulls()
        pulls.session = [pull(1, .merged, ended: then + 1), pull(2, .closed, ended: then - 1), pull(3, .merged)]
        let seen = try work(roster, pulls)
        #expect(seen.pulls.map(\.pull.number) == [1] && seen.donePulls.map(\.pull.number) == [2, 3])
        #expect(seen.tickets.map(\.ticket.status) == ["Done"] && seen.doneTickets.isEmpty)
        try apply("UserPromptSubmit", "s1", #","prompt":"next""#, at: Date() + 1, to: &roster)
        let next = try work(roster, pulls)
        #expect(next.pulls.isEmpty && next.tickets.isEmpty)
        #expect(next.donePulls.count == 3 && next.doneTickets.count == 1)
    }

    /// A `/clear` folds all that was done by then. What is done after it stays
    /// with the new session, whatever is asked, until the next `/clear`.
    @Test func aClearFoldsOnlyWhatWasDoneByThen() throws {
        var roster = try roster(tickets: [ticket(1, .inProgress), ticket(2, .done), ticket(3, .inProgress)])
        roster.update(ticket: ticket(1, .done).id, from: ticket(1, .done))
        let cleared = Date() + 60
        try apply("SessionStart", "s2", #","source":"clear""#, at: cleared, to: &roster)
        var pulls = AgentPulls()
        pulls.earlier = [pull(1, .closed, ended: cleared - 1), pull(2, .merged, ended: cleared + 1), pull(3, .open)]
        let new = try work(roster, pulls)
        #expect(new.earlierPulls.map(\.pull.number) == [1] && new.pulls.map(\.pull.number) == [2, 3])
        #expect(new.earlierTickets.map(\.ticket.key) == ["KEY-1", "KEY-2"] && new.tickets.map(\.ticket.key) == ["KEY-3"])

        try apply("UserPromptSubmit", "s2", #","prompt":"next""#, at: cleared + 2, to: &roster)
        let asked = try work(roster, pulls)
        #expect(asked.earlierPulls.map(\.pull.number) == [1] && asked.pulls.map(\.pull.number) == [3])
        #expect(asked.donePulls.map(\.pull.number) == [2] && asked.donePulls.first?.isEarlier == true)

        try apply("SessionStart", "s3", #","source":"clear""#, at: cleared + 3, to: &roster)
        #expect(try work(roster, pulls).earlierPulls.map(\.pull.number) == [1, 2])
    }

    /// One only mentioned goes to the fold with a `/clear`, done or not, and back when it is mentioned again.
    @Test func aClearFoldsWhatWasOnlyMentioned() throws {
        var roster = try roster(tickets: [ticket(1, .toDo, reason: .prompt), ticket(2, .done, reason: .prompt)])
        #expect(try work(roster).mentioned.count == 2 && !work(roster).hasEarlier)
        try apply("SessionStart", "s2", #","source":"clear""#, at: then + 1, to: &roster)
        func earlier() throws -> [String] { try work(roster).earlierTickets.map(\.ticket.key) }
        #expect(try earlier() == ["KEY-1", "KEY-2"] && work(roster).mentioned.isEmpty && work(roster).tickets.isEmpty)

        roster.clearDone(pullRequests: [], tickets: [ticket(1, .toDo).id, ticket(2, .done).id], paneID: "p")
        #expect(try earlier() == [] && roster["p"]?.clearedDone.tickets.count == 2)
        roster.undoClearingDone(paneID: "p")
        #expect(try earlier() == ["KEY-1", "KEY-2"])

        roster.change(ticketsOf: "s2", paneID: "p") { $0.add(ticket(1, .toDo, reason: .prompt)) }
        #expect(try earlier() == ["KEY-2"] && work(roster).mentioned.map(\.key) == ["KEY-1"])
        roster.remove(ticket: ticket(2, .done).id, earlier: true, paneID: "p")
        #expect(try earlier() == [])
    }

    /// Cleared, one does not turn up as the branch's, but is back when it is open again.
    @Test func whatIsClearedStaysAwayWhileItIsDone() throws {
        var roster = try roster(tickets: [ticket(1, .done)])
        let merged = pull(1, .merged)
        roster.note(pullRequests: [merged.url], paneID: "p")
        roster.clearDone(pullRequests: [merged.url], tickets: [ticket(1, .done).id], paneID: "p")
        var pulls = AgentPulls()
        pulls.session = [merged]
        #expect(try work(roster, pulls).donePulls.isEmpty && work(roster, pulls).doneTickets.isEmpty)
        pulls = AgentPulls()
        pulls.branch = merged
        #expect(try work(roster, pulls).branch == nil)

        roster.update(ticket: ticket(1, .done).id, from: ticket(1, .toDo))
        pulls.branch = nil
        pulls.session = [pull(1, .open)]
        #expect(try work(roster, pulls).tickets.count == 1 && work(roster, pulls).pulls.count == 1)
    }

    @Test func theLineCounts() {
        #expect(SessionWork.count(pulls: 3, tickets: 1) == "3 pull requests, 1 ticket")
        #expect(SessionWork.count(pulls: 1, tickets: 0) == "1 pull request")
        #expect(SessionWork.count(pulls: 0, tickets: 2) == "2 tickets")
    }

    private func scrollViews(in view: NSView) -> [NSScrollView] {
        ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap(scrollViews)
    }

    /// The panel with a long session, drawn to a folder if one is given:
    /// one scroll moves all that is under the usage bar, and only the turns near the view are built.
    @Test func everythingUnderTheUsageBarScrollsTogether() async throws {
        var roster = try roster(tickets: [
            ticket(521, .done, "Rename the Jira and GitHub plugins"), ticket(524, .done, "Free the memory of cleared lines"),
            ticket(523, .inProgress, "Keep the history of open terminal tabs when the app quits and reopens"),
            ticket(532, .toDo, "Say when a plugin's own secret could not be read from the Keychain", reason: .prompt),
        ])
        for turn in 0..<60 {
            try apply("UserPromptSubmit", "s1", #","prompt":"scrolled ask \#(turn)""#, at: then + Double(turn), to: &roster)
            try apply("Stop", "s1", #","last_assistant_message":"Done""#, at: then + Double(turn), to: &roster)
        }
        var pulls = AgentPulls()
        pulls.session = [
            pull(531, .open, "Add unlimited as a choice for the lines a terminal keeps"),
            pull(525, .merged, "Name the plugins as integrations"), pull(527, .merged, "Free the memory of cleared lines"),
        ]
        let store = AgentStore(), place = ScrollPlace()
        func panel(_ scheme: ColorScheme) throws -> NSView {
            NSHostingView(rootView: AgentDetailBody(
                agent: try #require(roster["p"]), store: store, git: nil, pulls: pulls, dueClear: nil, place: place)
                .font(.system(size: 13)).foregroundStyle(scheme == .dark ? Color.white : .black)
                .background(scheme == .dark ? Color(white: 0.1) : .white).environment(\.colorScheme, scheme))
        }
        for scheme in [ColorScheme.dark, .light] {
            TurnCard.built.removeAll { $0.hasPrefix("scrolled ask") }
            let view = try panel(scheme)
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 420, height: 520), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = view
            window.orderBack(nil)
            defer { window.close() }
            view.layoutSubtreeIfNeeded()
            try #require(await waitUntil { TurnCard.built.contains { $0.hasPrefix("scrolled ask") } })
            #expect(Set(TurnCard.built.filter { $0.hasPrefix("scrolled ask") }).count < 30)
            func draw(_ name: String) throws {
                guard let folder = ProcessInfo.processInfo.environment["AGENT_DETAIL"] else { return }
                let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: image)
                try #require(image.representation(using: .png, properties: [:]))
                    .write(to: URL(filePath: folder).appending(path: "\(name)-\(scheme == .dark ? "dark" : "light").png"))
            }
            try draw("top")
            let scrolls = scrollViews(in: view)
            #expect(scrolls.count == 2)
            let tall = try #require(scrolls.max { $0.frame.height < $1.frame.height })
            let top = place.top
            tall.contentView.scroll(to: NSPoint(x: 0, y: 203))
            tall.reflectScrolledClipView(tall.contentView)
            #expect(await waitUntil { place.top < top })
            view.layoutSubtreeIfNeeded()
            try draw("scrolled")
        }
    }

    /// A few rows are listed as they are; more take one line.
    @Test func onlyManyRowsAreFolded() {
        func height(_ count: Int) -> CGFloat {
            let rows = FewOrFolded(items: (0..<count).map { ticket($0, .done, "One") }, word: "done", isOpen: .constant(false)) { ticket in
                TicketRow(ticket: ticket, mark: nil, show: {}, remove: {})
            }
            return NSHostingView(rootView: VStack(alignment: .leading, spacing: 4) { rows }.frame(width: 420)).fittingSize.height
        }
        #expect(height(1) < height(2) && height(2) < height(3))
        #expect(height(4) < height(1))
    }

    @Test func theEarlierLineIsOneLineUntilItIsOpened() throws {
        var roster = try roster(tickets: [ticket(1, .done, "One")])
        try apply("SessionStart", "s2", #","source":"clear""#, at: then + 1, to: &roster)
        var pulls = AgentPulls()
        pulls.session = [pull(1, .merged, "Now")]
        pulls.earlier = [pull(2, .merged, "Before")]
        let work = try work(roster, pulls)
        let checks = PullRequestChecks()
        func view(open: Bool) -> some View {
            EarlierBlock(
                work: work, clearedPulls: 0, clearedTickets: 0,
                pullMark: { PullRequestMark(url: $0, checks: checks, trouble: .init()) }, ticketMark: { _ in nil },
                show: { _ in }, removePull: { _ in }, removeTicket: { _ in }, clear: {}, undo: {}, isOpen: .constant(open))
                .font(.system(size: 13)).padding(10).frame(width: 420).background(Color(white: 0.1)).environment(\.colorScheme, .dark)
        }
        func height(_ view: some View) -> CGFloat { NSHostingView(rootView: view).fittingSize.height }
        #expect(height(view(open: false)) < 50)
        #expect(height(view(open: true)) > 80)
        guard let folder = ProcessInfo.processInfo.environment["AGENT_DETAIL"] else { return }
        let hosted = NSHostingView(rootView: view(open: true))
        hosted.frame = NSRect(origin: .zero, size: hosted.fittingSize)
        hosted.layoutSubtreeIfNeeded()
        let image = try #require(hosted.bitmapImageRepForCachingDisplay(in: hosted.bounds))
        hosted.cacheDisplay(in: hosted.bounds, to: image)
        try #require(image.representation(using: .png, properties: [:])).write(to: URL(filePath: folder).appending(path: "open.png"))
    }
}
