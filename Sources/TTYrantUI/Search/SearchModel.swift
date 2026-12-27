import AppKit
import TTYrantKit

/// A row of the search panel.
struct SearchResult: Identifiable {
    /// The same for two sources' results that lead to the same place: only
    /// the better one is listed.
    let id: String
    var title: String
    var detail: String
    var score: SearchScore
    var icon: Icon
    /// What it is, at the row's end, such as "Tab".
    var kind: String
    var dot: NSColor?
    /// The pane it leads to, to mark on arrival; nil when `open` makes one.
    var pane: String? = nil
    /// For a row that stands for more of them: what to list in its place,
    /// with the panel left open.
    var rest: (@MainActor () -> [SearchResult])? = nil
    /// What Return and a click do, once the panel has closed.
    var open: @MainActor () -> Void
}

/// Something the search panel looks in. One is made each time the panel
/// opens. Results that score the same are listed in the order given.
@MainActor
protocol SearchSource: AnyObject {
    /// What is found in memory at once. An empty query asks what to list
    /// before anything is typed.
    func results(for query: SearchQuery) -> [SearchResult]
    /// What takes longer to find. Canceled when the query changes.
    func slowResults(for query: SearchQuery) async -> [SearchResult]
    /// Whether its slow results wait for those of the other sources, so that
    /// none has to go below them.
    var comesLast: Bool { get }
}

extension SearchSource {
    var comesLast: Bool { false }
    func slowResults(for query: SearchQuery) async -> [SearchResult] { [] }
}

@MainActor
@Observable
final class SearchModel {
    let prompt: String
    var query = "" {
        didSet { if query != oldValue { search() } }
    }
    private(set) var results: [SearchResult] = []
    /// The row Return opens, moved by the arrows and the pointer.
    private(set) var highlighted: String?
    /// Whether slower sources are still looking.
    private(set) var isSearching = false
    @ObservationIgnored var onOpen: (SearchResult) -> Void = { _ in }
    @ObservationIgnored var onCancel: () -> Void = {}
    @ObservationIgnored var onChange: () -> Void = {}
    @ObservationIgnored private let sources: [any SearchSource]
    @ObservationIgnored private var tasks: [Task<Void, Never>] = []
    @ObservationIgnored private var pending = 0
    @ObservationIgnored private var pointer = NSEvent.mouseLocation

    static let limit = 200

    @ObservationIgnored private let pullURLs: (String) -> [String]

    /// `highlighting` is the row to start on, when it is listed. `pullURLs`
    /// finds the URLs of pull requests in a text.
    init(
        prompt: String, query: String = "", sources: [any SearchSource], highlighting: String? = nil,
        pullURLs: @escaping (String) -> [String] = { _ in [] }
    ) {
        self.pullURLs = pullURLs
        self.prompt = prompt
        self.query = query
        self.sources = sources
        search()
        if let highlighting, results.contains(where: { $0.id == highlighting }) { highlighted = highlighting }
    }

    private func search() {
        cancel()
        let asked = SearchQuery(query, pullURLs: pullURLs)
        results = Self.ranked(sources.flatMap { $0.results(for: asked) })
        highlighted = results.first?.id
        pending = asked.isEmpty ? 0 : sources.count
        isSearching = pending > 0
        if isSearching {
            let first = sources.filter { !$0.comesLast }.map { look(in: $0, for: asked, after: []) }
            tasks = first + sources.filter(\.comesLast).map { look(in: $0, for: asked, after: first) }
        }
        onChange()
    }

    private func look(in source: any SearchSource, for asked: SearchQuery, after others: [Task<Void, Never>]) -> Task<Void, Never> {
        Task { [weak self] in
            let found = await source.slowResults(for: asked)
            for other in others { await other.value }
            guard !Task.isCancelled else { return }
            self?.add(found)
        }
    }

    /// Stops the slower sources.
    func cancel() {
        tasks.forEach { $0.cancel() }
        tasks = []
    }

    /// Lists results that came late, by rank but below the highlighted row:
    /// it and the rows over it stay where they are.
    private func add(_ found: [SearchResult]) {
        pending -= 1
        isSearching = pending > 0
        let kept = highlighted.flatMap { id in results.firstIndex { $0.id == id } }.map { $0 + 1 } ?? 0
        let fixed = results.prefix(kept)
        let listed = Set(fixed.map(\.id))
        let rest = Self.ranked(Array(results.dropFirst(kept)) + found.filter { !listed.contains($0.id) })
        results = Array((fixed + rest).prefix(max(Self.limit, kept)))
        if highlighted == nil { highlighted = results.first?.id }
        onChange()
    }

    /// The best first, those of the same score in the order they came, each
    /// place once.
    static func ranked(_ results: [SearchResult]) -> [SearchResult] {
        var seen = Set<String>()
        return Array(
            results.enumerated()
                .sorted { $0.element.score == $1.element.score ? $0.offset < $1.offset : $0.element.score > $1.element.score }
                .map(\.element)
                .filter { seen.insert($0.id).inserted }
                .prefix(limit))
    }

    func move(_ step: Int) {
        guard !results.isEmpty else { return }
        let index = results.firstIndex { $0.id == highlighted } ?? (step > 0 ? -1 : results.count)
        highlighted = results[min(max(index + step, 0), results.count - 1)].id
    }

    /// The pointer is over a row. Rows also move under a pointer that lies
    /// still, which must not take the highlight from the keyboard.
    func hover(_ id: String, pointer location: NSPoint = NSEvent.mouseLocation) {
        guard location != pointer else { return }
        pointer = location
        highlighted = id
    }

    func openHighlighted() {
        if let result = results.first(where: { $0.id == highlighted }) { open(result) }
    }

    /// Goes where a row leads, or lists the rows it stands for in its place.
    func open(_ result: SearchResult) {
        guard let rest = result.rest else { return onOpen(result) }
        guard let index = results.firstIndex(where: { $0.id == result.id }) else { return }
        let more = rest()
        results.replaceSubrange(index...index, with: more)
        highlighted = more.first?.id ?? results.first?.id
        onChange()
    }
}
