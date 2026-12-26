import Foundation
import GitHubAPI

/// Asking GitHub.
extension PullRequest {
    /// How a pull request stands now, by its URL: no working tree is needed,
    /// so one gone since is still found. Nil when it is not there, or not for
    /// the user to see. Throws a `GitHubError` when GitHub did not say.
    public static func find(url: String, with client: GitHubClient) async throws -> PullRequest? {
        guard let match = url.wholeMatch(of: /https:\/\/github\.com\/([A-Za-z0-9_.-]+)\/([A-Za-z0-9_.-]+)\/pull\/([0-9]+)/),
            let number = Int(match.3)
        else { return nil }
        return try await find(number, in: GitHubRepository(owner: String(match.1), name: String(match.2)), with: client)
    }

    /// A branch's pull request. Nil when it has none, and when it is not
    /// certain which repository and branch on GitHub are meant. Runs git
    /// first, blocking. Throws a `GitHubError` when GitHub did not say.
    public static func find(branch: String, in directory: String, with client: GitHubClient) async throws -> PullRequest? {
        guard let place = PullRequestBranch(branch, in: directory) else { return nil }
        switch place.head {
        case .number(let number): return try await find(number, in: place.base, with: client)
        case .branch(let name, let owner): return try await find(name, of: owner, in: place.base, with: client)
        }
    }

    private static func find(_ number: Int, in repository: GitHubRepository, with client: GitHubClient) async throws -> PullRequest? {
        struct Answer: Decodable {
            struct Repository: Decodable { var pullRequest: Found? }
            var repository: Repository?
        }
        do {
            let answer: Answer = try await client.query(
                """
                query($owner: String!, $name: String!, $number: Int!) {
                  repository(owner: $owner, name: $name) { pullRequest(number: $number) { \(Found.fields) } }
                }
                """,
                ["owner": repository.owner, "name": repository.name], numbers: ["number": number])
            return try await answer.repository?.pullRequest?.pull(with: client)
        } catch GitHubError.notFound {
            return nil
        } catch GitHubError.refused(let refusal) {
            throw GitHubError.refused(refusal.from(repository.owner))
        }
    }

    /// As `gh` picks it: an open one before the others, then the newest.
    private static func find(
        _ branch: String, of owner: String?, in repository: GitHubRepository, with client: GitHubClient
    ) async throws -> PullRequest? {
        struct Answer: Decodable {
            struct Name: Decodable { var name: String }
            struct Repository: Decodable {
                var defaultBranchRef: Name?
                var pullRequests: Nodes<Found>
            }
            var repository: Repository?
        }
        do {
            let answer: Answer = try await client.query(
                """
                query($owner: String!, $name: String!, $branch: String!) {
                  repository(owner: $owner, name: $name) {
                    defaultBranchRef { name }
                    pullRequests(headRefName: $branch, first: 30, orderBy: { field: CREATED_AT, direction: DESC }) {
                      nodes { \(Found.fields) }
                    }
                  }
                }
                """,
                ["owner": repository.owner, "name": repository.name, "branch": branch])
            guard let there = answer.repository else { return nil }
            // The default branch has no pull request of its own. `gh` still
            // gives an open one, which for a branch that only follows the
            // default one would be somebody else's.
            if owner == nil, there.defaultBranchRef?.name == branch { return nil }
            // Forks have branches of the same name.
            let own = there.pullRequests.all.filter { $0.isFrom(owner) }
            return try await (own.first { $0.state == State.open.rawValue } ?? own.first)?.pull(with: client)
        } catch GitHubError.notFound {
            return nil
        } catch GitHubError.refused(let refusal) {
            throw GitHubError.refused(refusal.from(repository.owner))
        }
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
    struct Owner: Decodable { var login: String }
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
    var isCrossRepository: Bool
    /// Nil when the fork is gone.
    var headRepositoryOwner: Owner?
    var isInMergeQueue: Bool
    var mergeQueueEntry: Entry?
    var timelineItems: Nodes<Removal>?
    var commits: Nodes<LastCommit>?

    static let fields = """
        id number title url state closedAt isDraft headRefOid reviewDecision
        isCrossRepository headRepositoryOwner { login }
        isInMergeQueue mergeQueueEntry { position state headCommit { statusCheckRollup { state } } }
        timelineItems(last: 1, itemTypes: [REMOVED_FROM_MERGE_QUEUE_EVENT]) {
          nodes { ... on RemovedFromMergeQueueEvent { id reason } }
        }
        \(LastCommit.fields(after: nil))
        """

    func isFrom(_ owner: String?) -> Bool {
        guard let owner else { return !isCrossRepository }
        return isCrossRepository && headRepositoryOwner?.login.caseInsensitiveCompare(owner) == .orderedSame
    }

    /// Asks for the checks that did not fit in the answer too.
    func pull(with client: GitHubClient) async throws -> PullRequest? {
        guard let state = PullRequest.State(rawValue: state) else { return nil }
        var pull = PullRequest(number: number, title: title, url: url, state: state)
        pull.isDraft = isDraft
        pull.commit = headRefOid
        pull.review = reviewDecision
        // GitHub gives one that is merged this time too.
        pull.ended = closedAt.flatMap { try? Date.ISO8601FormatStyle().parse($0) }
        pull.checks = PullRequest.checks(try await checks(with: client))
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

    private func checks(with client: GitHubClient) async throws -> [PullRequest.CheckRun] {
        struct Answer: Decodable {
            struct Node: Decodable { var commits: Nodes<LastCommit>? }
            var node: Node?
        }
        var checks = commits?.all.first?.checks
        var runs = checks?.all.map(\.run) ?? []
        while let page = checks?.pageInfo, page.hasNextPage, let cursor = page.endCursor {
            let answer: Answer = try await client.query(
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

    var run: PullRequest.CheckRun {
        .init(
            workflow: checkSuite?.workflowRun?.workflow?.name ?? "", name: name ?? context ?? "", started: startedAt,
            outcome: conclusion ?? state)
    }
}
