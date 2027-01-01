import Foundation
import GitHubAPI
import PluginKit

/// What a pull request is looked up by.
enum PullRequestPlace: Hashable, Sendable {
    /// Its URL: no working tree is needed, so one gone since is still found.
    case url(String)
    case branch(PullRequestBranch)

    /// A branch's. Nil when it is not certain which repository and branch on
    /// GitHub are meant. Runs git, blocking.
    init?(branch: String, in directory: String) {
        guard let place = PullRequestBranch(branch, in: directory) else { return nil }
        self = .branch(place)
    }
}

/// Asks GitHub about many pull requests at once.
struct PullRequestLookup {
    typealias Outcome = Result<PullRequest?, GitHubError>

    var client: GitHubClient

    /// How the pull request at each place stands. Nil when there is none, or
    /// none for the user to see. One query for them all; another for those
    /// the branches turn out to have, and more for checks that did not fit.
    /// Throws a `GitHubError` when GitHub said nothing at all.
    func look(at places: [PullRequestPlace]) async throws -> [PullRequestPlace: Outcome] {
        var outcomes: [PullRequestPlace: Outcome] = [:]
        var asked: [(place: PullRequestPlace, owner: String, part: GitHubClient.Part)] = []
        for place in places {
            if let part = part(for: place) { asked.append((place, part.owner, part.part)) } else { outcomes[place] = .success(nil) }
        }
        let answers: [Result<Answer, GitHubError>]
        // One that finds both counts as the pull requests', as most of it is theirs.
        let isOfBranches = asked.allSatisfy { if case .branch(let branch) = $0.place, case .branch = branch.head { true } else { false } }
        do {
            answers = try await client.asking(for: isOfBranches ? "Finding pull requests for branches" : "Updating pull requests").batch(asked.map(\.part), fragments: Found.fragment)
        } catch GitHubError.refused {
            // One organization's refusal of the whole query is not the others'.
            // It is thrown only for several owners, so this ends with each by itself.
            for (_, asked) in Dictionary(grouping: asked, by: { $0.owner.lowercased() }) {
                outcomes.merge(try await look(at: asked.map(\.place))) { $1 }
            }
            return outcomes
        }

        /// The branches of each pull request still to be asked about, by its URL.
        var later: [String: [PullRequestPlace]] = [:]
        for (asked, answer) in zip(asked, answers) {
            switch answer {
            case .failure(.notFound): outcomes[asked.place] = .success(nil)
            case .failure(let error): outcomes[asked.place] = .failure(error.from(asked.owner))
            case .success(let answer):
                if case .branch(let branch) = asked.place, case .branch(let name, let owner) = branch.head {
                    if let url = answer.pick(name, of: owner, for: branch)?.url {
                        later[url, default: []].append(asked.place)
                    } else {
                        outcomes[asked.place] = .success(nil)
                    }
                } else {
                    outcomes[asked.place] = await pull(answer.pullRequest)
                }
            }
        }
        // Those asked about by their URLs too are known by now.
        for (url, branches) in later {
            guard let known = outcomes[.url(url)] else { continue }
            for branch in branches { outcomes[branch] = known }
            later[url] = nil
        }
        guard !later.isEmpty else { return outcomes }
        let found = try await look(at: later.keys.sorted().map { .url($0) })
        for (url, branches) in later {
            for branch in branches { outcomes[branch] = found[.url(url)] }
        }
        return outcomes
    }

    /// Where a pull request comes from.
    struct Origin {
        var created: Date
        /// The branch, and the repository it is asked for in.
        var branch: PullRequestBranch

        func isOf(_ other: PullRequestBranch) -> Bool {
            guard case .branch(let name, let owner) = branch.head, case .branch(let otherName, let otherOwner) = other.head
            else { return false }
            return name == otherName && owner?.lowercased() == otherOwner?.lowercased() && branch.base.isSame(as: other.base)
        }
    }

