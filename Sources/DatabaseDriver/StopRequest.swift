import os

/// Whether one reading, of several statements, was asked to stop. A stop
/// can come while none of them runs, or before the first.
package final class StopRequest: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: false)

    package init() {}

    package var isMade: Bool { state.withLock { $0 } }

    package func make() { state.withLock { $0 = true } }

    package func check() throws {
        if isMade { throw DatabaseError(kind: .canceled, message: "The query was stopped.") }
    }
}
