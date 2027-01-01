import AppKit
import TTYrantKit

extension SearchResult {
    /// The id of whatever leads to a pane.
    static func id(pane: String) -> String { "pane:" + pane }
}

/// Where in an agent's session its words were found.
struct FoundTurn: Equatable {
    var pane: String
    var turn: Int
    var query: SearchQuery
}

/// Where in a past session its words were found. By the turn's start, not
/// its number: a pane that takes the session up can number its turns anew.
struct PastTurn: Equatable {
    var session: String
    var started: Date
    var query: SearchQuery
}

/// The agents running in panes.
@MainActor
final class AgentSearchSource: SearchSource {
    private struct Entry: Sendable {
        var pane: String
        var record: SessionRecord
        var summary: String
        var dot: NSColor?
    }
    private let entries: [Entry]
    /// Takes the pane, and the turn that answers the query when the agent's
    /// names do not.
    private let reveal: @MainActor (String, FoundTurn?) -> Void

    init(store: AgentStore, reveal: @escaping @MainActor (String, FoundTurn?) -> Void) {
        self.reveal = reveal
        entries = store.roster.agents.map { agent in
            let git = store.git[agent.paneID]
            var titles = store.pulls.mapValues(\.title)
            if let pull = git?.pull { titles[pull.url] = pull.title }
            let record = SessionRecord(
                agent, branch: git?.branchName, branchPull: git?.pull?.url, titles: titles.filter { !$0.value.isEmpty })
            let place = git?.branch ?? agent.directory.map { TerminalWindowController.fromHome($0) }
            return Entry(
                pane: agent.paneID, record: record,
                summary: [agent.state.searchTitle, place].compactMap { $0 }.joined(separator: " · "),
                dot: agent.attention?.color)
        }
    }

    func results(for query: SearchQuery) -> [SearchResult] {
        entries.compactMap { entry in
            if query.isEmpty { return result(entry, SessionRecord.Match(score: SearchScore(.name)), query) }
            return entry.record.matchNames(query).map { result(entry, $0, query) }
        }
    }

    func slowResults(for query: SearchQuery) async -> [SearchResult] {
        await matchTexts(entries, query, \.record).map { result($0, $1, query) }
    }

    private func result(_ entry: Entry, _ match: SessionRecord.Match, _ query: SearchQuery) -> SearchResult {
        let turn = match.turn.map { FoundTurn(pane: entry.pane, turn: $0, query: query) }
        return SearchResult(
            id: SearchResult.id(pane: entry.pane), title: entry.record.title, detail: match.detail ?? entry.summary,
            score: match.score, icon: .sparkle, kind: "Agent", dot: entry.dot,
            // The turn is marked in the detail panel, where the words are, not the pane.
            pane: turn == nil ? entry.pane : nil
        ) { [reveal] in reveal(entry.pane, turn) }
    }
}

extension Agent.State {
    var searchTitle: String {
        switch self {
        case .idle: "Idle"
        case .working: "Working"
        case .blocked: "Needs an answer"
        case .done: "Done"
        }
    }
}

/// The sessions with saved turns that no pane holds any longer.
@MainActor
final class PastSessionSearchSource: SearchSource {
    private let store: AgentStore
    /// Takes the session, and the turn that answers the query when the
    /// session's names do not.
    private let resume: @MainActor (AgentStore.PastSession, PastTurn?) -> Void
    private var loaded: [AgentStore.PastSession]?
    private let loading: Task<[AgentStore.PastSession], Never>

    init(store: AgentStore, resume: @escaping @MainActor (AgentStore.PastSession, PastTurn?) -> Void) {
        self.store = store
        self.resume = resume
        // Read as the panel opens, to be in memory by the time a query is typed.
        loading = Task { await store.pastSessions() }
    }

    func results(for query: SearchQuery) -> [SearchResult] {
        // Not listed until asked for: there can be weeks of them.
        guard !query.isEmpty, let loaded else { return [] }
        return byName(query, in: loaded)
    }