    /// Where these come from, by their URLs, without those GitHub did not say it of.
    func origins(of urls: [String]) async -> [String: Origin] {
        struct Answer: Decodable {
            struct Found: Decodable {
                struct Owner: Decodable { var login: String }
                var createdAt: String
                var headRefName: String
                var isCrossRepository: Bool
                /// Nil when the fork is gone.
                var headRepositoryOwner: Owner?
            }
            var pullRequest: Found?
        }
        let asked = urls.compactMap { url in PullRequestURL(url).map { (url: url, reference: $0) } }
        let answers: [Result<Answer, GitHubError>] = await byOwner(
            asked.map { asked in
                (asked.reference.repository.owner, .init(
                    """
                    repository(owner: $owner, name: $name) {
                      pullRequest(number: $number) { createdAt headRefName isCrossRepository headRepositoryOwner { login } }
                    }
                    """, ["owner": asked.reference.repository.owner, "name": asked.reference.repository.name],
                    numbers: ["number": asked.reference.number]))
            })
        var origins: [String: Origin] = [:]
        for (asked, answer) in zip(asked, answers) {
            guard let found = try? answer.get().pullRequest, let created = try? Date.ISO8601FormatStyle().parse(found.createdAt),
                !found.isCrossRepository || found.headRepositoryOwner != nil
            else { continue }
            origins[asked.url] = Origin(created: created, branch: .init(
                base: asked.reference.repository,
                head: .branch(found.headRefName, owner: found.isCrossRepository ? found.headRepositoryOwner?.login : nil)))
        }
        return origins
    }

    /// What GitHub calls these now, which a remote may have by an earlier name. Without those it did not say it of.
    func names(of repositories: Set<GitHubRepository>) async -> [GitHubRepository: GitHubRepository] {
        struct Answer: Decodable { var nameWithOwner: String }
        let asked = Array(repositories)
        let answers: [Result<Answer, GitHubError>] = await byOwner(asked.map {
            ($0.owner, .init("repository(owner: $owner, name: $name) { nameWithOwner }", ["owner": $0.owner, "name": $0.name]))
        })
        var names: [GitHubRepository: GitHubRepository] = [:]
        for (repository, answer) in zip(asked, answers) {
            guard let parts = try? answer.get().nameWithOwner.split(separator: "/"), parts.count == 2 else { continue }
            names[repository] = GitHubRepository(owner: String(parts[0]), name: String(parts[1]))
        }
        return names
    }

    /// Asks for all of them in one query, or for each owner's by themselves
    /// when one refuses: that is not the others' refusal.
    private func byOwner<Answer: Decodable>(_ parts: [(owner: String, part: GitHubClient.Part)]) async -> [Result<Answer, GitHubError>] {
        let client = client.asking(for: "Finding pull requests for branches")
        do {
            return try await client.batch(parts.map(\.part))
        } catch {
            let error = error as? GitHubError ?? .unreachable
            var answers: [Result<Answer, GitHubError>] = parts.map { _ in .failure(error) }
            let owners = Dictionary(grouping: parts.indices) { parts[$0].owner.lowercased() }
            guard case .refused = error, owners.count > 1 else { return answers }
            for indices in owners.values {
                let own: [Result<Answer, GitHubError>] = await byOwner(indices.map { parts[$0] })
                for (index, answer) in zip(indices, own) { answers[index] = answer }
            }
            return answers
        }
    }

    /// With the checks that did not fit in the answer.
    private func pull(_ found: Found?) async -> Outcome {
        do {
            return .success(try await found?.pull(with: client))
        } catch {
            return .failure(error as? GitHubError ?? .unreachable)
        }
    }

