import Foundation
import GitHubAPI
import PluginKit

/// Answers the app's questions about tickets with GitHub's issues.
struct GitHubIssues: Sendable {
    let client: GitHubClient

    static var handlers: [String: PluginServer.Handler] {
        @Sendable func issues(_ call: PluginServer.Call) -> GitHubIssues {
            GitHubIssues(client: GitHubClient(
                    token: { call.token(for: "github") }, fallback: { call.fallbackToken(for: "github") }))
        }
        @Sendable func repository(_ params: JSON) -> GitHubRepository? {
            params["remote"]?.text.flatMap(GitHubRepository.init(remote:))
        }
        return [
            "tickets/resolve": { params, call in
                try JSON(encoding: await issues(call).find(params["text"]?.text ?? "", in: repository(params)))
            },
            // The ids are keys, which name their repository.
            "tickets/ticket": { params, call in
                try JSON(encoding: await issues(call).find(params["id"]?.text ?? "", in: nil))
            },
            "tickets/search": { params, call in
                try JSON(encoding: await issues(call).search(params["text"]?.text ?? "", in: repository(params)))
            },
            "tickets/comments": { params, call in
                try JSON(encoding: await issues(call).comments(on: params["id"]?.text ?? ""))
            },
            "tickets/moves": { params, call in
                try JSON(encoding: await issues(call).moves(of: params["id"]?.text ?? ""))
            },
            "tickets/move": { params, call in
                try JSON(encoding: await issues(call).move(params["id"]?.text ?? "", by: params["move"]?.text ?? ""))
            },
            "tickets/addComment": { params, call in
                try JSON(
                    encoding: await issues(call).addComment(
                        params["body"]?.text ?? "", to: params["id"]?.text ?? "", under: params["parent"]?.text))
            },
            "tickets/standing": { params, call in
                try JSON(encoding: await issues(call).standing(in: repository(params)))
            },
        ]
    }

    // MARK: Asking

    private static let fields = """
        __typename ... on Issue {
          number title url state stateReason viewerCanClose viewerCanReopen issueType { name }
          repository { nameWithOwner }
          assignees(first: 10) { nodes { login } } labels(first: 20) { nodes { name } } milestone { title }
        """

    /// No ticket for what is not there, what the user may not see, and a pull request.
    func find(_ text: String, in repository: GitHubRepository?) async throws -> TicketAnswer {
        guard let reference = IssueReference(text, in: repository) else { return TicketAnswer() }
        struct Answer: Decodable {
            struct Repository: Decodable { var issueOrPullRequest: Found? }
            var repository: Repository?
        }
        do {
            let answer: Answer = try await client.query(
                """
                query($owner: String!, $name: String!, $number: Int!) {
                  repository(owner: $owner, name: $name) { issueOrPullRequest(number: $number) { \(Self.fields) body } } }
                }
                """,
                ["owner": reference.repository.owner, "name": reference.repository.name],
                numbers: ["number": reference.number])
            return TicketAnswer(ticket: answer.repository?.issueOrPullRequest?.issue?.ticket)
        } catch GitHubError.notFound {
            return TicketAnswer()
        } catch let error as GitHubError {
            return TicketAnswer(standing: try Self.standing(error, owner: reference.repository.owner))
        }
    }

    /// Without a repository, only among the issues that have to do with the
    /// user: all of GitHub is no help.
    func search(_ text: String, in repository: GitHubRepository?) async throws -> TicketResults {
        struct Answer: Decodable {
            struct Search: Decodable { var nodes: [Found?]? }
            var search: Search
        }
        let place = repository.map { "repo:\($0.owner)/\($0.name)" } ?? "involves:@me"
        do {
            let answer: Answer = try await client.query(
                "query($text: String!) { search(type: ISSUE, first: 20, query: $text) { nodes { \(Self.fields) } } } }",
                ["text": "is:issue \(place) \(text)"],
                // Of several repositories, some may be closed to the app.
                takesPart: repository == nil)
            return TicketResults(tickets: (answer.search.nodes ?? []).compactMap { $0?.issue?.ticket })
        } catch GitHubError.notFound {
            return TicketResults()
        } catch let error as GitHubError {
            return TicketResults(standing: try Self.standing(error, owner: repository?.owner))
        }
    }

