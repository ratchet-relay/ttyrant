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
            "tickets/standing": { params, call in
                try JSON(encoding: await issues(call).standing(in: repository(params)))
            },
        ]
    }

    // MARK: Asking

    private static let fields = """
        __typename ... on Issue {
          number title url state stateReason issueType { name } repository { nameWithOwner }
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
                description: body.flatMap { $0.isEmpty ? nil : $0 }, extra: extra.isEmpty ? nil : extra)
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
            let organization = refusal.organization ?? owner ?? "the organization"
            let app = refusal.isGitHubCLI ? "the GitHub CLI" : "TTYrant"
            let reason = refusal.isGitHubCLI ? " TTYrant uses its sign-in." : ""
            let message =
                switch refusal.reason {
                case .approval: "An owner of \(organization) has to approve \(app) on GitHub. You can ask for it there."
                case .singleSignOn: "\(organization) uses single sign-on. Give \(app) access to it on GitHub."
                }
            return TicketStanding(.notAuthorized, message: message + reason, url: refusal.page?.absoluteString)
        case .notFound:
            return TicketStanding(.ready)
        case .other(let words):
            throw PluginServer.Refusal("GitHub answered: \(words)")
        }
    }
}
