import Foundation
import Testing
@testable import TTYrantUI

@MainActor
@Suite struct ScrollToFoundTests {
    /// Runs it on a panel that moves at the `working`th scroll, or never.
    private func scrolls(untilWorking working: Int?) async -> Int {
        var place: CGFloat = 0
        var scrolls = 0
        await ScrollToFound.run(tries: 5, wait: .milliseconds(1), place: { place }) {
            scrolls += 1
            if scrolls == working { place = -300 }
        }
        return scrolls
    }

    @Test func aScrollThatWorksIsNotRepeated() async {
        #expect(await scrolls(untilWorking: 1) == 1)
    }

    @Test func aLostScrollIsTriedAgain() async {
        #expect(await scrolls(untilWorking: 3) == 3)
    }

    @Test func itGivesUpWhenNothingMoves() async {
        #expect(await scrolls(untilWorking: nil) == 5)
    }

    @Test func itStopsWhenItIsCanceled() async {
        var scrolls = 0
        let task = Task { await ScrollToFound.run(wait: .seconds(60), place: { 0 }) { scrolls += 1 } }
        task.cancel()
        await task.value
        #expect(scrolls == 0)
    }
}