    /// The latest hundred, which is as many as GitHub gives at once.
    func comments(on id: String) async throws -> TicketComments {
        guard let reference = IssueReference(id, in: nil) else { return TicketComments() }
        struct Answer: Decodable {
            struct Repository: Decodable { var issue: Issue? }
            struct Issue: Decodable { var comments: Comments }
            struct Comments: Decodable {
                var totalCount: Int
                var nodes: [Comment?]?
            }
            struct Comment: Decodable {
                struct Author: Decodable { var login: String }
                var id: String
                var body: String
                var createdAt: String
                var url: String
                var isMinimized: Bool
                /// Nil when the account is gone.
                var author: Author?
            }
            var repository: Repository?
        }
        do {
            let answer: Answer = try await client.query(
                """
                query($owner: String!, $name: String!, $number: Int!) {
                  repository(owner: $owner, name: $name) { issue(number: $number) { comments(last: 100) {
                    totalCount nodes { id body createdAt url isMinimized author { login } }
                  } } }
                }
                """,
                ["owner": reference.repository.owner, "name": reference.repository.name],
                numbers: ["number": reference.number])
            guard let found = answer.repository?.issue?.comments else { return TicketComments() }
            // Those somebody hid, such as spam, are hidden on GitHub too.
            let comments = (found.nodes ?? []).compactMap { $0 }.filter { !$0.isMinimized }.map {
                TicketComment(
                    id: $0.id, author: .init(name: $0.author?.login ?? "ghost"), body: $0.body, created: $0.createdAt,
                    url: $0.url)
            }
            let omitted = found.totalCount - comments.count
            return TicketComments(comments: comments, omitted: omitted > 0 ? omitted : nil)
        } catch GitHubError.notFound {
            return TicketComments()
        } catch let error as GitHubError {
            return TicketComments(standing: try Self.standing(error, owner: reference.repository.owner))
        }
    }

    // MARK: Changing

    /// The moves GitHub has for an issue. Its id is the one in `move`'s question.
    private enum Move: String {
        case completed = "close.completed"
        case notPlanned = "close.not_planned"
        case duplicate = "close.duplicate"
        case reopen

        /// What GitHub calls the reason, for those that close with one alone.
        var reason: String? {
            switch self {
            case .completed: "COMPLETED"
            case .notPlanned: "NOT_PLANNED"
            case .duplicate, .reopen: nil
            }
        }
    }

    /// An issue as it is now, with what GitHub changes it by.
    private struct Now: Decodable {
        var id: String
        var state: String
        var viewerCanClose: Bool
        var viewerCanReopen: Bool

        var isClosed: Bool { state == "CLOSED" }
    }

    /// Nil when it is not there. Throws a `GitHubError`.
    private func now(_ reference: IssueReference) async throws -> Now? {
        struct Answer: Decodable {
            struct Repository: Decodable { var issue: Now? }
            var repository: Repository?
        }
        let answer: Answer = try await client.query(
            """
            query($owner: String!, $name: String!, $number: Int!) {
              repository(owner: $owner, name: $name) { issue(number: $number) { id state viewerCanClose viewerCanReopen } }
            }
            """,
            ["owner": reference.repository.owner, "name": reference.repository.name],
            numbers: ["number": reference.number])
        return answer.repository?.issue
    }

