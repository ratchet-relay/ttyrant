import Foundation
import Testing
@testable import TTYrantKit

private struct SeededNumbers: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state ^ (state >> 29)
    }
}

/// The brackets an editor added, through changes to its text.
@Suite struct CodePairsTests {
    @Test func aPairFollowsTheTextAndIsForgottenWithEitherBracket() {
        var pairs = CodePairs()
        pairs.add(.init(open: 4, close: 9))
        // Before it, between its brackets, and after it.
        pairs.move(through: NSRange(location: 0, length: 0), by: 2)
        #expect(pairs.pairs == [.init(open: 6, close: 11)])
        pairs.move(through: NSRange(location: 7, length: 2), by: -2)
        #expect(pairs.pairs == [.init(open: 6, close: 9)])
        pairs.move(through: NSRange(location: 10, length: 3), by: 5)
        #expect(pairs.pairs == [.init(open: 6, close: 9)])
        // Right at a bracket is before it.
        pairs.move(through: NSRange(location: 9, length: 0), by: 1)
        #expect(pairs.pairs == [.init(open: 6, close: 10)])
        #expect(pairs.pair(openingAt: 6)?.close == 10 && pairs.pair(closingAt: 10)?.open == 6 && pairs.pair(openingAt: 10) == nil)
        pairs.pass(closingAt: 10)
        #expect(pairs.pair(closingAt: 10) == nil && pairs.pair(closingAt: 10, passed: true)?.isPassed == true)
        #expect(pairs.pair(openingAt: 6)?.isPassed == true)
        // A change that takes the closing one.
        pairs.move(through: NSRange(location: 10, length: 1), by: 0)
        #expect(pairs.isEmpty)
        pairs.add(.init(open: 1, close: 2))
        pairs.move(through: NSRange(location: 0, length: 2), by: -2)
        #expect(pairs.isEmpty)
    }

    @Test func pairsInsideARangeAreThoseWithBothBracketsInIt() {
        var pairs = CodePairs()
        for (open, close) in [(0, 9), (2, 3), (4, 8), (8, 12)] { pairs.add(.init(open: open, close: close)) }
        #expect(pairs.pairs(in: NSRange(location: 1, length: 8)).map(\.open) == [2, 4])
        pairs.forget(openingAt: 2)
        #expect(pairs.pairs(in: NSRange(location: 1, length: 8)).map(\.open) == [4])
        pairs.forgetAll()
        #expect(pairs.isEmpty)
        // Not a pair.
        pairs.add(.init(open: 3, close: 3))
        #expect(pairs.isEmpty)
    }

    /// Whatever changes, each remembered place still holds its bracket, of
    /// the pair it was. A pair may be forgotten early: one with a bracket in
    /// what a change replaces is, even when the change writes it again.
    @Test(arguments: [1, 2, 3, 4, 5] as [UInt64])
    func afterRandomChangesEveryPlaceStillHoldsItsBracket(_ seed: UInt64) {
        var numbers = SeededNumbers(state: seed)
        var pairs = CodePairs()
        // The text, as the pair each bracket is of: its number to open, the
        // negative to close, and 0 for anything else.
        var text = [Int](repeating: 0, count: 20)
        var (made, most) = (0, 0)
        var undone: [(range: NSRange, old: [Int])] = []
        func change(_ range: NSRange, to new: [Int]) {
            text.replaceSubrange(range.location..<NSMaxRange(range), with: new)
            pairs.move(through: range, by: new.count - range.length)
        }
        for _ in 0..<2000 {
            let start = Int.random(in: 0...text.count, using: &numbers)
            switch Int.random(in: 0..<10, using: &numbers) {
            case 0..<3:
                // A pair around some of the text, as one change.
                let length = Int.random(in: 0...min(6, text.count - start), using: &numbers)
                made += 1
                let range = NSRange(location: start, length: length)
                let inside = pairs.pairs(in: range)
                change(range, to: [made] + text[start..<(start + length)] + [-made])
                for pair in inside { pairs.add(.init(open: pair.open + 1, close: pair.close + 1, isPassed: pair.isPassed)) }
                pairs.add(.init(open: start, close: start + length + 1))
            case 3..<8:
                let range = NSRange(location: start, length: Int.random(in: 0...min(4, text.count - start), using: &numbers))
                let new = [Int](repeating: 0, count: Int.random(in: 0...4, using: &numbers))
                undone.append((NSRange(location: start, length: new.count), Array(text[start..<NSMaxRange(range)])))
                change(range, to: new)
            default:
                // As undo does: what was there comes back, but not as brackets that were added.
                guard let last = undone.popLast(), NSMaxRange(last.range) <= text.count else { continue }
                change(last.range, to: last.old.map { _ in 0 })
                undone = []
            }
            var expected: [Int: (open: Int?, close: Int?)] = [:]
            for (at, pair) in text.enumerated() where pair != 0 {
                if pair > 0 { expected[pair, default: (nil, nil)].open = at } else { expected[-pair, default: (nil, nil)].close = at }
            }
            let whole = expected.values.compactMap { pair in pair.open.flatMap { open in pair.close.map { [open, $0] } } }
            #expect(Set(pairs.pairs.map { [$0.open, $0.close] }).isSubset(of: Set(whole)))
            most = max(most, pairs.pairs.count)
        }
        #expect(made > 100 && most > 2)
    }
}