    private func part(for place: PullRequestPlace) -> (owner: String, part: GitHubClient.Part)? {
        let repository: GitHubRepository, number: Int
        switch place {
        case .url(let url):
            guard let reference = PullRequestURL(url) else { return nil }
            (repository, number) = (reference.repository, reference.number)
        case .branch(let branch):
            repository = branch.base
            switch branch.head {
            case .number(let named): number = named
            case .branch(let name, _):
                // Only which there are: with their checks, each would cost as much as thirty.
                return (repository.owner, .init(
                    """
                    repository(owner: $owner, name: $name) {
                      defaultBranchRef { name }
                      pullRequests(headRefName: $branch, first: 30, orderBy: { field: CREATED_AT, direction: DESC }) {
                        nodes { url state closedAt headRefOid isCrossRepository headRepositoryOwner { login } }
                      }
                    }
                    """, ["owner": repository.owner, "name": repository.name, "branch": name]))
            }
        }
        return (repository.owner, .init(
            "repository(owner: $owner, name: $name) { pullRequest(number: $number) { ...Pull } }",
            ["owner": repository.owner, "name": repository.name], numbers: ["number": number]))
    }

    /// A repository, with what was asked of it.
    private struct Answer: Decodable {
        struct Name: Decodable { var name: String }
        var pullRequest: Found?
        var defaultBranchRef: Name?
        var pullRequests: Nodes<Candidate>?

        /// As `gh` picks it: an open one before the others, then the newest.
        /// Unlike `gh`, it leaves out those of an older branch of the same name.
        func pick(_ branch: String, of owner: String?, for local: PullRequestBranch) -> Candidate? {
            // The default branch has no pull request of its own. `gh` still
            // gives an open one, which for a branch that only follows the
            // default one would be somebody else's.
            if owner == nil, defaultBranchRef?.name == branch { return nil }
            // Forks have branches of the same name.
            let own = (pullRequests?.all ?? []).filter { $0.isFrom(owner) }
            return own.first { $0.state == "OPEN" } ?? own.first { local.canHave(endedAt: $0.ended, commit: $0.headRefOid) }
        }
    }
}

extension GitHubError {
    /// A refusal names the owner of what was asked for, where GitHub did not.
    fileprivate func from(_ owner: String) -> GitHubError {
        if case .refused(let refusal) = self { .refused(refusal.from(owner)) } else { self }
    }
}

/// One of a branch's pull requests, with what it is picked by.
private struct Candidate: Decodable {
    struct Owner: Decodable { var login: String }
    var url: String
    var state: String
    var closedAt: String?
    var headRefOid: String?
    var isCrossRepository: Bool
    /// Nil when the fork is gone.
    var headRepositoryOwner: Owner?

    /// When it was merged or closed.
    var ended: Date? { closedAt.flatMap { try? Date.ISO8601FormatStyle().parse($0) } }

    func isFrom(_ owner: String?) -> Bool {
        guard let owner else { return !isCrossRepository }
        return isCrossRepository && headRepositoryOwner?.login.caseInsensitiveCompare(owner) == .orderedSame
    }
}

/// A list in GitHub's answer. What it holds back is null.
private struct Nodes<Element: Decodable>: Decodable {
    struct Page: Decodable {
        var hasNextPage: Bool
        var endCursor: String?
    }
    var nodes: [Element?]?
    var pageInfo: Page?

    var all: [Element] { (nodes ?? []).compactMap(\.self) }
}

/// A pull request as GitHub's API gives it.
private struct Found: Decodable {
    struct Entry: Decodable {
        struct Commit: Decodable {
            struct Rollup: Decodable { var state: String }
            var statusCheckRollup: Rollup?
        }
        var position: Int?
        var state: String?
        var headCommit: Commit?
    }
    struct Removal: Decodable {
        var id: String?
        var reason: String?
    }

    var id: String
    var number: Int
    var title: String
    var url: String
    var state: String
    var closedAt: String?
    var isDraft: Bool
    var headRefOid: String?
    var reviewDecision: String?
    var isInMergeQueue: Bool
    var mergeQueueEntry: Entry?
    var timelineItems: Nodes<Removal>?
    var commits: Nodes<LastCommit>?

