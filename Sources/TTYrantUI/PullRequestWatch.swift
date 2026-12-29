import Foundation
import PluginKit
import TTYrantKit

/// Tells idle Claude sessions what became of the pull requests they opened.
/// Each has a hook on the line, waiting since its last turn ended; what it is
/// answered wakes Claude. It goes by what the plugins tell of them.
@MainActor
final class PullRequestWatch {
    private struct Waiter {
        var session: String
        var reply: AgentReply
        /// Since when its agent has been idle; nil while it is not. What
        /// was said before that may be of what the agent did itself.
        var idleSince: Date?
        /// Until when it is kept with nothing to wait for.
        var graceEnds = Date.distantPast
    }

    /// How long a hook is kept with nothing to wait for, in seconds: the
    /// platform may still be asked whether a command of the turn opened one.
    var grace: TimeInterval = 30

    /// Off, no hook is kept waiting, and what happens is not saved up to be
    /// told once it is on again.
    var isOn = false {
        didSet {
            guard !isOn else { return }
            for pane in waiters.keys { hangUp(pane) }
            told = [:]
        }
    }
    /// The agent in a pane, as it is now.
    var agent: (String) -> Agent? = { _ in nil }
    /// What was last said of a pull request, by its URL.
    var answer: (String) -> PullRequestReport.Answer? = { _ in nil }
    /// Called when `awaited` may be another.
    var onChange: () -> Void = {}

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

    init(defaults: UserDefaults?) {
        self.defaults = defaults
        told = defaults?.data(forKey: Self.toldKey)
            .flatMap { try? JSONDecoder().decode([String: PullRequestNews.Told].self, from: $0) } ?? [:]
    }

    var waitingPanes: Set<String> { Set(waiters.keys) }

    /// The URLs of the pull requests that a pane's session waits for news of.
    func awaited(in pane: String) -> [String] { waiters[pane] == nil ? [] : agent(pane).map(open) ?? [] }

    /// A session has just opened these: all that becomes of them is news.
    func opened(_ urls: [String]) {
        guard isOn else { return }
        for url in urls where told[url] == nil { told[url] = .init() }
    }

    /// A pull request is at another URL now.
    func moved(_ old: String, to new: String) {
        guard old != new, let known = told.removeValue(forKey: old) else { return }
        told[new] = told[new] ?? known
    }

    /// Keeps a hook on the line, in place of the pane's earlier one, or hangs
    /// up when its session has nothing to wait for.
    func wait(pane: String, session: String?, reply: AgentReply) {
        hangUp(pane)
        guard isOn, let session, let agent = agent(pane), agent.sessionID == session, grace > 0 || !open(agent).isEmpty else {
            reply.send(nil)
            return
        }
        waiters[pane] = Waiter(session: session, reply: reply)
        if open(agent).isEmpty {
            waiters[pane]?.graceEnds = Date() + grace
            Task { [weak self, grace] in
                try? await Task.sleep(for: .seconds(grace))
                // By now it may be another's turn to wait there.
                guard let self, self.waiters[pane]?.reply === reply else { return }
                if self.agent(pane).map(self.open)?.isEmpty != false { self.hangUp(pane) }
            }
        }
        agentsChanged()
        onChange()
    }

    /// Hangs up on the hooks whose session is gone: after a `/clear` the hook
    /// lives on, and would wake the new session with the old one's news.
    func agentsChanged() {
        for (pane, waiter) in waiters {
            guard let agent = agent(pane), agent.sessionID == waiter.session else {
                hangUp(pane)
                continue
            }
            if !isIdle(agent) {
                waiters[pane]?.idleSince = nil
            } else if waiter.idleSince == nil {
                waiters[pane]?.idleSince = Date()
            }
        }
    }

    /// A plugin has said how some pull requests stand.
    func answered() {
        for pane in waiters.keys { look(pane) }
    }

    private func hangUp(_ pane: String) {
        guard let waiter = waiters.removeValue(forKey: pane) else { return }
        waiter.reply.send(nil)
        onChange()
    }

    private func open(_ agent: Agent) -> [String] {
        agent.openedPullRequests.filter { told[$0]?.hasEnded != true }
    }

    /// Whether the pane's agent can be told something: in the middle of a
    /// turn it is not, as the news may be of what it is doing itself.
    private func isIdle(_ agent: Agent) -> Bool { agent.state == .idle || agent.state == .done }

    /// Passes on the news of a waiting session's pull requests.
    private func look(_ pane: String) {
        guard let waiter = waiters[pane], let since = waiter.idleSince, let agent = agent(pane), isIdle(agent) else { return }
        var now = told
        var news: [PullRequestNews] = []
        for url in open(agent) {
            guard let answer = answer(url), let checked = answer.checked, checked >= since, let pull = answer.pull else { continue }
            var record = now[url] ?? .init()
            let events = record.take(pull)
            if now[url] != nil { news += events.map { PullRequestNews(number: pull.number, event: $0) } }
            now[url] = record
        }
        guard news.isEmpty else {
            // A hook that is gone has told nobody: it stays news for the next.
            if waiter.reply.send(PullRequestNews.message(news)) { told = now }
            return hangUp(pane)
        }
        told = now
        if open(agent).isEmpty, waiter.graceEnds <= Date() { hangUp(pane) }
    }
}
