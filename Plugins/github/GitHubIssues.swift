import Foundation
import GitHubAPI
import os
import PluginKit

/// Answers the app's questions about tickets with GitHub's issues.
struct GitHubIssues: TicketReader {
    let client: GitHubClient
    /// What the issues it read can be moved by, so that the moves of one take no question to GitHub.
    let memory: Memory
    /// Why there was no token to ask with, as the sign-in says it.
    let lack: @Sendable () -> GitHubAccess.Lack?

    init(client: GitHubClient, memory: Memory = Memory(), lack: @escaping @Sendable () -> GitHubAccess.Lack? = { nil }) {
        self.client = client.asking(for: "Reading and changing tickets")
        self.memory = memory
        self.lack = lack
    }

    /// The plugin's own, for as long as it runs.
    static let memory = Memory()

    static var handlers: [String: PluginServer.Handler] {
        @Sendable func issues(_ call: PluginServer.Call) -> GitHubIssues {
            let gitHub = GitHub.shared(call.app)
            return GitHubIssues(client: gitHub.client, memory: memory, lack: { gitHub.access.lack })
        }
        @Sendable func repository(_ params: JSON) -> GitHubRepository? {
            params["remote"]?.text.flatMap(GitHubRepository.init(remote:))
        }
        return [
            "tickets/resolve": { params, call in
                let asked = Date()
                let answer = try await issues(call).resolve(params["text"]?.text ?? "", in: repository(params))
                await GitHub.shared(call.app).tickets.found(answer, asked: asked)
                return try JSON(encoding: answer)
            },
            "tickets/ticket": { params, call in
                try JSON(encoding: await GitHub.shared(call.app).tickets.ticket(params["id"]?.text ?? ""))
            },
            "tickets/search": { params, call in
                try JSON(encoding: await issues(call).search(params["text"]?.text ?? "", in: repository(params)))
            },
            "tickets/comments": { params, call in
                try JSON(encoding: await GitHub.shared(call.app).tickets.comments(on: params["id"]?.text ?? ""))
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

    /// GitHub's statuses of issues are a preview, which may change under the plugin.
    private static let statusFields = "viewerCanSetStatus status { id name category { key } }"

    private static func fields(statuses: Bool) -> String {
        """
        __typename ... on Issue {
          id number title url state stateReason viewerCanClose viewerCanReopen issueType { name }
          repository { nameWithOwner } \(statuses ? statusFields : "")
          assignees(first: 10) { nodes { login } } labels(first: 20) { nodes { name } } milestone { title }
          comments { totalCount }
        """
    }

    /// Asks with the statuses, and without them when GitHub does not know
    /// their fields. That it does not is kept for a while, and only once the
    /// question without them was answered: the trouble may be another field.
    private func withStatuses<Answer>(_ ask: (Bool) async throws -> Answer) async throws -> Answer {
        guard memory.hasStatuses() else { return try await ask(false) }
        do {
            return try await ask(true)
        } catch GitHubError.other(let words) where words.contains("doesn't exist on type") {
            let answer = try await ask(false)
            memory.lostStatuses()
            return answer
        }
    }

    /// The ids are keys, which name their repository.
    func ticket(_ id: String) async throws -> TicketAnswer { try await find(id, in: nil) }

    /// The ticket a text names. When there is none, it says where it looked:
    /// a number may be meant for another repository than the folder's.
    func resolve(_ text: String, in repository: GitHubRepository?) async throws -> TicketAnswer {
        var answer = try await find(text, in: repository)
        if answer == TicketAnswer(), let reference = IssueReference(text, in: repository) {
            let place = "\(reference.repository.owner)/\(reference.repository.name)"
            answer.standing = TicketStanding(.ready, message: "No issue #\(reference.number) in \(place)")
        }
        return answer
    }

    /// No ticket for what is not there, what the user may not see, and a pull request.
    func find(_ text: String, in repository: GitHubRepository?) async throws -> TicketAnswer {
        guard let reference = IssueReference(text, in: repository) else { return TicketAnswer() }
        struct Answer: Decodable { var repository: Holder? }
        do {
            let answer: Answer = try await withStatuses { statuses in
                try await client.query(
                    """
                    query($owner: String!, $name: String!, $number: Int!) {
                      \(Self.question(statuses: statuses))
                    }
                    """,
                    ["owner": reference.repository.owner, "name": reference.repository.name],
                    numbers: ["number": reference.number])
            }
            return take(answer.repository)
        } catch GitHubError.notFound {
            return TicketAnswer()
        } catch let error as GitHubError {
            return TicketAnswer(standing: try standing(error, owner: reference.repository.owner))
        }
    }

    /// A repository, with the issue asked for.
    private struct Holder: Decodable {
        var issueOrPullRequest: Found?
        var planningStatuses: Issue.List<Issue.Status>?
    }

    private static func question(statuses: Bool) -> String {
        """
        repository(owner: $owner, name: $name) {
          \(statuses ? "planningStatuses(first: 50) { nodes { id name category { key } } }" : "")
          issueOrPullRequest(number: $number) { \(fields(statuses: statuses)) body } }
        }
        """
    }

    private func take(_ holder: Holder?) -> TicketAnswer {
        guard let issue = holder?.issueOrPullRequest?.issue else { return TicketAnswer() }
        let ticket = issue.ticket
        memory.keep(issue, statuses: (holder?.planningStatuses?.nodes ?? []).compactMap { $0 }, as: ticket.id)
        return TicketAnswer(ticket: ticket)
    }

    /// Twenty cost GitHub's least, one point, as one does.
    var most: Int { 20 }

    func tickets(_ ids: [String]) async throws -> [String: Result<TicketAnswer, any Error>] {
        let asked = ids.compactMap { id in IssueReference(id, in: nil).map { (id: id, reference: $0) } }
        var answers: [String: Result<TicketAnswer, any Error>] = [:]
        for id in ids { answers[id] = .success(TicketAnswer()) }
        func answer(_ error: GitHubError, _ owner: String) -> Result<TicketAnswer, any Error> {
            if error == .notFound { return .success(TicketAnswer()) }
            return Result { TicketAnswer(standing: try standing(error, owner: owner)) }
        }
        do {
            let found: [Result<Holder, GitHubError>] = try await withStatuses { statuses in
                try await client.batch(asked.map {
                    .init(
                        Self.question(statuses: statuses),
                        ["owner": $0.reference.repository.owner, "name": $0.reference.repository.name],
                        numbers: ["number": $0.reference.number])
                })
            }
            for (one, result) in zip(asked, found) {
                switch result {
                case .success(let holder): answers[one.id] = .success(take(holder))
                case .failure(let error): answers[one.id] = answer(error, one.reference.repository.owner)
                }
            }
        } catch GitHubError.refused {
            // Of several owners, it is not known whose refusal it is.
            // It is thrown only for those, so this ends with each by itself.
            for (_, some) in Dictionary(grouping: asked, by: { $0.reference.repository.owner.lowercased() }) {
                answers.merge(try await tickets(some.map(\.id))) { $1 }
            }
        } catch let error as GitHubError {
            for one in asked { answers[one.id] = answer(error, one.reference.repository.owner) }
        }
        return answers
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
            let answer: Answer = try await withStatuses { statuses in
                try await client.query(
                    """
                    query($text: String!) { search(type: ISSUE, first: 20, query: $text) { nodes { \(Self.fields(statuses: statuses)) } } } }
                    """,
                    ["text": "is:issue \(place) \(text)"],
                    // Of several repositories, some may be closed to the app.
                    takesPart: repository == nil)
            }
            return TicketResults(tickets: (answer.search.nodes ?? []).compactMap { $0?.issue?.ticket })
        } catch GitHubError.notFound {
            return TicketResults()
        } catch let error as GitHubError {
            return TicketResults(standing: try standing(error, owner: repository?.owner))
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
            return TicketComments(standing: try standing(error, owner: reference.repository.owner))
        }
    }

    // MARK: Changing

    /// What an issue can be moved by, as GitHub gave it when the issue was last read.
    struct Known: Sendable {
        var id: String
        var repository: String
        var isClosed: Bool
        /// The id of its status; nil where GitHub gives issues none.
        var status: String?
        var maySetStatus: Bool
        var mayClose: Bool
        var mayReopen: Bool
        /// Those of its repository.
        var statuses: [Issue.Status]
    }

    /// Keeps what the last reading of each issue said. A move is checked by
    /// GitHub itself, so what is kept only decides what is offered.
    final class Memory: Sendable {
        private let issues = OSAllocatedUnfairLock(initialState: [String: Known]())
        private static let limit = 500
        /// When GitHub last did not know the fields of the statuses.
        private let statusesLost = OSAllocatedUnfairLock<Date?>(initialState: nil)
        /// How long that is taken to be so still. They are a preview, which
        /// another user may have, and which may come back.
        static let statusesDelay: TimeInterval = 3600

        func hasStatuses(at date: Date = Date()) -> Bool {
            statusesLost.withLock { lost in lost.map { date.timeIntervalSince($0) >= Self.statusesDelay } ?? true }
        }

        func lostStatuses(at date: Date = Date()) { statusesLost.withLock { $0 = date } }

        fileprivate func keep(_ issue: Issue, statuses: [Issue.Status], as ticket: String) {
            guard let id = issue.id else { return }
            let known = Known(
                id: id, repository: issue.repository.nameWithOwner, isClosed: issue.isClosed, status: issue.status?.id,
                maySetStatus: issue.viewerCanSetStatus ?? false, mayClose: issue.viewerCanClose ?? true,
                mayReopen: issue.viewerCanReopen ?? true, statuses: statuses)
            issues.withLock {
                if $0.count >= Self.limit { $0.removeAll() }
                $0[ticket.lowercased()] = known
            }
        }

        fileprivate func known(_ ticket: String) -> Known? { issues.withLock { $0[ticket.lowercased()] } }
        fileprivate func forget(_ ticket: String) { issues.withLock { $0[ticket.lowercased()] = nil } }
    }

    private enum Lookup {
        case known(Known)
        /// It is not there, or no issue.
        case gone
        case blocked(TicketStanding)
    }

    /// What is kept of an issue; read from GitHub when nothing is.
    private func look(_ ticket: String) async throws -> Lookup {
        if let known = memory.known(ticket) { return .known(known) }
        let answer = try await find(ticket, in: nil)
        if let standing = answer.standing { return .blocked(standing) }
        guard let id = answer.ticket?.id, let known = memory.known(id) else { return .gone }
        return .known(known)
    }

    /// The moves GitHub has for an issue without a status. Its id is the one in `move`'s question.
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

    /// A move to a status has its id after this.
    private static let toStatus = "status."
    private static let noSuchMove = TicketChange(.refused, message: "GitHub has no such move for this issue.")
    private static let gone = TicketChange(.refused, message: "This issue is not there anymore, or you may not change it.")

    /// Every other status of the repository, or closing and reopening where
    /// issues have no status. None for who may not make them. Answered from
    /// what the issue's last reading said.
    func moves(of id: String) async throws -> TicketMoves {
        let issue: Known
        switch try await look(id) {
        case .known(let known): issue = known
        case .gone: return TicketMoves()
        case .blocked(let standing): return TicketMoves(standing: standing)
        }
        if let status = issue.status, !issue.statuses.isEmpty {
            guard issue.maySetStatus else { return TicketMoves() }
            return TicketMoves(
                moves: issue.statuses.filter { $0.id != status }.map {
                    // GitHub asks which issue it is a duplicate of.
                    TicketMove(
                        id: Self.toStatus + $0.id, name: $0.name, status: $0.ticketStatus(isClosed: false),
                        asksForMore: $0.isDuplicate ? true : nil)
                })
        }
        if issue.isClosed {
            guard issue.mayReopen else { return TicketMoves() }
            return TicketMoves(moves: [
                .init(id: Move.reopen.rawValue, name: "Reopen", status: .init(name: "Open", category: .toDo))
            ])
        }
        guard issue.mayClose else { return TicketMoves() }
        return TicketMoves(moves: [
            .init(id: Move.completed.rawValue, name: "Close as completed", status: .init(name: "Closed", category: .done)),
            .init(
                id: Move.notPlanned.rawValue, name: "Close as not planned",
                status: .init(name: "Closed as not planned", category: .done)),
            .init(
                id: Move.duplicate.rawValue, name: "Close as duplicate",
                status: .init(name: "Closed as duplicate", category: .done), asksForMore: true),
        ])
    }

    func move(_ id: String, by move: String) async throws -> TicketChange {
        let issue: Known
        switch try await look(id) {
        case .known(let known): issue = known
        case .gone: return Self.gone
        case .blocked(let standing): return TicketChange(.refused, message: standing.message, standing: standing)
        }
        let owner = String(issue.repository.prefix { $0 != "/" })
        // Whatever comes of it, the issue is read afresh before another move.
        defer { memory.forget(id) }
        if move.hasPrefix(Self.toStatus) {
            guard let status = issue.statuses.first(where: { Self.toStatus + $0.id == move }), !status.isDuplicate else {
                return Self.noSuchMove
            }
            guard status.id != issue.status else {
                return TicketChange(.refused, message: "This issue is \(status.name) already.")
            }
            return try await change(
                "mutation($id: ID!, $status: ID!) { setIssueStatus(input: {issueId: $id, statusId: $status}) { clientMutationId } }",
                ["id": issue.id, "status": status.id], owner: owner)
        }
        guard let move = Move(rawValue: move), move != .duplicate else { return Self.noSuchMove }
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
        let issue: Known
        switch try await look(id) {
        case .known(let known): issue = known
        case .gone: return Self.gone
        case .blocked(let standing): return TicketChange(.refused, message: standing.message, standing: standing)
        }
        return try await change(
            "mutation($id: ID!, $body: String!) { addComment(input: {subjectId: $id, body: $body}) { clientMutationId } }",
            ["id": issue.id, "body": body], owner: String(issue.repository.prefix { $0 != "/" }))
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
            return try refusal(error, owner: owner)
        }
    }

    /// Why nothing was changed. Throws what the user can do nothing about.
    private func refusal(_ error: GitHubError, owner: String) throws -> TicketChange {
        switch error {
        case .notFound:
            return Self.gone
        case .other(let words):
            return TicketChange(.refused, message: "GitHub answered: \(words)")
        case .signedOut, .limited, .unreachable, .refused:
            let standing = try self.standing(error, owner: owner)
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
            return try standing(error, owner: repository?.owner)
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

    struct Issue: Decodable {
        /// One of GitHub's statuses of issues, which a repository has a list of.
        struct Status: Decodable, Sendable {
            struct Category: Decodable, Sendable { var key: String }
            var id: String
            var name: String
            var category: Category?

            var isDuplicate: Bool { category?.key == "duplicate" }

            /// Under GitHub's own name. What closes an issue is over, whether done or not.
            func ticketStatus(isClosed: Bool) -> Ticket.Status {
                let category: Ticket.Status.Category =
                    switch self.category?.key {
                    case "backlog", "planned": .toDo
                    case "started": .inProgress
                    case "completed", "not_planned", "duplicate": .done
                    default: isClosed ? .done : .toDo
                    }
                return Ticket.Status(name: name, category: category)
            }
        }

        struct Name: Decodable { var name: String }
        struct User: Decodable { var login: String }
        struct Title: Decodable { var title: String }
        struct Repository: Decodable { var nameWithOwner: String }
        struct Count: Decodable { var totalCount: Int }
        struct List<Element: Decodable>: Decodable { var nodes: [Element?]? }

        /// What GitHub changes it by.
        var id: String?
        var number: Int
        var title: String
        var url: String
        var state: String
        var stateReason: String?
        var viewerCanClose: Bool?
        var viewerCanReopen: Bool?
        var viewerCanSetStatus: Bool?
        var status: Status?

        var isClosed: Bool { state == "CLOSED" }
        var issueType: Name?
        var repository: Repository
        var assignees: List<User>?
        var labels: List<Name>?
        var milestone: Title?
        var comments: Count?
        var body: String?

        var ticket: Ticket {
            let key = "\(repository.nameWithOwner)#\(number)"
            let people = (assignees?.nodes ?? []).compactMap { $0?.login }.joined(separator: ", ")
            let labels = (labels?.nodes ?? []).compactMap { $0?.name }.joined(separator: ", ")
            var extra: [Ticket.Detail] = []
            if !labels.isEmpty { extra.append(.init(label: "Labels", value: labels)) }
            if let milestone { extra.append(.init(label: "Milestone", value: milestone.title)) }
            return Ticket(
                id: key, key: key, title: title, url: url, status: ticketStatus, type: issueType?.name,
                assignee: people.isEmpty ? nil : .init(name: people),
                description: body.flatMap { $0.isEmpty ? nil : $0 }, extra: extra.isEmpty ? nil : extra,
                unavailable: unavailable, commentCount: comments?.totalCount)
        }

        /// GitHub says whether the user may move it.
        private var unavailable: [String: String]? {
            let place = repository.nameWithOwner
            if status != nil {
                guard viewerCanSetStatus == false else { return nil }
                return ["status.change": "You may not change the status of issues in \(place)."]
            }
            guard (isClosed ? viewerCanReopen : viewerCanClose) == false else { return nil }
            return ["status.change": "You may not \(isClosed ? "reopen" : "close") issues in \(place)."]
        }

        private var ticketStatus: Ticket.Status {
            if let status { return status.ticketStatus(isClosed: isClosed) }
            guard isClosed else { return .init(name: "Open", category: .toDo) }
            return switch stateReason {
            case "NOT_PLANNED": .init(name: "Closed as not planned", category: .done)
            case "DUPLICATE": .init(name: "Closed as duplicate", category: .done)
            default: .init(name: "Closed", category: .done)
            }
        }
    }

    // MARK: What stands in the way

    /// Throws what the user can do nothing about. A limit says how long GitHub
    /// is not asked, for the app to wait as long.
    private func standing(_ error: GitHubError, owner: String?) throws -> TicketStanding {
        switch error {
        case .signedOut:
            // Why, where the plugin knows; the command to run has no place in a ticket's standing.
            let lack = lack()
            return TicketStanding(
                .signedOut,
                message: lack.flatMap { $0.command == nil ? $0.message : nil }
                    ?? "TTYrant is not signed in to GitHub. Sign in on the Accounts page in Settings.")
        case .limited:
            return TicketStanding(
                .unreachable, message: "GitHub was asked too much in a short time. TTYrant can try again later.",
                retryAfter: client.budget?.pause().map { max($0.timeIntervalSinceNow, 1) })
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
