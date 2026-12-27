import Foundation

/// Holds what a command prints first, for a moment, and passes it on in one
/// piece.
///
/// `clear; ls` sends a newline, an erased screen, the listing and the prompt
/// some milliseconds apart. Each drawn as it came, the cursor jumped and the
/// screen blinked. So from the time the shell takes a line, its output waits
/// until the shell is back at its prompt, or for `limit`.
///
/// Only the shell taking a line starts a hold: what is typed at the prompt,
/// and what a program already running draws, goes straight through.
public final class OutputHold: Sendable {
    /// Two or three frames: enough for a quick command and its prompt, too
    /// short to notice in front of a slow one.
    public static let limit = DispatchTimeInterval.milliseconds(24)
    /// A flood gains nothing from waiting.
    static let maximumBytes = 256 * 1024

    /// The shell takes a line: it turns bracketed paste off before the
    /// newline shows, and our integration marks the start of the command
    /// (the only sign from the bash that comes with macOS).
    ///
    /// Looked for in each piece of output on its own. A mark cut in two by a
    /// read is missed, which costs a blink or a wait of `limit`, no output.
    private static let starts = ["\u{1b}[?2004l", "\u{1b}]133;C"].map { Data($0.utf8) }
    /// The shell reads the next line: its prompt is complete.
    private static let end = Data("\u{1b}[?2004h".utf8)

    private struct State {
        var held = Data()
        var isHolding = false
        /// Tells a hold from the one before it, whose time may still run out.
        var number = 0
    }

    private let lock = NSLock()
    private nonisolated(unsafe) var state = State()
    private let queue: DispatchQueue
    private let limit: DispatchTimeInterval
    private let pass: @Sendable (ArraySlice<UInt8>) -> Void

    /// `pass` is called on `queue`, the serial queue `feed` is called on, in
    /// the order of the output.
    public init(
        queue: DispatchQueue, limit: DispatchTimeInterval = OutputHold.limit,
        pass: @escaping @Sendable (ArraySlice<UInt8>) -> Void
    ) {
        self.queue = queue
        self.limit = limit
        self.pass = pass
    }

    public func feed(_ bytes: ArraySlice<UInt8>) {
        let data = Data(bytes)
        let start = Self.starts.compactMap { data.range(of: $0, options: .backwards)?.lowerBound }.max()
        let end = data.range(of: Self.end, options: .backwards)?.lowerBound
        // Both in one piece: the later one says where the shell is now.
        let begins = start.map { $0 > (end ?? -1) } ?? false
        let ends = end != nil && !begins

        lock.withLock {
            guard state.isHolding || begins else { return pass(bytes) }
            if !state.isHolding {
                state.isHolding = true
                state.number += 1
                scheduleRelease(of: state.number)
            }
            state.held.append(data)
            if ends || state.held.count > Self.maximumBytes { release() }
        }
    }

    private func scheduleRelease(of number: Int) {
        // What `pass` holds, a view say, must not be freed on `queue`: the
        // reference goes back on the main thread.
        let kept = Unmanaged.passRetained(self)
        queue.asyncAfter(deadline: .now() + limit) {
            kept.takeUnretainedValue().timeIsUp(for: number)
            DispatchQueue.main.async { kept.release() }
        }
    }

    private func timeIsUp(for number: Int) {
        lock.withLock {
            if state.isHolding, state.number == number { release() }
        }
    }

    /// Called with the lock held, so that output keeps its order.
    private func release() {
        let held = [UInt8](state.held)
        state.held = Data()
        state.isHolding = false
        pass(held[...])
    }
}
