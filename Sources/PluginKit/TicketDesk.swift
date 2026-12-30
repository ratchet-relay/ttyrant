import Foundation

/// Reads the tickets of one platform.
public protocol TicketReader: Sendable {
    /// By the plugin's own id for it, as are the others.
    func ticket(_ id: String) async throws -> TicketAnswer
    func comments(on id: String) async throws -> TicketComments
    func moves(of id: String) async throws -> TicketMoves

    /// How many tickets it can read with one request.
    var most: Int { get }
    /// Reads as many as that. Throws only a `CancellationError`: trouble is each ticket's own.
    func tickets(_ ids: [String]) async throws -> [String: Result<TicketAnswer, any Error>]
}

extension TicketReader {
    public var most: Int { 1 }

    public func tickets(_ ids: [String]) async throws -> [String: Result<TicketAnswer, any Error>] {
        var answers: [String: Result<TicketAnswer, any Error>] = [:]
        for id in ids {
            do { answers[id] = .success(try await ticket(id)) } catch let error as CancellationError {
                throw error
            } catch {
                answers[id] = .failure(error)
            }
        }
        return answers
    }
}

/// Decides when a plugin reads tickets again, from how things stand in the
/// app: those on screen, now and then and once something may have happened to
/// them. It knows of no platform.
///
/// What the user asks for goes through it too, and at once, so that a ticket
/// just read for them is not read again.
public actor TicketDesk {
    /// How long to wait, in seconds, and what for.
    public struct Pace: Equatable, Sendable {
        /// Whether tickets are read unasked at all.
        public var isAutomatic = true
        /// Whether an agent's tickets are read when its turn is over.
        public var followsAgents = true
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
        /// The platform last said that the user is not signed in.
        var isSignedOut = false
        /// The user has signed in since: it is read whatever they have set.
        var isByUser = false
        /// How many of the user's questions about it are under way.
        var questions = 0
        /// The comments in the last update, while every page of it must have them.
        var sentComments: TicketComments?
    }

    private var pace: Pace
    private let counter: RequestCounter?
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

    /// `reader` is made for each question, as the sign-in may be another by
    /// then. While `counter` is at the user's limit, nothing is read unasked.
    public init(
        pace: Pace = Pace(), counter: RequestCounter? = nil, reader: @escaping @Sendable () -> any TicketReader,
        send: @escaping @Sendable (PluginUpdate) -> Void
    ) {
        self.pace = pace
        self.counter = counter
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
        for agent in context.agents where pace.followsAgents && [.idle, .done].contains(agent.state) {
            // Its turn is over: it may have worked on them.
            if let state = before[agent.id], [.working, .blocked].contains(state) { want(agent.tickets ?? []) }
        }
        let now = Date()
        entries = entries.filter { id, entry in
            shown.contains(id) || entry.questions > 0 || entry.asked.map { now.timeIntervalSince($0) < pace.shown } ?? false
        }
        schedule()
    }

    /// The user has changed a setting. Only when tickets are read next
    /// depends on it: none is read for the change itself, unless its time is up now.
    public func set(_ pace: Pace) {
        self.pace = pace
        // The limit is the counter's, and may be another too.
        schedule()
    }

    /// The user signed in or out: what was said to the one before does not hold for the next.
    public func signInChanged() {
        (troubles, pause) = (0, nil)
        for (id, entry) in entries {
            entries[id]?.asked = nil
            // Who signs in wants an end to being told that they are not.
            if entry.isSignedOut { entries[id]?.isByUser = true }
        }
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
        entries[id]?.isByUser = false
        entries[id]?.isSignedOut = standing(answer)?.state == .signedOut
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

    /// The same by what the user has set: nil when it is not to be read unasked.
    private func turn(of id: String) -> Date? {
        guard let due = due(id), entries[id]?.isByUser != true else { return due(id) }
        return pace.isAutomatic ? max(due, counter?.pause ?? .distantPast) : nil
    }

    private func schedule() {
        guard !isReading, var next = shown.compactMap(turn).min() else {
            alarm?.cancel()
            (alarm, alarmDate) = (nil, nil)
            return
        }
        let now = Date()
        // More that comes to be due does not put off what was planned.
        next = max(next, min(now + pace.gathering, alarmDate ?? .distantFuture))
        if let pause { next = max(next, pause.until) }
        // A new one each time might never get its turn while the app has much to tell.
        guard next != alarmDate else { return }
        alarm?.cancel()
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
        let (now, most) = (Date(), max(reader().most, 1))
        let known = shown.compactMap { id in turn(of: id).map { (id: id, date: $0) } }
            .sorted { (open.contains($0.id) ? 0 : 1, $0.date, $0.id) < (open.contains($1.id) ? 0 : 1, $1.date, $1.id) }
        var ids = known.filter { $0.date <= now }.map(\.id)
        // An open one is read by itself, with its comments and moves.
        for id in ids where open.contains(id) && mayRead(id, by: Date()) { await read(id) }
        ids.removeAll(where: open.contains)
        // Room in the last request is for those that soon will be due, so that they come to go together.
        if !ids.isEmpty {
            let soon = known.filter { $0.date > now && $0.date <= now + pace.shown / 2 && !open.contains($0.id) }.map(\.id)
            ids += soon.prefix((most - ids.count % most) % most)
        }
        while !ids.isEmpty {
            let some = ids.prefix(most).filter { mayRead($0, by: Date() + (most > 1 ? pace.shown / 2 : 0)) }
            ids.removeFirst(min(most, ids.count))
            if some.count > 1 { await read(together: some) } else if let id = some.first { await read(id) }
        }
    }

    /// Things may be otherwise since the one before was asked about.
    private func mayRead(_ id: String, by date: Date) -> Bool {
        guard shown.contains(id), let due = turn(of: id), due <= date else { return false }
        return pause.map { $0.until <= Date() } ?? true
    }

    private func read(together ids: [String]) async {
        let (began, before) = (Date(), entries)
        for id in ids {
            entries[id, default: Entry()].asked = began
            entries[id]?.isWanted = false
            entries[id]?.isByUser = false
            entries[id]?.isComplete = false
            entries[id]?.sentComments = nil
        }
        let answers: [String: Result<TicketAnswer, any Error>]
        do { answers = try await reader().tickets(ids) } catch {
            // Nobody has said anything of them.
            for id in ids {
                entries[id]?.asked = before[id]?.asked
                entries[id]?.isWanted = true
                entries[id]?.isByUser = before[id]?.isByUser ?? false
            }
            return
        }
        var readings: [TicketReading] = []
        var trouble: TicketStanding?
        for id in ids {
            guard let answer = answers[id] else { continue }
            var reading = TicketReading(id: id, asked: began)
            switch answer {
            case .success(let answer):
                reading.answer = answer
                entries[id]?.isSignedOut = answer.standing?.state == .signedOut
                if let standing = answer.standing, standing.state == .unreachable {
                    trouble = trouble ?? standing
                    entries[id]?.asked = nil
                }
            case .failure(let error): reading.answer.standing = Self.standing(error)
            }
            readings.append(reading)
        }
        // Once for them all, as it was one request.
        note(trouble)
        guard let content = try? JSON(encoding: TicketUpdate(tickets: readings)) else { return }
        send(PluginUpdate(role: "tickets", content: content))
    }

    private func read(_ id: String) async {
        let (began, reader, isOpen, before) = (Date(), reader(), open.contains(id), entries[id])
        entries[id, default: Entry()].asked = began
        entries[id]?.isWanted = false
        entries[id]?.isByUser = false
        entries[id]?.isComplete = isOpen
        var reading = TicketReading(id: id, asked: began)
        var isReached = true
        do {
            reading.answer = try await reader.ticket(id)
            isReached = note(reading.answer.standing)
            entries[id]?.isSignedOut = reading.answer.standing?.state == .signedOut
        } catch is CancellationError {
            // Nobody has said anything of the ticket.
            entries[id]?.asked = before?.asked
            entries[id]?.isWanted = true
            entries[id]?.isByUser = before?.isByUser ?? false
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
