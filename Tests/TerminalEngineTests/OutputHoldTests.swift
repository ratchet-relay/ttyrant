import Foundation
import Testing
@testable import TerminalEngine

@Suite struct OutputHoldTests {
    /// What was passed on, piece by piece.
    private final class Pieces: @unchecked Sendable {
        private let lock = NSLock()
        private var pieces: [String] = []
        func append(_ bytes: ArraySlice<UInt8>) { lock.withLock { pieces.append(String(decoding: bytes, as: UTF8.self)) } }
        var all: [String] { lock.withLock { pieces } }
    }

    private static let takesLine = "\u{1b}[?2004l\r\r\n"
    private static let atPrompt = "% \u{1b}[?2004h"

    private let pieces = Pieces()
    private let queue = DispatchQueue(label: "output-hold-test")

    /// A hold that only the shell's prompt or a flood ends, unless `limit` says otherwise.
    private func hold(limit: DispatchTimeInterval = .seconds(3600)) -> OutputHold {
        OutputHold(queue: queue, limit: limit) { [pieces] in pieces.append($0) }
    }

    private func feed(_ texts: [String], to hold: OutputHold) {
        queue.sync { for text in texts { hold.feed(Array(text.utf8)[...]) } }
    }

    @Test func aQuickCommandAndItsPromptComeInOnePiece() {
        let output = [Self.takesLine, "\u{1b}[3J\u{1b}[H\u{1b}[2J", "total 184\r\n", Self.atPrompt]
        feed(output, to: hold())
        #expect(pieces.all == [output.joined()])
    }

    @Test func whatIsTypedAtThePromptIsNotHeld() {
        let hold = hold()
        feed([Self.takesLine, Self.atPrompt, "l", "s"], to: hold)
        #expect(pieces.all == [Self.takesLine + Self.atPrompt, "l", "s"])
    }

    /// A full-screen program, or `watch`, erases the screen all the time.
    @Test func aProgramThatErasesTheScreenIsNotHeld() {
        let output = ["\u{1b}[H\u{1b}[2J", "one", "\u{1b}[H\u{1b}[2J", "two"]
        feed(output, to: hold())
        #expect(pieces.all == output)
    }

    /// The bash that comes with macOS says nothing of bracketed paste.
    @Test func theIntegrationsMarkStartsAHoldToo() {
        feed(["\r\n", "\u{1b}]133;C\u{07}", "output"], to: hold())
        #expect(pieces.all == ["\r\n"])
    }

    @Test func aSlowCommandsFirstOutputIsPassedOnWhenTheTimeIsUp() async throws {
        let hold = hold(limit: .milliseconds(20))
        feed([Self.takesLine, "first"], to: hold)
        #expect(pieces.all.isEmpty)
        for _ in 0..<500 where pieces.all.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(pieces.all == [Self.takesLine + "first"])
        // The rest of it is not held again.
        feed(["second"], to: hold)
        #expect(pieces.all == [Self.takesLine + "first", "second"])
    }

    /// The time of a hold that has ended must not cut the next one short.
    @Test func theTimeOfOneHoldDoesNotEndTheNext() {
        let hold = hold(limit: .milliseconds(100))
        queue.sync {
            hold.feed(Array((Self.takesLine).utf8)[...])
            hold.feed(Array((Self.atPrompt).utf8)[...])
            // The first hold's time runs out while the queue is busy here, so
            // its turn comes right after this, well before the second's.
            usleep(110_000)
            hold.feed(Array((Self.takesLine).utf8)[...])
        }
        queue.sync {}
        #expect(pieces.all == [Self.takesLine + Self.atPrompt])
    }

    @Test func theLaterMarkInOnePieceCounts() {
        let hold = hold()
        feed([Self.takesLine + Self.atPrompt], to: hold)
        #expect(pieces.all == [Self.takesLine + Self.atPrompt])
        feed([Self.atPrompt + Self.takesLine], to: hold)
        #expect(pieces.all.count == 1)
    }

    @Test func aFloodIsNotHeld() {
        let flood = String(repeating: "x", count: OutputHold.maximumBytes)
        feed([Self.takesLine, flood, "more"], to: hold())
        #expect(pieces.all == [Self.takesLine + flood, "more"])
    }

    /// What it passes output to can be a view, which only the main thread may free.
    @Test func whatItPassesOutputToIsFreedOnTheMainThread() async {
        final class Target: Sendable {
            let freed: @Sendable (Bool) -> Void
            init(_ freed: @escaping @Sendable (Bool) -> Void) { self.freed = freed }
            func take(_ bytes: ArraySlice<UInt8>) {}
            deinit { freed(Thread.isMainThread) }
        }
        let onMain = await withCheckedContinuation { continuation in
            let target = Target { continuation.resume(returning: $0) }
            let hold = OutputHold(queue: queue, limit: .milliseconds(20)) { target.take($0) }
            queue.sync { hold.feed(Array(Self.takesLine.utf8)[...]) }
        }
        #expect(onMain)
    }
}
