import AppKit
import TerminalEngine
import TTYrantKit

/// A terminal pane as the search sees it.
struct SearchableTerminal: Sendable {
    var pane: String
    var title: String
    var workspace: String
    /// Reads its lines, the newest first. Slow, and for any thread.
    var read: @Sendable () -> [TerminalLine]
}

/// The output of every open terminal: the screen and the scrollback, or the
/// screen alone while a full-screen program has it. Read once, when the
/// first query is typed, and held only while the panel is open.
@MainActor
final class OutputSearchSource: SearchSource {
    /// How many matches a pane lists before the rest are asked for.
    nonisolated static let few = 3
    /// The most it finds in one pane, the newest.
    nonisolated static let most = 500

    private struct Match: Sendable {
        var line: TerminalLine
        var range: Range<Int>
    }

    private let terminals: [SearchableTerminal]
    private let reveal: @MainActor (String, TerminalLine, Range<Int>) -> Void
    private var reading: Task<[[TerminalLine]], Never>?

    init(terminals: [SearchableTerminal], reveal: @escaping @MainActor (String, TerminalLine, Range<Int>) -> Void) {
        self.terminals = terminals
        self.reveal = reveal
    }

    deinit { reading?.cancel() }

    var comesLast: Bool { true }

    func results(for query: SearchQuery) -> [SearchResult] { [] }

    func slowResults(for query: SearchQuery) async -> [SearchResult] {
        guard !query.isEmpty else { return [] }
        let lines = await read()
        // The panes at the same time: a full one takes some 25 ms.
        let found = await withTaskGroup(of: (Int, [Match]).self) { group in
            for (index, lines) in lines.enumerated() {
                group.addTask(priority: .userInitiated) { (index, Self.find(query, in: lines)) }
            }
            var found = Array(repeating: [Match](), count: lines.count)
            for await (index, matches) in group { found[index] = matches }
            return found
        }
        guard !Task.isCancelled else { return [] }
        return zip(terminals, found).flatMap { results(in: $0, $1) }
    }

    /// A change of the query does not stop the reading: the next one needs it too.
    private func read() async -> [[TerminalLine]] {
        if let reading { return await reading.value }
        let terminals = terminals
        let task = Task.detached(priority: .userInitiated) { terminals.map { $0.read() } }
        reading = task
        return await task.value
    }

    /// One more than the most, when there are more.
    private nonisolated static func find(_ query: SearchQuery, in lines: [TerminalLine]) -> [Match] {
        var found: [Match] = []
        for line in lines {
            if Task.isCancelled || found.count > most { break }
            if let range = query.match(line: line.text) { found.append(Match(line: line, range: range)) }
        }
        return found
    }

    private func results(in terminal: SearchableTerminal, _ found: [Match]) -> [SearchResult] {
        // A row to show one more match would take the place of the match.
        guard found.count > Self.few + 1 else { return found.map { result(in: terminal, $0) } }
        let rest = found.prefix(Self.most).dropFirst(Self.few)
        let more = SearchResult(
            id: "output:\(terminal.pane):more",
            title: found.count > Self.most
                ? "Show the latest \(Self.most.formatted()) matches" : "Show all \(found.count.formatted()) matches",
            detail: place(terminal), score: SearchScore(.output), icon: .search, kind: "Output",
            rest: { [weak self] in rest.compactMap { self?.result(in: terminal, $0) } }, open: {})
        return found.prefix(Self.few).map { result(in: terminal, $0) } + [more]
    }

    private func result(in terminal: SearchableTerminal, _ match: Match) -> SearchResult {
        SearchResult(
            id: "output:\(terminal.pane):\(match.line.row)",
            title: SearchQuery.excerpt(of: match.line.text, around: match.range), detail: place(terminal),
            score: SearchScore(.output), icon: .terminal, kind: "Output", pane: terminal.pane
        ) { [reveal] in reveal(terminal.pane, match.line, match.range) }
    }

    private func place(_ terminal: SearchableTerminal) -> String {
        "\(TabSearchSource.title(terminal.title)) · \(terminal.workspace)"
    }
}
