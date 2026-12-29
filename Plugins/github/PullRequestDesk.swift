import Foundation
import GitHubAPI
import LocalGit
import PluginKit

/// Decides what is looked up of pull requests, and when, from what happens in
/// the app, and tells the app what came of it.
actor PullRequestDesk {
    /// A folder with the branch checked out in it, whose pull request may be there.
    private struct Spot: Hashable {
        var folder: String
        var branch: String
    }

    /// Where a branch's pull request is looked up, as its folder's git says.
    private struct Lookup {
        var place: PullRequestPlace?
        var isPushed: Bool
    }

    /// What the user has set of all this.
    struct Rules: Equatable, Sendable {
        var pace = PullRequestMonitor.Pace()
        /// Whether what an agent does is a reason to look.
        var followsAgents = true
        /// Whether pull requests are looked up by the branches agents work in.
        var findsByBranch = true
    }

    private let client: GitHubClient
    private let counter: RequestCounter?
    private let send: @Sendable (PluginUpdate) -> Void
    /// Why there was no token to ask with, as the sign-in says it.
    private let lack: @Sendable () -> GitHubAccess.Lack?
    private var rules: Rules
    private lazy var monitor = PullRequestMonitor(client: client, pace: rules.pace, counter: counter) { [weak self] in await self?.answered($0) }
    private var context = PluginContext()
    private var lookups: [Spot: Lookup] = [:]
    private var answers: [PullRequestPlace: PullRequestMonitor.Answer] = [:]
    private var awaited: Set<String> = []
    /// Those a command has just opened, and when: the app does not list them yet.
    private var opened: [String: Date] = [:]
    private var sent = PullRequestReport()

    init(
        client: GitHubClient, rules: Rules = Rules(), counter: RequestCounter? = nil,
        lack: @escaping @Sendable () -> GitHubAccess.Lack? = { nil }, send: @escaping @Sendable (PluginUpdate) -> Void
    ) {
        self.client = client
        self.lack = lack
        self.rules = rules
        self.counter = counter
        self.send = send
    }

    /// The user has changed a setting.
    func set(_ rules: Rules) {
        self.rules = rules
        monitor.set(rules.pace)
        track()
        report()
    }

    // MARK: What the app tells

    func take(_ context: PluginContext) async {
        self.context = context
        monitor.isInFront(context.isInFront)
        await lookUp(spots(of: context.agents), again: false)
        track()
        // GitHub takes a moment to list the checks of a new one, as after any push.
        for (url, date) in opened where context.agents.contains(where: { $0.pulls?.contains(url) == true }) {
            if rules.followsAgents { monitor.refresh([.url(url)], since: date, pushed: true) }
            opened[url] = nil
        }
        // Somebody has begun to wait for these: what was known before may be old.
        let awaited = Set(context.agents.flatMap { $0.awaitedPulls ?? [] })
        let new = awaited.subtracting(self.awaited)
        self.awaited = awaited
        if !new.isEmpty, rules.followsAgents { monitor.refresh(Set(new.map { .url($0) })) }
        report()
    }

    func take(_ event: PluginEvent) async {
        let date = Date(timeIntervalSince1970: event.time)
        switch event.name {
        case .sessionStarted, .turnEnded:
            if rules.followsAgents { await refresh(event.agent, since: date) }
        case .commandFinished:
            guard let command = event.command else { return }
            let isKnownToOpen = event.outcome == .finished && ShellText.opensPullRequest(command)
            if !isKnownToOpen { findOpened(by: event) }
            guard event.outcome == .finished else { return }
            // Only what it opened: other commands print pull requests it
            // merely looked at, or name the command without running it.
            if isKnownToOpen {
                let opened = PullRequestURL.opened(in: event.output ?? "")
                if !opened.isEmpty { tell(.init(opened: opened), cause: event.id) }
                for url in opened { self.opened[url] = date }
            }
            if rules.followsAgents, ShellText.changesPullRequest(command) { await refresh(event.agent, since: date, pushed: true) }
        case .agentIdle:
            let awaited = context.agents.first { $0.id == event.agent }?.awaitedPulls ?? []
            if !awaited.isEmpty, rules.followsAgents { monitor.refresh(Set(awaited.map { .url($0) }), since: date) }
        case .appActivated:
            // Not at each switch back and forth.
            monitor.refresh(since: date - 5)
        case .systemWoke:
            monitor.refresh()
        case .sessionEnded, .promptSent, .branchChanged, .appDeactivated:
            break
        }
    }

    /// Tells of the pull requests that a command opened without its words
    /// saying so, as one that runs a script. It has to have printed the URL
    /// of one made while it ran, on a branch its session works in: Claude is
    /// told what becomes of it, and is not to be woken for somebody else's.
    private func findOpened(by event: PluginEvent) {
        guard rules.followsAgents, rules.pace.isAutomatic, counter?.pause == nil, client.budget?.pause() == nil,
            let began = event.began, let agent = event.agent, let session = event.session
        else { return }
        let printed = PullRequestURL.opened(in: [event.output, event.errors].compactMap(\.self).joined(separator: "\n"))
        guard !printed.isEmpty else { return }
        // GitHub's clock and this Mac's need not agree to the second.
        let ran = Date(timeIntervalSince1970: began - 5)...Date(timeIntervalSince1970: max(began, event.time) + 5)
        // GitHub's answer is not to hold up the events that follow.
        Task {
            let folders = context.agents.filter { $0.id == agent && $0.session == session }.flatMap(\.folders)
            var branches = await Self.branches(of: spots(in: folders), and: Set(folders.map(\.path) + [event.folder].compactMap(\.self)))
            guard !branches.isEmpty else { return }
            let lookup = PullRequestLookup(client: client)
            func isTheirs(_ url: String) -> Bool {
                PullRequestURL(url).map { found in branches.contains { $0.base.isSame(as: found.repository) } } ?? false
            }
            if !printed.allSatisfy(isTheirs) {
                // One was renamed since the remote was added, or it is another repository's.
                let names = await lookup.names(of: Set(branches.map(\.base)))
                branches += branches.compactMap { branch in names[branch.base].map { .init(base: $0, head: branch.head) } }
            }
            let urls = printed.filter(isTheirs)
            guard !urls.isEmpty else { return }
            let origins = await lookup.origins(of: urls)
            let opened = urls.filter { url in
                guard let origin = origins[url] else { return false }
                return ran.contains(origin.created) && branches.contains { origin.isOf($0) }
            }
            guard !opened.isEmpty else { return }
            for url in opened { self.opened[url] = Date(timeIntervalSince1970: event.time) }
            tell(.init(opened: opened), cause: event.id)
        }
    }

    /// The user signed in or out, or has another token: another user has
    /// limits of their own, and may see what the one before could not.
    func accountsChanged() {
        // At once, so that the report no longer tells of one.
        client.budget?.forget()
        monitor.refresh()
        // Who signs in wants an end to being told that they are not.
        let waiting = answers.filter { $0.value.error == .signedOut }.keys
        if !waiting.isEmpty { monitor.refresh(Set(waiting), byUser: true) }
        report()
    }

    /// Looks at all the pull requests of an agent now, and returns once GitHub
    /// was asked, whether or not it did say.
    func check(agent: String) async throws {
        let began = Date()
        guard client.budget?.pause() == nil else { return report() }
        await refresh(agent, since: began, byUser: true)
        // The app gives up on the call after thirty seconds.
        while Date().timeIntervalSince(began) < 25, client.budget?.pause() == nil {
            let isDone = places(of: agent).allSatisfy { answers[$0].map { $0.asked >= began } ?? false }
            if isDone { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        report()
    }

    // MARK: Where to look

    private func spots(of agents: [PluginContext.Agent]) -> Set<Spot> { spots(in: agents.flatMap(\.folders)) }

    private func spots(in folders: [PluginContext.Folder]) -> Set<Spot> {
        // The default branch has no pull request of its own.
        Set(folders.compactMap { folder in
            folder.isDefaultBranch ? nil : folder.branch.map { Spot(folder: folder.path, branch: $0) }
        })
    }

    /// Has git say where these are looked up: those not known yet, or all of
    /// them `again`, as a push or a new remote can make it another place.
    private func lookUp(_ wanted: Set<Spot>, again: Bool) async {
        let spots = wanted.filter { again || lookups[$0] == nil }
        guard !spots.isEmpty else { return }
        // Off the threads that Swift's tasks share: git and ssh may take a while.
        let found: [Spot: Lookup] = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: Dictionary(uniqueKeysWithValues: spots.map { spot in
                    (spot, Lookup(
                        place: PullRequestPlace(branch: spot.branch, in: spot.folder),
                        isPushed: PullRequestBranch.isPushed(spot.branch, in: spot.folder)))
                }))
            }
        }
        lookups.merge(found) { $1 }
    }

    /// Where the pull requests of these are, and of the branches that are
    /// checked out in the folders now: a command may just have made its own,
    /// which the app does not know of yet.
    private static func branches(of spots: Set<Spot>, and folders: Set<String>) async -> [PullRequestBranch] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let present = folders.compactMap { folder in
                    Git.run(["symbolic-ref", "--quiet", "--short", "HEAD"], in: folder)
                        .map { Spot(folder: folder, branch: String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) }
                }
                let found = spots.union(present).compactMap { PullRequestBranch($0.branch, in: $0.folder) }
                continuation.resume(returning: Array(Set(found)))
            }
        }
    }

    private func places(of agent: String) -> Set<PullRequestPlace> {
        places(of: context.agents.filter { $0.id == agent })
    }

    private func places(of agents: [PluginContext.Agent]) -> Set<PullRequestPlace> {
        // Those of other platforms are for other plugins.
        let urls = agents.flatMap { $0.pulls ?? [] }.filter { PullRequestURL($0) != nil }
        let branches = rules.findsByBranch ? spots(of: agents).compactMap { lookups[$0]?.place } : []
        return Set(urls.map { .url($0) }).union(branches)
    }

    private func track() {
        let spots = spots(of: context.agents)
        lookups = lookups.filter { spots.contains($0.key) }
        let places = places(of: context.agents)
        for case .url(let url) in places where answers[.url(url)] == nil {
            // As the monitor does with one found by its branch.
            answers[.url(url)] = answers.values.filter { $0.pull?.url == url && $0.error == nil }.max { $0.asked < $1.asked }
        }
        answers = answers.filter { places.contains($0.key) }
        let awaited = Set(context.agents.flatMap { $0.awaitedPulls ?? [] }.map { PullRequestPlace.url($0) })
        monitor.track(places, awaited: awaited)
    }

    private func refresh(_ agent: String?, since date: Date, pushed: Bool = false, byUser: Bool = false) async {
        guard let agent else { return }
        await lookUp(spots(of: context.agents.filter { $0.id == agent }), again: true)
        track()
        monitor.refresh(places(of: agent), since: date, pushed: pushed, byUser: byUser)
        report()
    }

    // MARK: What the app is told

    private func answered(_ found: [PullRequestPlace: PullRequestMonitor.Answer]) {
        let places = places(of: context.agents)
        for (place, answer) in found where places.contains(place) { answers[place] = answer }
        report()
    }

    /// Tells how all of them stand, when that is not what was told last.
    private func report() {
        var report = PullRequestReport(limitedUntil: client.budget?.pause())
        let lack = lack() ?? .signedOut
        for (place, answer) in answers {
            guard case .url(let url) = place else { continue }
            report.pulls[url] = answer.told(of: PullRequestURL(url)?.repository, lack)
        }
        report.branches = lookups.compactMap { spot, lookup in
            // Not asked about yet: it is not known whether there is one.
            let place = rules.findsByBranch ? lookup.place : nil
            if let place, answers[place] == nil { return nil }
            let base: GitHubRepository? = if case .branch(let branch) = place { branch.base } else { nil }
            return .init(
                folder: spot.folder, name: spot.branch, isPushed: lookup.isPushed,
                answer: place.flatMap { answers[$0] }?.told(of: base, lack))
        }.sorted { ($0.folder, $0.name) < ($1.folder, $1.name) }
        guard report != sent else { return }
        sent = report
        tell(.init(report: report))
    }

    private func tell(_ update: PullRequestUpdate, cause: String? = nil) {
        guard let content = try? update.content() else { return }
        send(PluginUpdate(role: "pulls", cause: cause, content: content))
    }
}

