import Foundation
import os

/// What GitHub lets a user ask for: so many points an hour, shared with
/// everything else they run. Goes by what GitHub says with each answer.
public final class GitHubBudget: Sendable {
    private struct State {
        var limit: Int?
        var remaining: Int?
        var reset: Date?
        var pausedUntil: Date?
        /// How often in a row GitHub said to stop without saying for how long.
        var refusals = 0
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    /// What GitHub last said is left, and when there are new points.
    public struct Quota: Equatable, Sendable {
        public var limit: Int
        public var remaining: Int
        public var reset: Date
    }

    public init() {}

    public var quota: Quota? {
        state.withLock { state in
            guard let limit = state.limit, let remaining = state.remaining, let reset = state.reset else { return nil }
            return Quota(limit: limit, remaining: remaining, reset: reset)
        }
    }

    /// When GitHub may be asked again; nil when it may be now.
    public func pause(at now: Date = Date()) -> Date? {
        state.withLock { state in state.pausedUntil.flatMap { $0 > now ? $0 : nil } }
    }

    /// The least time to leave between two questions nobody is waiting for, to
    /// have points left until there are new ones. A tenth of them is left to
    /// others for as long as there is more.
    public func spacing(at now: Date = Date()) -> TimeInterval {
        state.withLock { state in
            guard let limit = state.limit, let remaining = state.remaining, let reset = state.reset, reset > now else { return 0 }
            let spare = max(Double(remaining - limit / 10), Double(remaining) / 10, 1)
            return reset.timeIntervalSince(now) / spare
        }
    }

    /// Another user's points, or perhaps another's, count apart.
    public func forget() { state.withLock { $0 = State() } }

    func note(_ response: HTTPURLResponse, isLimited: Bool, at now: Date = Date()) {
        func number(_ name: String) -> Double? { response.value(forHTTPHeaderField: name).flatMap(Double.init) }
        let limit = number("X-RateLimit-Limit"), remaining = number("X-RateLimit-Remaining")
        // Clocks differ, but a reset is never more than an hour away.
        let reset = number("X-RateLimit-Reset").map { min(Date(timeIntervalSince1970: $0), now + 3600) }
        let retry = number("Retry-After")
        state.withLock { state in
            if let limit, let remaining {
                state.limit = Int(limit)
                state.remaining = Int(remaining)
                state.reset = reset
            }
            guard isLimited || remaining == 0 else {
                state.refusals = 0
                return
            }
            if let retry {
                state.pausedUntil = now + retry
            } else if remaining == 0, let reset, reset > now {
                state.pausedUntil = reset
            } else if isLimited {
                // GitHub asks for a minute at least, and longer each time.
                state.pausedUntil = now + min(60 * pow(2, Double(state.refusals)), 900)
                state.refusals += 1
            }
        }
    }
}
