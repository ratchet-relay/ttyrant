import Foundation
import GitHubAPI
import TTYrantKit

/// Tells idle Claude sessions what became of the pull requests they opened.
/// Each has a hook on the line, waiting since its last turn ended; what it is
/// answered wakes Claude. While one waits, GitHub is asked once a minute.
@MainActor
final class PullRequestWatch {
    private struct Waiter {
        var id: UUID
        var session: String
        var reply: AgentReply
        var looking: Task<Void, Never>
    }

    /// Off, no hook is kept waiting, nothing is asked, and what happens is
    /// not saved up to be told once it is on again.
    var isOn = false {
        didSet {
            guard !isOn else { return }
            for pane in waiters.keys { hangUp(pane) }
            told = [:]
        }
    }
    /// The agent in a pane, as it is now.
    var agent: (String) -> Agent? = { _ in nil }
    /// Called with what GitHub said, by the URL asked about.
    var onFound: ([String: PullRequest]) -> Void = { _ in }

    private var waiters: [String: Waiter] = [:]
    /// By URL. One not in here is new to the watch: how it stands is not news.
    private var told: [String: PullRequestNews.Told] {
        didSet {
            guard told != oldValue, let defaults else { return }
            // One that has ended needs no keeping: met again, it is not news.
            defaults.set(try? JSONEncoder().encode(told.filter { !$0.value.hasEnded }), forKey: Self.toldKey)
        }
    }
    private static let toldKey = "toldPullRequestNews"
    private let defaults: UserDefaults?
    private let client: GitHubClient
    private let delay: Duration
    private let interval: Duration

    /// `delay` is from a turn's end to the first look: the turn's end itself
    /// may be reported a moment after its hook calls.
    init(client: GitHubClient, defaults: UserDefaults?, delay: Duration = .seconds(2), interval: Duration = .seconds(60)) {
        self.client = client
        self.defaults = defaults
        self.delay = delay
        self.interval = interval
        told = defaults?.data(forKey: Self.toldKey)
            .flatMap { try? JSONDecoder().decode([String: PullRequestNews.Told].self, from: $0) } ?? [:]
    }

    var waitingPanes: Set<String> { Set(waiters.keys) }

    /// A session has just opened these: all that becomes of them is news.
    func opened(_ urls: [String]) {
        guard isOn else { return }
        for url in urls where told[url] == nil { told[url] = .init() }
    }

    /// GitHub has moved a pull request to another URL.
    func moved(_ old: String, to new: String) {
        guard old != new, let known = told.removeValue(forKey: old) else { return }
        told[new] = told[new] ?? known
    }

    /// Keeps a hook on the line, in place of the pane's earlier one, or hangs
    /// up when its session has nothing to wait for.
    func wait(pane: String, session: String?, reply: AgentReply) {
        hangUp(pane)
        guard isOn, let session, let agent = agent(pane), agent.sessionID == session, !open(agent).isEmpty else {
            reply.send(nil)
            return
        }
        let id = UUID()
        let looking = Task { [weak self, delay, interval] in
            try? await Task.sleep(for: delay)
            while !Task.isCancelled, await self?.look(pane, id) == true { try? await Task.sleep(for: interval) }
        }
        waiters[pane] = Waiter(id: id, session: session, reply: reply, looking: looking)
    }

    /// Hangs up on the hooks whose session is gone. After a `/clear` the hook
    /// lives on, and would wake the new session with the old one's news.
    func dropEnded() {
        for (pane, waiter) in waiters where agent(pane)?.sessionID != waiter.session { hangUp(pane) }
    }

    private func hangUp(_ pane: String) {
        guard let waiter = waiters.removeValue(forKey: pane) else { return }
        waiter.looking.cancel()
        waiter.reply.send(nil)
    }

    private func open(_ agent: Agent) -> [String] {
        agent.openedPullRequests.filter { told[$0]?.hasEnded != true }
    }

    /// Whether the pane's agent can be told something: in the middle of a
    /// turn it is not, as the news may be of what it is doing itself.
    private func isIdle(_ agent: Agent) -> Bool { agent.state == .idle || agent.state == .done }

    /// Asks GitHub about a waiting session's pull requests and passes on the
    /// news. Whether to go on looking.
    private func look(_ pane: String, _ id: UUID) async -> Bool {
        guard waiters[pane]?.id == id, let before = agent(pane) else { return false }
        guard isIdle(before) else { return true }
        let urls = open(before)
        let client = client
        let found = await Task.detached(priority: .utility) {
            var found: [String: PullRequest] = [:]
            for url in urls { found[url] = try? await PullRequest.find(url: url, with: client) }
            return found
        }.value
        guard let waiter = waiters[pane], waiter.id == id, let agent = agent(pane) else { return false }
        onFound(found)
        guard isIdle(agent) else { return true }

        var now = told
        var news: [PullRequestNews] = []
        for url in urls where agent.openedPullRequests.contains(url) {
            guard let pull = found[url] else { continue }
            var record = now[url] ?? .init()
            let events = record.take(pull)
            if now[url] != nil { news += events.map { PullRequestNews(number: pull.number, event: $0) } }
            now[url] = record
        }
        if !news.isEmpty {
            // A hook that is gone has told nobody: it stays news for the next.
            if waiter.reply.send(PullRequestNews.message(news)) { told = now }
            hangUp(pane)
            return false
        }
        told = now
        guard !open(agent).isEmpty else {
            hangUp(pane)
            return false
        }
        return true
    }
}