extension PullRequestMonitor.Answer {
    /// The same in the app's words. `asked` is the repository it was asked of.
    fileprivate func told(of asked: GitHubRepository?, _ lack: GitHubAccess.Lack) -> PullRequestReport.Answer {
        let repository = pull.flatMap { PullRequestURL($0.url)?.repository } ?? asked
        return .init(
            pull: pull, trouble: error?.trouble(owner: repository?.owner, lack), asked: self.asked, checked: checked,
            owner: repository?.owner, repository: repository.map { "\($0.owner)/\($0.name)" })
    }
}

extension GitHubError {
    /// `lack` is why there is no sign-in to ask with, for when that is the trouble.
    fileprivate func trouble(owner: String?, _ lack: GitHubAccess.Lack) -> PullRequestReport.Trouble? {
        switch self {
        case .signedOut: .init(.signedOut, lack.message, command: lack.command)
        case .refused(let refusal):
            .init(
                .refused, refusal.need, owner: refusal.organization ?? owner, url: refusal.page?.absoluteString,
                button: refusal.reason == .approval ? "Request Access…" : "Grant Access…")
        case .limited: .init(.limited, "GitHub’s rate limit is reached.")
        case .unreachable: .init(.unreachable, "GitHub could not be reached.")
        case .other(let words) where !words.isEmpty: .init(.other, "GitHub said: \(words)")
        // That it is not there is an answer, and never comes as an error.
        case .other, .notFound: .init(.other, "GitHub did not say why.")
        }
    }
}
