import os

/// Work that is done one piece at a time for each key, in the order it was
/// added. Adding never waits, and can be done from any thread: what is added
/// counts as under way from then on.
///
/// A plugin's saves of a secret go through this, and so does the app's own
/// removal of it. A save is received on the plugin's queue, applied on the
/// main actor and written on the Keychain's queue, and each of these steps
/// could change the order by itself.
public final class InOrder<Key: Hashable & Sendable>: Sendable {
    private struct Last {
        var number: Int
        var task: Task<Void, Never>
    }

    private struct State {
        var count = 0
        var last: [Key: Last] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    /// Returns at once. The work starts when all that was added for the key before it has ended.
    public func add(_ key: Key, _ work: @escaping @Sendable () async -> Void) {
        state.withLock { state in
            state.count += 1
            let number = state.count
            let before = state.last[key]?.task
            let task = Task { [weak self] in
                await before?.value
                await work()
                self?.state.withLock { if $0.last[key]?.number == number { $0.last[key] = nil } }
            }
            state.last[key] = Last(number: number, task: task)
        }
    }

    /// Waits for what was added for this key so far, not for what is added meanwhile.
    public func settle(_ key: Key) async {
        await state.withLock { $0.last[key]?.task }?.value
    }

    /// Whether work for this key has not ended yet.
    public func isUnderWay(_ key: Key) -> Bool {
        state.withLock { $0.last[key] != nil }
    }
}
