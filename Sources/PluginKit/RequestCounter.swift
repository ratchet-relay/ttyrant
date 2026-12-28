import Foundation
import os

/// Counts what a plugin asks of its platform, tells the app of it, and says
/// when the user's own limit is reached.
public final class RequestCounter: Sendable {
    private struct Request {
        var date: Date
        var purpose: String
        var account: String?
    }

    private struct State {
        /// Those of the last hour, the oldest first.
        var recent: [Request] = []
        var total = 0
        var quotas: [String: PluginUsage.Quota] = [:]
        var limit: Int?
        var tell: (@Sendable (PluginUsage) -> Void)?
        var told: PluginUsage?
        /// Tells again, soon after a change or once a request is an hour old.
        var alarm: Task<Void, Never>?
        var alarmDate: Date?

        mutating func forget(before date: Date) {
            recent.removeFirst(recent.prefix { $0.date <= date }.count)
        }
    }

    private static let hour: TimeInterval = 3600
    private let started: Date
    private let clock: @Sendable () -> Date
    /// How long changes are gathered before the app is told.
    private let gathering: TimeInterval
    private let state = OSAllocatedUnfairLock(initialState: State())

    public init(gathering: TimeInterval = 1, clock: @escaping @Sendable () -> Date = { Date() }) {
        self.gathering = gathering
        self.clock = clock
        started = clock()
    }

    deinit { state.withLock { $0.alarm?.cancel() } }

    /// Tells how things stand now, and at each change.
    public func report(to tell: @escaping @Sendable (PluginUsage) -> Void) {
        state.withLock { $0.tell = tell }
        plan(after: gathering)
    }

    /// A request is about to be sent. `account` names the sign-in it goes
    /// with, where the plugin has several.
    public func count(_ purpose: String, account: String? = nil) {
        let now = clock()
        state.withLock { state in
            state.forget(before: now - Self.hour)
            state.recent.append(Request(date: now, purpose: purpose, account: account))
            state.total += 1
        }
        plan(after: gathering)
    }

    /// What the platform last said is left for a sign-in; nil when that no longer holds.
    public func note(_ quota: PluginUsage.Quota?, of account: String) {
        state.withLock { $0.quotas[account] = quota }
        plan(after: gathering)
    }

    /// The most requests the user wants in an hour; nil for as many as it takes.
    public func set(limit: Int?) {
        state.withLock { $0.limit = limit }
        plan(after: gathering)
    }

    /// Until when nothing is to be asked that the user did not ask for; nil
    /// when it may be. What they do ask for is counted, and always goes.
    public var pause: Date? {
        let now = clock()
        return state.withLock { Self.pause($0, at: now) }
    }

    private static func pause(_ state: State, at now: Date) -> Date? {
        let recent = state.recent.drop { $0.date <= now - hour }
        guard let limit = state.limit, recent.count >= limit else { return nil }
        // Once this one is an hour old, there are fewer than the limit.
        return recent.isEmpty ? nil : recent[recent.endIndex - max(limit, 1)].date + hour
    }

    public var usage: PluginUsage {
        let now = clock()
        return state.withLock { state in
            state.forget(before: now - Self.hour)
            let purposes = Dictionary(grouping: state.recent, by: \.purpose).map { PluginUsage.Purpose(name: $0, count: $1.count) }
            let accounts = Dictionary(grouping: state.recent.filter { $0.account != nil }, by: { $0.account ?? "" }).mapValues(\.count)
            let quotas = state.quotas.filter { $0.value.resets > now.timeIntervalSince1970 }
            return PluginUsage(
                started: started, sinceStart: state.total, lastHour: state.recent.count,
                purposes: purposes.sorted { ($1.count, $0.name) < ($0.count, $1.name) },
                accounts: Set(accounts.keys).union(quotas.keys).sorted().map {
                    .init(name: $0, lastHour: accounts[$0] ?? 0, quota: quotas[$0])
                },
                pausedUntil: Self.pause(state, at: now))
        }
    }

    /// Tells the app then, unless it is told before.
    private func plan(after delay: TimeInterval) {
        let date = Date() + delay
        state.withLock { state in
            guard state.tell != nil, state.alarmDate.map({ date < $0 }) ?? true else { return }
            state.alarm?.cancel()
            state.alarmDate = date
            state.alarm = Task { [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled else { return }
                self?.tellNow()
            }
        }
    }

    private func tellNow() {
        let usage = usage
        let (tell, oldest) = state.withLock { state in
            (state.alarm, state.alarmDate) = (nil, nil)
            defer { state.told = usage }
            return (state.told == usage ? nil : state.tell, state.recent.first?.date)
        }
        tell?(usage)
        // They leave the last hour without anything being asked. By the minute will do.
        if let oldest { plan(after: max(oldest.timeIntervalSince(clock()) + Self.hour, 60)) }
    }
}