    /// Closing in three ways from open, and reopening from closed. None for
    /// who may not make them.
    func moves(of id: String) async throws -> TicketMoves {
        guard let reference = IssueReference(id, in: nil) else { return TicketMoves() }
        do {
            guard let issue = try await now(reference) else { return TicketMoves() }
            if issue.isClosed {
                guard issue.viewerCanReopen else { return TicketMoves() }
                return TicketMoves(moves: [
                    .init(id: Move.reopen.rawValue, name: "Reopen", status: .init(name: "Open", category: .toDo))
                ])
            }
            guard issue.viewerCanClose else { return TicketMoves() }
            return TicketMoves(moves: [
                .init(id: Move.completed.rawValue, name: "Close as completed", status: .init(name: "Closed", category: .done)),
                .init(
                    id: Move.notPlanned.rawValue, name: "Close as not planned",
                    status: .init(name: "Closed as not planned", category: .done)),
                // GitHub asks which issue it is a duplicate of.
                .init(
                    id: Move.duplicate.rawValue, name: "Close as duplicate",
                    status: .init(name: "Closed as duplicate", category: .done), asksForMore: true),
            ])
        } catch GitHubError.notFound {
            return TicketMoves()
        } catch let error as GitHubError {
            return TicketMoves(standing: try Self.standing(error, owner: reference.repository.owner))
        }
    }

    func move(_ id: String, by move: String) async throws -> TicketChange {
        guard let reference = IssueReference(id, in: nil), let move = Move(rawValue: move), move != .duplicate else {
            return TicketChange(.refused, message: "GitHub has no such move for this issue.")
        }
        let owner = reference.repository.owner
        let issue: Now
        do {
            guard let found = try await now(reference) else { return try Self.refusal(.notFound, owner: owner) }
            issue = found
        } catch let error as GitHubError {
            return try Self.refusal(error, owner: owner)
        }
        guard issue.isClosed == (move == .reopen) else {
            return TicketChange(.refused, message: issue.isClosed ? "This issue is closed already." : "This issue is open already.")
        }
        guard let reason = move.reason else {
            return try await change(
                "mutation($id: ID!) { reopenIssue(input: {issueId: $id}) { clientMutationId } }", ["id": issue.id],
                owner: owner)
        }
        return try await change(
            """
            mutation($id: ID!, $reason: IssueClosedStateReason!) {
              closeIssue(input: {issueId: $id, stateReason: $reason}) { clientMutationId }
            }
            """,
            ["id": issue.id, "reason": reason], owner: owner)
    }

    /// GitHub's issue comments have no replies, so none is added in place of one.
    func addComment(_ body: String, to id: String, under parent: String?) async throws -> TicketChange {
        guard parent == nil else { return TicketChange(.refused, message: "A comment on a GitHub issue cannot be replied to.") }
        guard let reference = IssueReference(id, in: nil) else {
            return TicketChange(.refused, message: "GitHub has no such issue.")
        }
        let owner = reference.repository.owner
        let issue: Now
        do {
            guard let found = try await now(reference) else { return try Self.refusal(.notFound, owner: owner) }
            issue = found
        } catch let error as GitHubError {
            return try Self.refusal(error, owner: owner)
        }
        return try await change(
            "mutation($id: ID!, $body: String!) { addComment(input: {subjectId: $id, body: $body}) { clientMutationId } }",
            ["id": issue.id, "body": body], owner: owner)
    }

    /// Asks GitHub for a change, once. When no answer came, it may have gone through.
    private func change(_ mutation: String, _ variables: [String: String], owner: String) async throws -> TicketChange {
        struct Answer: Decodable {}
        do {
            let _: Answer = try await client.query(mutation, variables)
            return TicketChange(.done)
        } catch GitHubError.unreachable {
            return TicketChange(.unknown, message: "GitHub did not answer.")
        } catch let error as GitHubError {
            return try Self.refusal(error, owner: owner)
        }
    }

    /// Why nothing was changed. Throws what the user can do nothing about.
    private static func refusal(_ error: GitHubError, owner: String) throws -> TicketChange {
        switch error {
        case .notFound:
            return TicketChange(.refused, message: "This issue is not there anymore, or you may not change it.")
        case .other(let words):
            return TicketChange(.refused, message: "GitHub answered: \(words)")
        case .signedOut, .limited, .unreachable, .refused:
            let standing = try standing(error, owner: owner)
            return TicketChange(.refused, message: standing.message, standing: standing)
        }
    }

