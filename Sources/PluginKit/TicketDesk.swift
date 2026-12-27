import Foundation

/// Reads the tickets of one platform.
public protocol TicketReader: Sendable {
    /// By the plugin's own id for it, as are the others.
    func ticket(_ id: String) async throws -> TicketAnswer
    func comments(on id: String) async throws -> TicketComments
    func moves(of id: String) async throws -> TicketMoves
}

/// Decides when a plugin reads tickets again, from how things stand in the
/// app: those on screen, now and then and once something may have happened to
/// them. It knows of no platform.
///
/// What the user asks for goes through it too, and at once, so that a ticket
/// just read for them is not read again.
public actor TicketDesk {
    /// How long to wait, in seconds.
    public struct Pace: Sendable {
        /// Between two readings of a ticket on screen.
        public var shown: TimeInterval = 300
        /// The same when something may have happened to it.
        public var recent: TimeInterval = 30
        /// After the platform could not be reached; each time after that twice as long, up to `shown`.
        public var retry: TimeInterval = 10
        /// What comes to be due within this time is read together.
        public var gathering: TimeInterval = 1

        public init() {}
    }

    private struct Entry {
        /// When it was last asked about; nil when that is not known, or got no answer.
        var asked: Date?
        /// Whether its comments and moves were read with it.
        var isComplete = false
        /// Something may have happened to it since.
        var isWanted = false
        /// How many of the user's questions about it are under way.
        var questions = 0
        /// The comments in the last update, while every page of it must have them.
        var sentComments: TicketComments?
    }

    private let pace: Pace
    private let reader: @Sendable () -> any TicketReader
    private let send: @Sendable (PluginUpdate) -> Void

    /// Nil until the app has told it.
    private var context: PluginContext?
    private var shown: Set<String> = []
    private var open: Set<String> = []
    private var entries: [String: Entry] = [:]
    /// How often in a row the platform could not be reached, and when it last could not.
    private var troubles = 0
    private var lastTrouble = Date.distantPast
    /// Until when nothing is read unasked, and whether the platform said so itself.
    private var pause: (until: Date, isOrder: Bool)?
    private var isReading = false
    private var alarm: Task<Void, Never>?
    private var alarmDate: Date?

    /// `reader` is made for each question, as the sign-in may be another by then.
    public init(
        pace: Pace = Pace(), reader: @escaping @Sendable () -> any TicketReader, send: @escaping @Sendable (PluginUpdate) -> Void
    ) {
        self.pace = pace
        self.reader = reader
        self.send = send
    }

    deinit { alarm?.cancel() }

    // MARK: What the app tells

    public func take(_ context: PluginContext) {
        let before = Dictionary((self.context?.agents ?? []).map { ($0.id, $0.state) }) { $1 }
        // That it is in front as the plugin starts is no event.
        let cameToFront = context.isInFront && self.context?.isInFront == false
        self.context = context
        open = Set(context.openTickets ?? [])
        shown = Set(context.shownTickets ?? []).union(open)
        if cameToFront { want(context.agents.flatMap { $0.tickets ?? [] } + open) }
        for agent in context.agents where [.idle, .done].contains(agent.state) {
            // Its turn is over: it may have worked on them.
            if let state = before[agent.id], [.working, .blocked].contains(state) { want(agent.tickets ?? []) }
        }
        let now = Date()
        entries = entries.filter { id, entry in
            shown.contains(id) || entry.questions > 0 || entry.asked.map { now.timeIntervalSince($0) < pace.shown } ?? false
        }
        schedule()
    }

    /// The user signed in or out: what was said to the one before does not hold for the next.
    public func signInChanged() {
        (troubles, pause) = (0, nil)
        for id in entries.keys { entries[id]?.asked = nil }
        schedule()
    }

    private func want(_ ids: [String]) {
        let ids = shown.intersection(ids)
        guard !ids.isEmpty else { return }
        for id in ids { entries[id, default: Entry()].isWanted = true }
        // The network may be back, but not at each switch back and forth.
        if let pause, !pause.isOrder { self.pause = (min(pause.until, lastTrouble + pace.retry), false) }
    }

    // MARK: What the user asks for

    public func ticket(_ id: String) async throws -> TicketAnswer {
        try await answer(id) { try await $0.ticket(id) } standing: { $0.standing }
    }

    public func comments(on id: String) async throws -> TicketComments {
        try await answer(id) { try await $0.comments(on: id) } standing: { $0.standing }
    }

    /// A ticket was found in a text, and so was read.
    public func found(_ answer: TicketAnswer, asked: Date) {
        note(answer.standing)
        if let id = answer.ticket?.id {
            entries[id, default: Entry()].asked = asked
            entries[id]?.sentComments = nil
        }
        schedule()
    }

    private func answer<Answer: Sendable>(
        _ id: String, _ ask: (any TicketReader) async throws -> Answer, standing: (Answer) -> TicketStanding?
    ) async throws -> Answer {
        let began = Date()
        entries[id, default: Entry()].questions += 1
        defer {
            entries[id]?.questions -= 1
            // The answer goes to one page, and the app may have dropped an update for it.
            entries[id]?.sentComments = nil
            schedule()
        }
        let answer = try await ask(reader())
        let isReached = note(standing(answer))
        // The app asks for the comments with the ticket: that either had no answer counts.
        entries[id]?.asked = isReached && lastTrouble < began ? began : nil
        entries[id]?.isComplete = true
        entries[id]?.isWanted = false
        return answer
    }

    // MARK: When

    /// Whether the platform was reached, by what it said of itself.
    @discardableResult
    private func note(_ standing: TicketStanding?) -> Bool {
        guard let standing, standing.state == .unreachable else {
            (troubles, pause) = (0, nil)
            return true
        }
        let now = Date()
        troubles += 1
        lastTrouble = now
        if let seconds = standing.retryAfter, seconds > 0 {
            pause = (now + seconds, true)
        } else {
            pause = (now + min(pace.retry * pow(2, Double(min(troubles, 20) - 1)), pace.shown), false)
        }
        return false
    }

    /// When a ticket is to be read; nil while the user's own question about it is under way.
    private func due(_ id: String) -> Date? {
        guard let entry = entries[id] else { return .distantPast }
        guard entry.questions == 0 else { return nil }
        guard let asked = entry.asked else { return .distantPast }
        return asked + (entry.isWanted || open.contains(id) && !entry.isComplete ? min(pace.recent, pace.shown) : pace.shown)
    }

    private func schedule() {
        let planned = alarmDate
        alarm?.cancel()
        (alarm, alarmDate) = (nil, nil)
        guard !isReading, var next = shown.compactMap(due).min() else { return }
        let now = Date()
        // More that comes to be due does not put off what was planned.
        next = max(next, min(now + pace.gathering, planned ?? .distantFuture))
        if let pause { next = max(next, pause.until) }
        alarmDate = next
        alarm = Task { [weak self] in
            // Also runs on while the Mac sleeps.
            try? await Task.sleep(for: .seconds(next.timeIntervalSince(now)))
            guard !Task.isCancelled else { return }
            await self?.readDue()
        }
    }

    // MARK: Reading

    private func readDue() async {
        guard !isReading else { return }
        isReading = true
        // Another may have been planned while this was on its way here.
        alarm?.cancel()
        (alarm, alarmDate) = (nil, nil)
        // In a task of its own: the alarm's may be canceled already, and the reading would be too.
        await Task { await readAllDue() }.value
        isReading = false
        schedule()
    }

    private func readAllDue() async {
        let ids = shown.compactMap { id in due(id).map { (id: id, date: $0) } }.filter { $0.date <= Date() }
            .sorted { (open.contains($0.id) ? 0 : 1, $0.date, $0.id) < (open.contains($1.id) ? 0 : 1, $1.date, $1.id) }
        for (id, _) in ids {
            // Things may be otherwise since the one before was asked about.
            guard shown.contains(id), let date = due(id), date <= Date(), pause.map({ $0.until <= Date() }) ?? true else { continue }
            await read(id)
        }
    }

    private func read(_ id: String) async {
        let (began, reader, isOpen, before) = (Date(), reader(), open.contains(id), entries[id])
        entries[id, default: Entry()].asked = began
        entries[id]?.isWanted = false
        entries[id]?.isComplete = isOpen
        var reading = TicketReading(id: id, asked: began)
        var isReached = true
        do {
            reading.answer = try await reader.ticket(id)
            isReached = note(reading.answer.standing)
        } catch is CancellationError {
            // Nobody has said anything of the ticket.
            entries[id]?.asked = before?.asked
            entries[id]?.isWanted = true
            return
        } catch {
            reading.answer.standing = Self.standing(error)
        }
        if isOpen, let ticket = reading.answer.ticket {
            if ticket.unavailable?["comments.read"] == nil {
                do {
                    let comments = try await reader.comments(on: id)
                    reading.comments = comments
                    isReached = note(comments.standing)
                } catch {
                    reading.comments = TicketComments(standing: Self.standing(error))
                }
            }
            if isReached, ticket.unavailable?["status.change"] == nil {
                do { reading.moves = try await reader.moves(of: id) } catch {
                    reading.moves = TicketMoves(standing: Self.standing(error))
                }
            }
        }
        if !isReached { entries[id]?.asked = nil }
        // They can be large, and the app ends a plugin that sends far too much unasked.
        if let comments = reading.comments {
            if comments.standing == nil, comments == entries[id]?.sentComments { reading.comments = nil }
            entries[id]?.sentComments = comments.standing == nil ? comments : nil
        } else {
            entries[id]?.sentComments = nil
        }
        // Also when nothing is new: the app may show trouble that is over.
        guard let content = try? JSON(encoding: TicketUpdate(tickets: [reading])) else { return }
        send(PluginUpdate(role: "tickets", content: content))
    }

    /// What nothing can be done about but to try again at the usual pace.
    private static func standing(_ error: any Error) -> TicketStanding {
        TicketStanding(.unreachable, message: (error as? PluginServer.Refusal)?.message ?? "\(error)")
    }
}
