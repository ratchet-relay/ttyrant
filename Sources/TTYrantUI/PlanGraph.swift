import DatabaseDriver
import Foundation

/// A plan laid out as a graph: rows flow from the steps that read tables, on
/// the left, to the step that gives the result, on the right.
struct PlanGraph {
    struct Node {
        let id: Int
        let step: QueryPlan.Step
        /// The step that takes this one's rows, and those this one takes from.
        let parent: Int?
        fileprivate(set) var children: [Int] = []
        let depth: Int
        /// What the step costs by itself, and with all the steps inside it,
        /// as a part of the whole plan, 0 to 1. Nil where the server gives no cost.
        fileprivate(set) var share: Double?
        fileprivate(set) var branchShare: Double?
        /// How many steps are inside it, at any depth.
        fileprivate(set) var stepsInside = 0
        fileprivate(set) var advice: PlanAdvice?
    }

    struct Metrics: Equatable {
        var node = CGSize(width: 200, height: 64)
        var columnGap: CGFloat = 56
        var rowGap: CGFloat = 14
        var margin: CGFloat = 32
    }

    /// Each before the steps inside it.
    private(set) var nodes: [Node] = []
    private(set) var folded: Set<Int> = []
    /// Where each node that shows is.
    private(set) var frames: [Int: CGRect] = [:]
    private(set) var size = CGSize.zero
    var metrics = Metrics() { didSet { if metrics != oldValue { place() } } }
    private var mostRows = 0.0

    /// `advice` is by the places of the steps, each before those inside it.
    init(_ plan: QueryPlan = QueryPlan(steps: []), advice: [Int: PlanAdvice] = [:]) {
        for step in plan.steps { add(step, parent: nil, depth: 0) }
        for id in nodes.indices { nodes[id].advice = advice[id] }
        var costs = nodes.map(\.step.ownCost)
        let whole = costs.reduce(0) { $0 + ($1 ?? 0) }
        func share(_ cost: Double?) -> Double? { cost.map { whole > 0 ? min(max($0 / whole, 0), 1) : 0 } }
        for id in nodes.indices { nodes[id].share = share(costs[id]) }
        // From the last, so that a step's own are done before it is added to its parent.
        for id in nodes.indices.reversed() {
            nodes[id].branchShare = share(costs[id])
            guard let parent = nodes[id].parent else { continue }
            nodes[parent].stepsInside += nodes[id].stepsInside + 1
            if let cost = costs[id] { costs[parent] = (costs[parent] ?? 0) + cost }
        }
        mostRows = nodes.compactMap(\.step.totalRows).max() ?? 0
        place()
    }

    /// Advice that came after the plan.
    mutating func add(_ advice: [Int: PlanAdvice]) {
        for (id, advice) in advice where nodes.indices.contains(id) { nodes[id].advice = advice }
    }

    private mutating func add(_ step: QueryPlan.Step, parent: Int?, depth: Int) {
        let id = nodes.count
        nodes.append(Node(id: id, step: step, parent: parent, depth: depth))
        if let parent { nodes[parent].children.append(id) }
        for inner in step.steps { add(inner, parent: id, depth: depth + 1) }
    }

    /// What a node says it costs: a folded one speaks for all inside it.
    func shownShare(_ id: Int) -> Double? { folded.contains(id) ? nodes[id].branchShare : nodes[id].share }

    /// The steps that cost the most by themselves, the most first. Not those
    /// that hardly count.
    func costliest(_ count: Int = 3) -> [Int] {
        let steps = nodes.filter { ($0.share ?? 0) >= 0.05 }
        return steps.sorted { ($0.share ?? 0, $1.id) > ($1.share ?? 0, $0.id) }.prefix(count).map(\.id)
    }

    // MARK: Folding

    mutating func toggle(_ id: Int) {
        guard !nodes[id].children.isEmpty else { return }
        if folded.remove(id) == nil { folded.insert(id) }
        place()
    }

    /// Unfolds what hides a node.
    mutating func reveal(_ id: Int) {
        guard frames[id] == nil else { return }
        var parent = nodes[id].parent
        while let hider = parent {
            folded.remove(hider)
            parent = nodes[hider].parent
        }
        place()
    }

    /// The node itself where it shows, or the folded one it is in.
    func shown(_ id: Int) -> Int {
        var shown = id
        while frames[shown] == nil, let parent = nodes[shown].parent { shown = parent }
        return shown
    }

    // MARK: Layout

    private func open(_ id: Int) -> [Int] { folded.contains(id) ? [] : nodes[id].children }

    /// The steps that read tables go one under another, and each other step
    /// goes in the middle of those it takes its rows from.
    private mutating func place() {
        frames = [:]
        var visible: [Int] = []
        // A step comes before those inside it, so its parent is known to show.
        var shows = Array(repeating: false, count: nodes.count)
        for node in nodes {
            shows[node.id] = node.parent.map { shows[$0] && !folded.contains($0) } ?? true
            if shows[node.id] { visible.append(node.id) }
        }
        let deepest = visible.map { nodes[$0].depth }.max() ?? 0
        var middles: [Int: CGFloat] = [:]
        var nextRow = metrics.margin + metrics.node.height / 2
        for id in visible where open(id).isEmpty {
            middles[id] = nextRow
            nextRow += metrics.node.height + metrics.rowGap
        }
        for id in visible.reversed() {
            let inner = open(id).compactMap { middles[$0] }
            if let first = inner.first, let last = inner.last { middles[id] = ((first + last) / 2).rounded() }
            let x = metrics.margin + CGFloat(deepest - nodes[id].depth) * (metrics.node.width + metrics.columnGap)
            frames[id] = CGRect(
                origin: CGPoint(x: x, y: middles[id, default: 0] - metrics.node.height / 2), size: metrics.node)
        }
        size = frames.isEmpty ? .zero : CGSize(
            width: metrics.margin * 2 + CGFloat(deepest + 1) * metrics.node.width + CGFloat(deepest) * metrics.columnGap,
            height: nextRow - metrics.node.height / 2 - metrics.rowGap + metrics.margin)
    }

    /// How thick the line that a step's rows leave by is. By the logarithm:
    /// one step can give ten rows and the next a million.
    func lineWidth(from id: Int) -> CGFloat {
        guard let rows = nodes[id].step.totalRows, rows > 0, mostRows > 0 else { return 1 }
        return 1 + 7 * CGFloat(log1p(rows) / log1p(mostRows))
    }

    func node(at point: CGPoint) -> Int? { frames.first { $0.value.contains(point) }?.key }

    // MARK: Moving

    enum Direction { case left, right, up, down }

    /// The node an arrow key goes to, or nil where there is none that way.
    func neighbor(of id: Int, _ direction: Direction) -> Int? {
        switch direction {
        case .right: return nodes[id].parent
        case .left: return open(id).first
        case .up, .down:
            guard let from = frames[id] else { return nil }
            // In the same column.
            let others = frames.filter { direction == .up ? $0.value.minY < from.minY : $0.value.minY > from.minY }
                .filter { $0.value.minX == from.minX }
            return others.min { abs($0.value.minY - from.minY) < abs($1.value.minY - from.minY) }?.key
        }
    }
}