    static let fragment = """
        fragment Pull on PullRequest {
        id number title url state closedAt isDraft headRefOid reviewDecision
        isInMergeQueue mergeQueueEntry { position state headCommit { statusCheckRollup { state } } }
        timelineItems(last: 1, itemTypes: [REMOVED_FROM_MERGE_QUEUE_EVENT]) {
          nodes { ... on RemovedFromMergeQueueEvent { id reason } }
        }
        \(LastCommit.fields(after: nil))
        }
        """

    /// Asks for the checks that did not fit in the answer too.
    func pull(with client: GitHubClient) async throws -> PullRequest? {
        guard let state = PullRequest.State(rawValue: state.lowercased()) else { return nil }
        var pull = PullRequest(number: number, title: title, url: url, state: state)
        pull.isDraft = isDraft
        pull.commit = headRefOid
        pull.review =
            switch reviewDecision {
            case "APPROVED": .approved
            case "CHANGES_REQUESTED": .changesRequested
            case "REVIEW_REQUIRED": .required
            default: nil
            }
        // GitHub gives one that is merged this time too.
        pull.ended = closedAt.flatMap { try? Date.ISO8601FormatStyle().parse($0) }
        pull.checks = CheckRun.taken(together: try await checks(with: client))
        // A draft cannot be in a queue.
        guard state == .open, !isDraft else { return pull }
        if isInMergeQueue {
            pull.queue = .init(
                position: mergeQueueEntry?.position, isUnmergeable: mergeQueueEntry?.state == "UNMERGEABLE",
                checks: mergeQueueEntry?.headCommit?.statusCheckRollup.map { rollup in
                    switch rollup.state {
                    case "SUCCESS": .passing
                    case "FAILURE", "ERROR": .failing
                    default: .running
                    }
                })
        }
        // Being merged counts as a removal to GitHub, and not here.
        if let last = timelineItems?.all.last, last.reason?.lowercased() != "merged" { pull.queueRemoval = last.id }
        return pull
    }

    private func checks(with client: GitHubClient) async throws -> [CheckRun] {
        struct Answer: Decodable {
            struct Node: Decodable { var commits: Nodes<LastCommit>? }
            var node: Node?
        }
        var checks = commits?.all.first?.checks
        var runs = checks?.all.map(\.run) ?? []
        while let page = checks?.pageInfo, page.hasNextPage, let cursor = page.endCursor {
            let answer: Answer = try await client.asking(for: "Updating pull requests").query(
                "query($id: ID!, $after: String!) { node(id: $id) { ... on PullRequest { \(LastCommit.fields(after: "$after")) } } }",
                ["id": id, "after": cursor])
            checks = answer.node?.commits?.all.first?.checks
            runs += checks?.all.map(\.run) ?? []
        }
        return runs
    }
}

/// The last commit of a pull request, for its checks.
private struct LastCommit: Decodable {
    struct Commit: Decodable {
        struct Rollup: Decodable { var contexts: Nodes<Check> }
        var statusCheckRollup: Rollup?
    }
    var commit: Commit

    var checks: Nodes<Check>? { commit.statusCheckRollup?.contexts }

    static func fields(after cursor: String?) -> String {
        """
        commits(last: 1) { nodes { commit { statusCheckRollup {
          contexts(first: 100\(cursor.map { ", after: \($0)" } ?? "")) {
            nodes {
              ... on CheckRun { name conclusion startedAt checkSuite { workflowRun { workflow { name } } } }
              ... on StatusContext { context state }
            }
            pageInfo { hasNextPage endCursor }
          }
        } } } }
        """
    }
}

/// A check run, or a commit status, which has a context for a name.
private struct Check: Decodable {
    struct Suite: Decodable {
        struct Run: Decodable {
            struct Workflow: Decodable { var name: String }
            var workflow: Workflow?
        }
        var workflowRun: Run?
    }
    var name: String?
    var conclusion: String?
    var startedAt: String?
    var checkSuite: Suite?
    var context: String?
    var state: String?

    var run: CheckRun {
        .init(
            workflow: checkSuite?.workflowRun?.workflow?.name ?? "", name: name ?? context ?? "", started: startedAt,
            outcome: conclusion ?? state)
    }
}
