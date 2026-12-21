import Foundation
import Testing

@testable import TTYrantKit

@Suite struct CommandStatusTests {
    private let start = Date(timeIntervalSinceReferenceDate: 1000)

    private func at(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }

    @Test func aFinishedCommandKeepsHowLongItTook() {
        var status = CommandStatus()
        status.commandStarted(at: start)
        status.commandFinished(exitCode: 0, at: at(12))
        #expect(status.phase == .finished(exitCode: 0, took: 12))
        #expect(status.outcome == .succeeded)
    }

    @Test func aFinishWithNoStartIsIgnored() {
        var status = CommandStatus()
        status.commandFinished(exitCode: 1, at: start)
        #expect(status.phase == .idle)
        #expect(status.outcome == nil)
    }

    @Test func controlCIsNotAFailure() {
        #expect(CommandStatus.failed(1))
        #expect(CommandStatus.failed(127))
        #expect(!CommandStatus.failed(0))
        #expect(!CommandStatus.failed(130))
        #expect(!CommandStatus.failed(nil))
    }

    @Test func aRunningCommandShowsAfterASecond() {
        var status = CommandStatus()
        status.commandStarted(at: start)
        #expect(status.summary(now: at(0.5), program: "make") == nil)
        #expect(status.summary(now: at(72), program: "make") == .init(kind: .running, text: "make · 1m 12s"))
        #expect(status.summary(now: at(3), program: nil) == .init(kind: .running, text: "3s"))
    }

    /// Claude's `/clear` begins a conversation without a new command: its
    /// time counts from there, and the item does not hide again while it is new.
    @Test func aRunningCommandCanCountFromAnotherStart() {
        var status = CommandStatus()
        status.commandStarted(at: start)
        #expect(status.summary(now: at(600), program: "claude", runningSince: at(598))
            == .init(kind: .running, text: "claude · 2s"))
        #expect(status.summary(now: at(600), program: "claude", runningSince: at(600))
            == .init(kind: .running, text: "claude · 0s"))
        #expect(status.summary(now: at(0.5), program: "claude", runningSince: start) == nil)

        status.commandFinished(exitCode: 0, at: at(700))
        #expect(status.summary(now: at(701), program: nil, runningSince: at(650))
            == .init(kind: .succeeded, text: "Done in 11m 40s"))
    }

    @Test func aFailureShowsItsExitStatus() {
        var status = CommandStatus()
        status.commandStarted(at: start)
        status.commandFinished(exitCode: 2, at: at(0.2))
        #expect(status.outcome == .failed)
        #expect(status.summary(now: at(5), program: nil) == .init(kind: .failed, text: "Exit 2"))
    }

    @Test func onlyALongSuccessSaysSo() {
        var status = CommandStatus()
        status.commandStarted(at: start)
        status.commandFinished(exitCode: 0, at: at(4))
        #expect(status.summary(now: at(5), program: nil) == nil)

        status.commandStarted(at: start)
        status.commandFinished(exitCode: 0, at: at(3725))
        #expect(status.summary(now: at(4000), program: nil) == .init(kind: .succeeded, text: "Done in 1h 2m"))
    }

    @Test func aFailureOutranksASuccess() {
        #expect([CommandOutcome.succeeded, .failed].max() == .failed)
    }
}