    func standing(in repository: GitHubRepository?) async throws -> TicketStanding {
        struct Answer: Decodable {}
        do {
            if let repository {
                let _: Answer = try await client.query(
                    "query($owner: String!, $name: String!) { repository(owner: $owner, name: $name) { id } }",
                    ["owner": repository.owner, "name": repository.name])
            } else {
                let _: Answer = try await client.query("{ viewer { login } }")
            }
            return TicketStanding(.ready)
        } catch GitHubError.notFound {
            // GitHub answers, and the user is signed in.
            return TicketStanding(.ready)
        } catch let error as GitHubError {
            return try Self.standing(error, owner: repository?.owner)
        }
    }

    // MARK: What GitHub answers

    /// What was found: an issue, or something else that shares its numbers.
    private struct Found: Decodable {
        var issue: Issue?

        private enum Key: String, CodingKey { case type = "__typename" }

        init(from decoder: any Decoder) throws {
            let type = try decoder.container(keyedBy: Key.self).decode(String.self, forKey: .type)
            issue = type == "Issue" ? try Issue(from: decoder) : nil
        }
    }

    private struct Issue: Decodable {
        struct Name: Decodable { var name: String }
        struct User: Decodable { var login: String }
        struct Title: Decodable { var title: String }
        struct Repository: Decodable { var nameWithOwner: String }
        struct List<Element: Decodable>: Decodable { var nodes: [Element?]? }

        var number: Int
        var title: String
        var url: String
        var state: String
        var stateReason: String?
        var viewerCanClose: Bool?
        var viewerCanReopen: Bool?
        var issueType: Name?
        var repository: Repository
        var assignees: List<User>?
        var labels: List<Name>?
        var milestone: Title?
        var body: String?

        var ticket: Ticket {
            let key = "\(repository.nameWithOwner)#\(number)"
            let people = (assignees?.nodes ?? []).compactMap { $0?.login }.joined(separator: ", ")
            let labels = (labels?.nodes ?? []).compactMap { $0?.name }.joined(separator: ", ")
            var extra: [Ticket.Detail] = []
            if !labels.isEmpty { extra.append(.init(label: "Labels", value: labels)) }
            if let milestone { extra.append(.init(label: "Milestone", value: milestone.title)) }
            return Ticket(
                id: key, key: key, title: title, url: url, status: status, type: issueType?.name,
                assignee: people.isEmpty ? nil : .init(name: people),
                description: body.flatMap { $0.isEmpty ? nil : $0 }, extra: extra.isEmpty ? nil : extra,
                unavailable: unavailable)
        }

        /// GitHub says whether the user may close it, or reopen it.
        private var unavailable: [String: String]? {
            let isClosed = state == "CLOSED"
            guard (isClosed ? viewerCanReopen : viewerCanClose) == false else { return nil }
            return ["status.change": "You may not \(isClosed ? "reopen" : "close") issues in \(repository.nameWithOwner)."]
        }

        private var status: Ticket.Status {
            guard state == "CLOSED" else { return .init(name: "Open", category: .toDo) }
            return switch stateReason {
            case "NOT_PLANNED": .init(name: "Closed as not planned", category: .done)
            case "DUPLICATE": .init(name: "Closed as duplicate", category: .done)
            default: .init(name: "Closed", category: .done)
            }
        }
    }

    // MARK: What stands in the way

    /// Throws what the user can do nothing about.
    private static func standing(_ error: GitHubError, owner: String?) throws -> TicketStanding {
        switch error {
        case .signedOut:
            return TicketStanding(.signedOut, message: "TTYrant is not signed in to GitHub. Sign in on the Accounts page in Settings.")
        case .limited:
            return TicketStanding(.unreachable, message: "GitHub was asked too much in a short time. TTYrant can try again later.")
        case .unreachable:
            return TicketStanding(.unreachable, message: "GitHub could not be reached.")
        case .refused(let refusal):
            return TicketStanding(.notAuthorized, message: refusal.from(owner).message, url: refusal.page?.absoluteString)
        case .notFound:
            return TicketStanding(.ready)
        case .other(let words):
            throw PluginServer.Refusal("GitHub answered: \(words)")
        }
    }
}
