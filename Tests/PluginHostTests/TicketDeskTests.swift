import Foundation
import os
import PluginKit
import Testing

/// When a plugin reads tickets by itself. The platform is made up.
@Suite(.timeLimit(.minutes(1))) final class TicketDeskTests {
    private final class Platform: TicketReader {
        struct State {
            var asked: [String] = []
            var standing: TicketStanding?
            var error: PluginServer.Refusal?
            var delay = Duration.zero
            var comments = [TicketComment(id: "1", body: "One")]
        }
        let state = OSAllocatedUnfairLock(initialState: State())

        private func ask(_ what: String) async throws -> TicketStanding? {
            let now = state.withLock { state in
                state.asked.append(what)
                return state
            }
            try await Task.sleep(for: now.delay)
            if let error = now.error { throw error }
            return now.standing
        }

        func ticket(_ id: String) async throws -> TicketAnswer {
            if let standing = try await ask(id) { return TicketAnswer(standing: standing) }
            return TicketAnswer(ticket: Ticket(
                id: id, key: id, title: "T", url: "https://example.com", status: .init(name: "Open", category: .toDo)))
        }
        func comments(on id: String) async throws -> TicketComments { 
            let standing = try await ask("\(id) comments")
            return TicketComments(comments: standing == nil ? state.withLock { $0.comments } : [], standing: standing)
        }
        func moves(of id: String) async throws -> TicketMoves { TicketMoves(standing: try await ask("\(id) moves")) }
    }

    private let platform = Platform()
    private let told = OSAllocatedUnfairLock(initialState: [TicketReading]())

    private var asked: [String] { platform.state.withLock { $0.asked } }
    private var readings: [TicketReading] { told.withLock { $0 } }

    /// One that reads each ticket once, and again only when something happens.
    private func desk(_ change: (inout TicketDesk.Pace) -> Void = { _ in }) -> TicketDesk {
        var pace = TicketDesk.Pace()
        (pace.shown, pace.recent, pace.retry, pace.gathering) = (600, 0, 600, 0.05)
        change(&pace)
        return TicketDesk(pace: pace, reader: { [platform] in platform }) { [told] update in
            guard update.role == "tickets", let read = try? update.content.decoded(as: TicketUpdate.self) else { return }
            told.withLock { $0 += read.tickets }
        }
    }

    private func context(
        _ state: PluginContext.Agent.State = .working, isInFront: Bool = true, shown: [String] = ["a"], open: [String] = []
    ) -> PluginContext {
        PluginContext(
            isInFront: isInFront, agents: [.init(id: "p", state: state, tickets: ["a", "b"]), .init(id: "q", state: state, tickets: ["c"])],
            shownTickets: shown, openTickets: open)
    }

    private func wait(until done: () -> Bool) async throws {
        for _ in 0..<2000 where !done() { try await Task.sleep(for: .milliseconds(5)) }
        try #require(done())
    }

    /// Long enough for a reading that was planned to have begun.
    private func settle() async throws { try await Task.sleep(for: .milliseconds(300)) }

    @Test func onlyWhatIsOnScreenIsReadAndNotAtEachSwitch() async throws {
        let desk = desk()
        await desk.take(context(shown: []))
        try await settle()
        #expect(asked.isEmpty)
        await desk.take(context(shown: ["a"]))
        try await wait { readings.count == 1 }
        for shown in [[], ["a"], [], ["a"]] { await desk.take(context(shown: shown)) }
        try await settle()
        #expect(asked == ["a"])
        #expect(readings.first?.answer.ticket?.id == "a" && readings.first?.comments == nil)
    }

    @Test func itIsReadAgainOnceItsTimeIsUp() async throws {
        let desk = desk { $0.shown = 0.2 }
        await desk.take(context())
        try await wait { readings.count >= 3 }
        let times = readings.map(\.asked)
        #expect(times[1] - times[0] >= 0.19 && times[2] - times[1] >= 0.19)
        await desk.take(context(shown: []))
        try await settle()
        let count = asked.count
        try await settle()
        #expect(asked.count == count)
    }

    /// One that is open is read with all its page shows.
    @Test func anOpenTicketIsReadWithItsCommentsAndMoves() async throws {
        let desk = desk()
        await desk.take(context(shown: [], open: ["a"]))
        try await wait { readings.count == 1 }
        #expect(asked == ["a", "a comments", "a moves"])
        #expect(readings[0].comments != nil && readings[0].moves != nil)
    }

    @Test func theEndOfATurnReadsTheAgentsTicketsOnce() async throws {
        let desk = desk()
        await desk.take(context(shown: ["a", "c"]))
        try await wait { readings.count == 2 }
        // The app says more than once how things stand as a turn ends.
        var ended = context(shown: ["a", "c"])
        ended.agents[0].state = .done
        await desk.take(ended)
        ended.agents[0].folders = [.init(path: "/a")]
        await desk.take(ended)
        try await wait { readings.count == 3 }
        try await settle()
        // Neither the other agent's nor one that is not on screen.
        #expect(asked.suffix(from: 2) == ["a"])
    }

    @Test func comingToTheFrontReadsAllThatIsOnScreen() async throws {
        let desk = desk()
        await desk.take(context(isInFront: false, shown: ["a", "c"]))
        try await wait { readings.count == 2 }
        await desk.take(context(isInFront: true, shown: ["a", "c"]))
        try await wait { readings.count == 4 }
        await desk.take(context(isInFront: false, shown: ["a", "c"]))
        try await settle()
        #expect(asked.count == 4)
    }

    /// It is put off, not left out: what happened may be just what changed it.
    @Test func whatWasJustReadIsReadAgainOnlyAfterAWhile() async throws {
        let desk = desk { $0.recent = 0.6 }
        await desk.take(context())
        try await wait { readings.count == 1 }
        await desk.take(context(.done))
        try await settle()
        #expect(asked.count == 1)
        try await wait { readings.count == 2 }
        #expect(readings[1].asked - readings[0].asked >= 0.59)
    }

    /// The app asks for a page the user opens, and says at the same time that it is open.
    @Test func whatTheUserJustReadIsNotReadAgain() async throws {
        let desk = desk()
        platform.state.withLock { $0.delay = .milliseconds(200) }
        async let ticket = desk.ticket("a")
        async let comments = desk.comments(on: "a")
        await desk.take(context(shown: ["a"], open: ["a"]))
        _ = try await (ticket, comments)
        try await settle()
        #expect(asked.sorted() == ["a", "a comments"])
        #expect(readings.isEmpty)
    }

    @Test func whatWasJustFoundIsNotReadAgain() async throws {
        let desk = desk()
        await desk.found(try await platform.ticket("a"), asked: Date())
        await desk.take(context())
        try await settle()
        #expect(asked == ["a"])
    }

    /// One question finds out that there is no network, not one for each ticket.
    @Test func withoutANetworkItIsTriedLessAndLessOften() async throws {
        let desk = desk { ($0.retry, $0.shown) = (0.2, 600) }
        platform.state.withLock { $0.standing = TicketStanding(.unreachable, message: "No network.") }
        await desk.take(context(shown: ["a", "b", "c"]))
        try await wait { readings.count == 3 }
        let times = readings.map(\.asked)
        #expect(times[1] - times[0] >= 0.19 && times[2] - times[1] >= 0.39)
        #expect(readings[0].answer.standing?.message == "No network.")
        platform.state.withLock { $0.standing = nil }
        try await wait { Set(readings.filter { $0.answer.ticket != nil }.map(\.id)) == ["a", "b", "c"] }
    }

    @Test func aPlatformThatSaysToWaitIsNotAskedUnlessTheUserDoes() async throws {
        let desk = desk { $0.retry = 0.05 }
        platform.state.withLock { $0.standing = TicketStanding(.unreachable, message: "Asked too much.", retryAfter: 600) }
        await desk.take(context(isInFront: false, shown: ["a", "c"]))
        try await wait { readings.count == 1 }
        // Not even for an event.
        await desk.take(context(.done, shown: ["a", "c"]))
        try await settle()
        #expect(asked.count == 1)
        platform.state.withLock { $0.standing = nil }
        #expect(try await desk.ticket("a").ticket != nil)
        // It answers again: so the rest can be read.
        try await wait { readings.contains { $0.id == "c" } }
        #expect(asked.count == 3)
    }

    @Test func anotherSignInIsTriedAtOnce() async throws {
        let desk = desk()
        platform.state.withLock { $0.standing = TicketStanding(.signedOut) }
        await desk.take(context())
        try await wait { readings.count == 1 }
        try await settle()
        #expect(asked.count == 1)
        platform.state.withLock { $0.standing = nil }
        await desk.signInChanged()
        try await wait { readings.last?.answer.ticket != nil }
    }

    /// What nobody can do anything about is said in the plugin's words, and waits its turn.
    @Test func aRefusalIsToldAndNotTriedAgainSoon() async throws {
        let desk = desk { $0.retry = 0.05 }
        platform.state.withLock { $0.error = PluginServer.Refusal("It said no.") }
        await desk.take(context())
        try await wait { readings.count == 1 }
        #expect(readings[0].answer.standing?.message == "It said no.")
        try await settle()
        #expect(asked.count == 1)
    }

    /// What happens in the app just as a reading begins does not cancel it.
    @Test func aReadingIsNotCutShortByWhatHappensMeanwhile() async throws {
        let desk = desk { ($0.shown, $0.gathering) = (0.001, 0.001) }
        platform.state.withLock { $0.delay = .milliseconds(1) }
        let (shown, end) = (context(shown: ["a", "b"]), Date() + 2)
        await withTaskGroup { group in
            for _ in 0..<4 {
                group.addTask {
                    while Date() < end { await desk.take(shown) }
                }
            }
        }
        await desk.take(context(shown: []))
        #expect(readings.count > 20)
        #expect(readings.filter { $0.answer.ticket == nil }.isEmpty)
    }

    /// They can be large, and the app ends a plugin that sends far too much unasked.
    @Test func commentsAreSentOnlyWhenTheAppMayNotHaveThem() async throws {
        let desk = desk()
        let open = { (isInFront: Bool) in self.context(isInFront: isInFront, open: ["a"]) }
        /// Has it read once more, and gives what it sent of the comments.
        func next() async throws -> [String]? {
            let count = readings.count
            await desk.take(open(false))
            await desk.take(open(true))
            try await wait { readings.count > count }
            return readings.last?.comments?.comments.map(\.id)
        }
        await desk.take(open(true))
        try await wait { readings.count == 1 }
        #expect(readings[0].comments?.comments.count == 1)
        #expect(try await next() == nil)
        platform.state.withLock { $0.comments.append(TicketComment(id: "2", body: "Two")) }
        #expect(try await next() == ["1", "2"])
        #expect(try await next() == nil)
        // One page has them from its own question, and another of the same ticket may not.
        _ = try await desk.comments(on: "a")
        #expect(try await next() == ["1", "2"])
        // Trouble is shown, so that it is over has to be told.
        platform.state.withLock { $0.standing = TicketStanding(.notAuthorized) }
        _ = try await next()
        platform.state.withLock { $0.standing = nil }
        #expect(try await next() == ["1", "2"])
    }
}