    func slowResults(for query: SearchQuery) async -> [SearchResult] {
        let wasLoaded = loaded != nil
        let sessions = await loading.value
        loaded = sessions
        let named = wasLoaded ? [] : byName(query, in: sessions)
        return named + (await matchTexts(past(sessions), query, \.record)).map { result($0, $1, query) }
    }

    private func past(_ sessions: [AgentStore.PastSession]) -> [AgentStore.PastSession] {
        let held = store.roster.agents.reduce(into: Set<String>()) { $0.formUnion($1.heldSessions) }
        return sessions.filter { !held.contains($0.id) }
    }

    private func byName(_ query: SearchQuery, in sessions: [AgentStore.PastSession]) -> [SearchResult] {
        past(sessions).compactMap { session in session.record.matchNames(query).map { result(session, $0, query) } }
    }

    private func result(_ session: AgentStore.PastSession, _ match: SessionRecord.Match, _ query: SearchQuery) -> SearchResult {
        let turn = match.turn.flatMap { session.turnStarts[$0] }
            .map { PastTurn(session: session.id, started: $0, query: query) }
        let age = session.ended.map { $0.formatted(.relative(presentation: .named)) }
        let detail = match.detail ?? session.record.pulls.last?.line ?? session.record.branches.last
        return SearchResult(
            id: "session:" + session.id, title: session.record.title,
            detail: [age, detail].compactMap { $0 }.joined(separator: " · "), score: match.score, icon: .clock,
            kind: "Resume"
        ) { [resume] in resume(session, turn) }
    }
}

/// Looks through sessions' texts off the main thread, stopping when the
/// query changes.
private func matchTexts<Entry: Sendable>(
    _ entries: [Entry], _ query: SearchQuery, _ record: @escaping @Sendable (Entry) -> SessionRecord
) async -> [(Entry, SessionRecord.Match)] {
    let work = Task.detached(priority: .userInitiated) {
        var found: [(Entry, SessionRecord.Match)] = []
        for entry in entries {
            if Task.isCancelled { return found }
            if let match = record(entry).matchTexts(query) { found.append((entry, match)) }
        }
        return found
    }
    return await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
}

/// A tab as the search sees it.
struct SearchableTab {
    /// The tab's active pane.
    var pane: String
    var title: String
    var kind: TabBarItem.Kind
    var dot: NSColor?
    var workspace: String
    /// Where its panes work, the active one's first.
    var directories: [String]
}

/// The tabs of every window and workspace.
@MainActor
final class TabSearchSource: SearchSource {
    private let tabs: [SearchableTab]
    private let reveal: @MainActor (String) -> Void

    init(tabs: [SearchableTab], reveal: @escaping @MainActor (String) -> Void) {
        self.tabs = tabs
        self.reveal = reveal
    }

    func results(for query: SearchQuery) -> [SearchResult] {
        tabs.compactMap { tab in
            let title = Self.title(tab.title)
            let directories = tab.directories.map { TerminalWindowController.fromHome($0) }
            guard let score = query.isEmpty ? SearchScore(.name) : query.score(names: [title] + directories) else { return nil }
            let place = directories.first { directory in query.words.contains { directory.lowercased().contains($0) } }
                ?? directories.first
            let detail = [place == title ? nil : place, tab.workspace].compactMap { $0 }.joined(separator: " · ")
            return SearchResult(
                id: SearchResult.id(pane: tab.pane), title: title, detail: detail, score: score, icon: tab.kind.icon,
                kind: "Tab", dot: tab.dot, pane: tab.pane
            ) { [reveal] in reveal(tab.pane) }
        }
    }

    /// A title as the list shows it: without the `user@host:` a shell puts
    /// before its directory, which is the same on every row.
    static func title(_ title: String) -> String {
        guard let colon = title.firstIndex(of: ":") else { return title }
        let prefix = title[..<colon]
        guard let at = prefix.firstIndex(of: "@"), at != prefix.startIndex,
            prefix.index(after: at) != colon, !prefix.contains(where: \.isWhitespace)
        else { return title }
        let rest = title[title.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        return rest.isEmpty ? title : rest
    }
}
