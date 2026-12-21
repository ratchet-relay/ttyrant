import Foundation
import Testing
@testable import TTYrantKit

@Suite struct BroadcastTests {
    @Test func everyPaneIsATargetUntilLeftOutAndANewOneJoins() {
        let (a, b, c) = (PaneID(), PaneID(), PaneID())
        var broadcast = Broadcast()
        #expect(broadcast.targets(in: [a, b]) == [a, b])
        broadcast.toggle(b)
        #expect(broadcast.targets(in: [a, b, c]) == [a, c])
        broadcast.toggle(b)
        #expect(broadcast.isTarget(b))
    }

    @Test func aClosedPaneIsForgotten() {
        let (a, b) = (PaneID(), PaneID())
        var broadcast = Broadcast()
        broadcast.toggle(a)
        broadcast.toggle(b)
        broadcast.keep(only: [b])
        #expect(broadcast.excluded == [b])
    }

    @Test func historyWalksBackAndForthAndGivesTheDraftBack() {
        var history = LineHistory()
        #expect(history.older(than: "x") == nil)
        #expect(history.newer() == nil)
        history.add("uptime")
        history.add("df -h")
        #expect(history.older(than: "who") == "df -h")
        #expect(history.older(than: "ignored") == "uptime")
        #expect(history.older(than: "ignored") == nil)
        #expect(history.newer() == "df -h")
        #expect(history.newer() == "who")
        #expect(history.newer() == nil)
    }

    @Test func historySkipsBlanksAndRepeatsAndKeepsTheLastHundred() {
        var history = LineHistory()
        history.add("  ")
        history.add("ls")
        history.add("ls")
        #expect(history.lines == ["ls"])
        for index in 0..<150 { history.add("echo \(index)") }
        #expect(history.lines.count == LineHistory.limit)
        #expect(history.lines.last == "echo 149")
    }
}
