import Foundation
import os
import PluginKit
import Testing

@Suite(.timeLimit(.minutes(1))) struct RequestCounterTests {
    private let now = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_000_000))
    private let start = Date(timeIntervalSince1970: 1_000_000)
    private func counter() -> RequestCounter { RequestCounter(gathering: 0.01) { [now] in now.withLock { $0 } } }
    private func pass(_ seconds: TimeInterval) { now.withLock { $0 += seconds } }

    @Test func whatIsAnHourOldCountsOnlyInTheTotal() {
        let counter = counter()
        counter.count("Tickets", account: "A")
        pass(1800)
        for _ in 0..<2 { counter.count("Branches", account: "B") }
        counter.count("Tickets", account: "A")
        var usage = counter.usage
        #expect(usage.started == 1_000_000 && usage.sinceStart == 4 && usage.lastHour == 4)
        #expect(usage.purposes == [.init(name: "Branches", count: 2), .init(name: "Tickets", count: 2)])
        #expect(usage.accounts == [.init(name: "A", lastHour: 2), .init(name: "B", lastHour: 2)])
        pass(1800)
        usage = counter.usage
        #expect(usage.sinceStart == 4 && usage.lastHour == 3)
        pass(1800)
        usage = counter.usage
        #expect(usage.sinceStart == 4 && usage.lastHour == 0 && usage.purposes.isEmpty && usage.accounts.isEmpty)
    }

    @Test func aQuotaIsForgottenOnceItStartsOver() {
        let counter = counter()
        let quota = PluginUsage.Quota(limit: 5000, remaining: 4000, resets: start + 60, unit: "points")
        counter.note(quota, of: "A")
        #expect(counter.usage.accounts == [.init(name: "A", lastHour: 0, quota: quota)])
        pass(60)
        #expect(counter.usage.accounts.isEmpty)
    }

    @Test func atTheLimitItWaitsUntilThereIsRoom() {
        let counter = counter()
        for _ in 0..<3 {
            counter.count("Tickets")
            pass(10)
        }
        #expect(counter.pause == nil)
        counter.set(limit: 4)
        #expect(counter.pause == nil)
        counter.set(limit: 3)
        #expect(counter.pause == start + 3600)
        #expect(counter.usage.pausedUntil == 1_003_600)
        // What the user asks for is over it: two have to go before there is room.
        counter.count("Tickets")
        #expect(counter.pause == start + 3610)
        counter.set(limit: 1)
        #expect(counter.pause == start + 3630)
        now.withLock { $0 = start + 3630 }
        #expect(counter.pause == nil)
    }

    @Test func theAppIsToldOfChangesTogether() async throws {
        let told = OSAllocatedUnfairLock(initialState: [PluginUsage]())
        let counter = RequestCounter(gathering: 0.2)
        counter.report { usage in told.withLock { $0.append(usage) } }
        for _ in 0..<50 { counter.count("Tickets") }
        #expect(await eventually { told.withLock { $0.last?.sinceStart } == 50 })
        // More only when the machine stood still meanwhile.
        #expect(told.withLock { $0.count } < 10)
        counter.count("Tickets")
        #expect(await eventually { told.withLock { $0.last?.sinceStart } == 51 })
    }
}
