import Foundation
import GitHubAPI

/// Keeps up with the pull requests the app shows or tells of, and is the only
/// one to ask GitHub about them: when told that something may have happened,
/// and by itself as often as each one's state calls for. All that are due go
/// in one query, one query at a time.
public actor PullRequestMonitor {
    /// What GitHub last said of a place.
    public struct Answer: Equatable, Sendable {
        /// As last known, also while there is an `error`. Nil when there is none.
        public var pull: PullRequest?
        /// Why GitHub did not say when it was last asked.
        public var error: GitHubError?
        /// When GitHub was last asked.
        public var asked: Date
        /// When it was asked and did say; nil when it never has.
        public var checked: Date?

        public init(pull: PullRequest? = nil, error: GitHubError? = nil, asked: Date, checked: Date? = nil) {
            self.pull = pull
            self.error = error
            self.asked = asked
            self.checked = checked
        }
    }

    /// How long to wait between two looks, in seconds.
    public struct Pace: Sendable {
        /// Its checks run, or it is in the merge queue.
        public var active: TimeInterval = 10
        public var settled: TimeInterval = 30
        /// Settled, with the app in the background and nobody waiting for it.
        public var background: TimeInterval = 180
        /// A branch whose pull request is known, and what only the user can
        /// put right: no sign-in, or an organization's refusal.
        public var rare: TimeInterval = 300
        /// The first wait after trouble; each one after it is twice as long, up to `rare`.
        public var retry: TimeInterval = 10
        /// What is asked for within this time goes in one query.
        public var gathering: TimeInterval = 0.1
        /// When to look again after a push, as GitHub takes a moment to list the new checks.
        public var afterPush: [TimeInterval] = [3, 10, 25]

        public init() {}
    }

    private enum Input: Sendable {
        case track(Set<PullRequestPlace>, awaited: Set<PullRequestPlace>)
        case refresh(Set<PullRequestPlace>?, since: Date, pushed: Bool)
        case front(Bool)
        case forgetLimits
    }

    private struct Entry {
        var answer: Answer?
        /// To be asked about now, whatever its state.
        var isWanted = true
        var looks: [Date] = []
        /// How often in a row GitHub did not say.
        var failures = 0
    }

    /// GitHub gives up on a query that takes it too long.
    private static let most = 20

    private let client: GitHubClient
    private let pace: Pace
    private let tell: @MainActor @Sendable ([PullRequestPlace: Answer]) -> Void
    private nonisolated let inputs: AsyncStream<Input>.Continuation

    private var entries: [PullRequestPlace: Entry] = [:]
    private var awaited: Set<PullRequestPlace> = []
    private var isInFront = true
    private var isAsking = false
    private var lastAsked = Date.distantPast
    /// How many go in one query: fewer after one that failed.
    private var size = most
    private var alarm: Task<Void, Never>?
    private var alarmDate: Date?

    /// `tell` is given each answer as it comes, also one like the last.
    public init(
        client: GitHubClient, pace: Pace = Pace(), tell: @escaping @MainActor @Sendable ([PullRequestPlace: Answer]) -> Void
    ) {
        self.client = client
        self.pace = pace
        self.tell = tell
        // A stream, as calls from the main thread must be taken in their order.
        let (stream, inputs) = AsyncStream.makeStream(of: Input.self)
        self.inputs = inputs
        Task { [weak self] in
            for await input in stream { await self?.take(input) }
        }
    }

    deinit {
        inputs.finish()
        alarm?.cancel()
    }

    /// Keeps up with these from now on, and with no others. One that is new is
    /// asked about at once. `awaited` are those somebody waits for news of.
    public nonisolated func track(_ places: Set<PullRequestPlace>, awaited: Set<PullRequestPlace> = []) {
        inputs.yield(.track(places, awaited: awaited))
    }

    /// Something may have happened to these at `date`: asks about them, unless
    /// that was done since. Nil is all that have not ended. After a push it looks a few
    /// more times.
    public nonisolated func refresh(_ places: Set<PullRequestPlace>? = nil, since date: Date = Date(), pushed: Bool = false) {
        inputs.yield(.refresh(places, since: date, pushed: pushed))
    }

    /// Whether the app is in front, where what it shows is looked at.
    public nonisolated func isInFront(_ isInFront: Bool) { inputs.yield(.front(isInFront)) }

    /// The user may be another now, whose limits are their own.
    public nonisolated func forgetLimits() { inputs.yield(.forgetLimits) }

    private func take(_ input: Input) {
        switch input {
        case .track(let places, let awaited):
            self.awaited = awaited
            entries = entries.filter { places.contains($0.key) }
            for place in places where entries[place] == nil { entries[place] = Entry() }
        case .refresh(let places, let date, let pushed):
            for place in places ?? Set(entries.filter { due($0.key, $0.value) != nil }.keys) {
                guard var entry = entries[place] else { continue }
                if entry.answer.map({ $0.asked < date }) ?? true { entry.isWanted = true }
                if pushed { entry.looks = pace.afterPush.map { date + $0 } }
                entries[place] = entry
            }
        case .front(let isInFront):
            self.isInFront = isInFront
        case .forgetLimits:
            client.budget?.forget()
        }
        schedule()
    }

    // MARK: When

    /// The time to the next look a place's state calls for; nil for never.
    private func interval(_ place: PullRequestPlace, _ entry: Entry) -> TimeInterval? {
        guard let answer = entry.answer else { return 0 }
        switch answer.error {
        case nil: break
        case .signedOut, .refused: return pace.rare
        default: return min(pace.retry * pow(2, Double(max(entry.failures - 1, 0))), pace.rare)
        }
        let quiet = isInFront || awaited.contains(place) ? pace.settled : pace.background
        if case .branch = place { return answer.pull == nil ? quiet : pace.rare }
        guard let pull = answer.pull else { return pace.rare }
        guard pull.state == .open else { return nil }
        return pull.checks == .running || pull.queue != nil ? pace.active : quiet
    }

    /// When a place is to be asked about next, and whether that is on request.
    private func due(_ place: PullRequestPlace, _ entry: Entry) -> (date: Date, isWanted: Bool)? {
        if entry.isWanted { return (.distantPast, true) }
        let own = interval(place, entry).map { (entry.answer?.asked ?? .distantPast) + $0 }
        if let look = entry.looks.first, own.map({ look < $0 }) ?? true { return (look, true) }
        return own.map { ($0, false) }
    }

    private func schedule() {
        let planned = alarmDate
        alarm?.cancel()
        alarm = nil
        alarmDate = nil
        guard !isAsking else { return }
        let now = Date()
        var next: Date?
        for (place, entry) in entries {
            guard let due = due(place, entry) else { continue }
            // What nobody waits for makes the points last.
            let date = due.isWanted ? due.date : max(due.date, lastAsked + (client.budget?.spacing(at: now) ?? 0))
            next = next.map { min($0, date) } ?? date
        }
        guard var next else { return }
        // More that is asked for does not put off what was planned.
        next = max(next, min(now + pace.gathering, planned ?? .distantFuture))
        if let pause = client.budget?.pause(at: now) { next = max(next, pause) }
        alarmDate = next
        alarm = Task { [weak self] in
            try? await Task.sleep(for: .seconds(next.timeIntervalSince(now)))
            guard !Task.isCancelled else { return }
            await self?.ask()
        }
    }

    // MARK: Asking

    /// Those due, and those that soon will be, so that they come to go together.
    private func batch(at now: Date) -> [PullRequestPlace] {
        let due = entries.compactMap { place, entry -> (place: PullRequestPlace, date: Date)? in
            guard let due = self.due(place, entry) else { return nil }
            let slack = due.isWanted ? 0 : (interval(place, entry) ?? 0) / 2
            return due.date <= now + slack ? (place, due.date) : nil
        }
        return due.sorted { $0.date < $1.date }.prefix(size).map(\.place)
    }

    private func ask() async {
        guard !isAsking else { return }
        let now = Date()
        // GitHub may have said to stop since this was planned.
        guard client.budget?.pause(at: now) == nil else { return schedule() }
        let places = batch(at: now)
        guard !places.isEmpty else { return schedule() }
        isAsking = true
        // This runs in the alarm's task: canceled by what comes meanwhile, the question would be too.
        alarm = nil
        alarmDate = nil
        lastAsked = now
        for place in places {
            // A request that comes while GitHub is answering is for another look.
            entries[place]?.isWanted = false
            entries[place]?.looks.removeAll { $0 <= now }
        }
        var outcomes: [PullRequestPlace: PullRequestLookup.Outcome] = [:]
        do {
            outcomes = try await PullRequestLookup(client: client).look(at: places)
            size = min(size * 2, Self.most)
        } catch {
            let error = error as? GitHubError ?? .unreachable
            for place in places { outcomes[place] = .failure(error) }
            // It may have been too much at once.
            if error != .limited, error != .signedOut { size = max(size / 2, 1) }
        }
        var answers: [PullRequestPlace: Answer] = [:]
        for (place, outcome) in outcomes {
            guard var entry = entries[place] else { continue }
            var answer = entry.answer ?? Answer(asked: now)
            answer.asked = now
            switch outcome {
            case .success(let pull):
                answer.pull = pull
                answer.error = nil
                answer.checked = now
                entry.failures = 0
            case .failure(let error):
                answer.error = error
                entry.failures += 1
            }
            entry.answer = answer
            entries[place] = entry
            answers[place] = answer
        }
        await tell(answers)
        isAsking = false
        schedule()
    }
}
