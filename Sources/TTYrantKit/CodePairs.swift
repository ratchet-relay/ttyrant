import Foundation

/// The brackets an editor added to its text: where each pair is, and whether
/// its closing one was stepped over. Places are in UTF-16 units of the text,
/// and follow it through every change it is told of.
public struct CodePairs: Equatable, Sendable {
    public struct Pair: Equatable, Sendable {
        /// Where the opening one is.
        public var open: Int
        /// Where the closing one is.
        public var close: Int
        /// Whether typing the closing one has stepped over it, which it does once.
        public var isPassed: Bool

        public init(open: Int, close: Int, isPassed: Bool = false) {
            self.open = open
            self.close = close
            self.isPassed = isPassed
        }
    }

    public private(set) var pairs: [Pair] = []

    public init() {}

    public var isEmpty: Bool { pairs.isEmpty }

    public mutating func add(_ pair: Pair) {
        guard pair.open >= 0, pair.close > pair.open else { return }
        pairs.append(pair)
    }

    /// Keeps the pairs where they are in the text after `range` of it was
    /// replaced by something `change` units longer, and forgets those that
    /// lost a bracket to it.
    public mutating func move(through range: NSRange, by change: Int) {
        guard !pairs.isEmpty else { return }
        func moved(_ at: Int) -> Int? {
            NSMaxRange(range) <= at ? at + change : range.location > at ? at : nil
        }
        pairs = pairs.compactMap { pair in
            guard let open = moved(pair.open), let close = moved(pair.close) else { return nil }
            return Pair(open: open, close: close, isPassed: pair.isPassed)
        }
    }

    public mutating func forgetAll() { pairs = [] }

    /// Forgets the pair that opens at `open`.
    public mutating func forget(openingAt open: Int) {
        pairs.removeAll { $0.open == open }
    }

    public func pair(openingAt open: Int) -> Pair? {
        pairs.first { $0.open == open }
    }

    /// The pair that closes at `close`. Only one that was not stepped over
    /// yet, unless `passed` are asked for too.
    public func pair(closingAt close: Int, passed: Bool = false) -> Pair? {
        pairs.first { $0.close == close && (passed || !$0.isPassed) }
    }

    /// Typing its closing one has stepped over the pair that closes at `close`.
    public mutating func pass(closingAt close: Int) {
        for index in pairs.indices where pairs[index].close == close { pairs[index].isPassed = true }
    }

    /// The pairs with both brackets in `range`.
    public func pairs(in range: NSRange) -> [Pair] {
        pairs.filter { $0.open >= range.location && $0.close < NSMaxRange(range) }
    }
}
