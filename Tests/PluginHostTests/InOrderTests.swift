import Foundation
import os
import Testing
@testable import PluginHost

@Suite(.endsWhenStuck) struct InOrderTests {
    @Test func workIsDoneOneAtATimeInTheOrderItWasAdded() async {
        let order = InOrder<String>()
        let done = OSAllocatedUnfairLock(initialState: [Int]())
        let underWay = OSAllocatedUnfairLock(initialState: 0)
        let overlaps = OSAllocatedUnfairLock(initialState: 0)
        for number in 0..<200 {
            order.add("a") {
                if underWay.withLock({ $0 += 1; return $0 }) > 1 { overlaps.withLock { $0 += 1 } }
                // The earlier ones take longer, so that they would end last.
                try? await Task.sleep(for: .microseconds(number < 5 ? 20_000 : 50))
                done.withLock { $0.append(number) }
                underWay.withLock { $0 -= 1 }
            }
        }
        await order.settle("a")
        #expect(done.withLock { $0 } == Array(0..<200))
        #expect(overlaps.withLock { $0 } == 0)
    }

    @Test func oneKeyDoesNotWaitForAnother() async {
        let order = InOrder<String>()
        let isHeld = OSAllocatedUnfairLock(initialState: true)
        let done = OSAllocatedUnfairLock(initialState: [String]())
        order.add("slow") {
            while isHeld.withLock({ $0 }) { try? await Task.sleep(for: .milliseconds(5)) }
            done.withLock { $0.append("slow") }
        }
        order.add("quick") { done.withLock { $0.append("quick") } }
        await order.settle("quick")
        #expect(done.withLock { $0 } == ["quick"])
        isHeld.withLock { $0 = false }
        await order.settle("slow")
        #expect(done.withLock { $0 } == ["quick", "slow"])
        // Nothing is under way: this returns.
        await order.settle("slow")
    }

    @Test func whatIsAddedWhileSettlingIsNotWaitedFor() async {
        let order = InOrder<String>()
        let isHeld = OSAllocatedUnfairLock(initialState: true)
        order.add("a") {}
        await order.settle("a")
        order.add("a") { while isHeld.withLock({ $0 }) { try? await Task.sleep(for: .milliseconds(5)) } }
        isHeld.withLock { $0 = false }
        await order.settle("a")
    }
}
