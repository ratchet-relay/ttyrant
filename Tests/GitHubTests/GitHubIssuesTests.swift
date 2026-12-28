import FakeGitHubAPI
import Foundation
import GitHubAPI
import os
import PluginKit
import Testing
@testable import github

/// The answers are as GitHub gave them on 2026-12-24, but for the refusals of organizations.
@Suite(.timeLimit(.minutes(1))) struct GitHubIssuesTests {
    private let app = GitHubRepository(owner: "octo", name: "app")

    private static var issue: String {
        """
        {"__typename":"Issue","number":12,"title":"Login fails","url":"https://github.com/octo/app/issues/12",
        "state":"OPEN","stateReason":null,"issueType":null,"repository":{"nameWithOwner":"octo/app"},
        "assignees":{"nodes":[]},"labels":{"nodes":[]},"milestone":null}
        """
    }

    private static func found(_ thing: String) -> String {
        "{\"data\":{\"repository\":{\"issueOrPullRequest\":\(thing)}}}"
    }

    private static func failure(_ type: String, _ message: String, data: String = "{\"repository\":null}") -> String {
        "{\"data\":\(data),\"errors\":[{\"type\":\"\(type)\",\"path\":[\"repository\"],\"message\":\"\(message)\"}]}"
    }

    private static let restricted =
        "Although you appear to have the correct authorization credentials, the `octo` organization has enabled OAuth App access restrictions, meaning that data access to third-parties is limited."
    private static let singleSignOn =
        "Resource protected by organization SAML enforcement. You must grant your OAuth token access to this organization."

    // MARK: Finding

    @Test func anIssueIsATicket() async throws {
        let full = """
            {"__typename":"Issue","number":12,"title":"Login fails","url":"https://github.com/octo/app/issues/12",
            "state":"CLOSED","stateReason":"NOT_PLANNED","issueType":{"name":"Bug"},"body":"It **fails**.",
            "repository":{"nameWithOwner":"octo/app"},"assignees":{"nodes":[{"login":"dana"},{"login":"sam"}]},
            "labels":{"nodes":[{"name":"bug"},{"name":"ui"}]},"milestone":{"title":"1.0"},
            "comments":{"totalCount":3}}
            """
        let gitHub = FakeGitHub(Self.found(full))
        let answer = try await GitHubIssues(client: gitHub.client()).find("#12", in: app)
        #expect(
            answer.ticket
                == Ticket(
                    id: "octo/app#12", key: "octo/app#12", title: "Login fails", url: "https://github.com/octo/app/issues/12",
                    status: .init(name: "Closed as not planned", category: .done), type: "Bug",
                    assignee: .init(name: "dana, sam"), description: "It **fails**.",
                    extra: [.init(label: "Labels", value: "bug, ui"), .init(label: "Milestone", value: "1.0")],
                    commentCount: 3))
        #expect(answer.standing == nil)
        let request = try #require(gitHub.requests.first)
        #expect(request.path == "/graphql")
        #expect(request.token == "token")
        #expect(request.variables == ["owner": "octo", "name": "app", "number": "12"])
    }

    @Test func oneWithNothingButWhatItMustHave() async throws {
        let gitHub = FakeGitHub(Self.found(Self.issue))
        let ticket = try #require(try await GitHubIssues(client: gitHub.client()).find("12", in: app).ticket)
        #expect(ticket.status == .init(name: "Open", category: .toDo))
        #expect(ticket.type == nil && ticket.assignee == nil && ticket.description == nil && ticket.extra == nil)
    }

    @Test(arguments: [
        found("{\"__typename\":\"PullRequest\"}"),
        failure("NOT_FOUND", "Could not resolve to an issue or pull request with the number of 12."),
    ])
    func aPullRequestAndWhatIsNotThereAreNoTickets(_ body: String) async throws {
        #expect(try await GitHubIssues(client: FakeGitHub(body).client()).find("#12", in: app) == TicketAnswer())
    }

    /// A number may be meant for another repository than the folder's.
    @Test(arguments: [
        ("234", "No issue #234 in octo/app"), ("#234", "No issue #234 in octo/app"),
        ("other/place#234", "No issue #234 in other/place"),
        ("https://github.com/other/place/issues/234", "No issue #234 in other/place"),
    ])
    func whatIsNotThereSaysWhereItWasLookedFor(_ text: String, _ message: String) async throws {
        let issues = GitHubIssues(client: FakeGitHub(Self.failure("NOT_FOUND", "Could not resolve to an issue.")).client())
        #expect(try await issues.resolve(text, in: app) == TicketAnswer(standing: TicketStanding(.ready, message: message)))
    }

    @Test func whatIsThereOrCannotBeAskedIsAnsweredAsItIs() async throws {
        let there = GitHubIssues(client: FakeGitHub(Self.found(Self.issue)).client())
        #expect(try await there.resolve("12", in: app) == there.find("12", in: app))
        #expect(try await there.resolve("12", in: nil) == TicketAnswer())
        let refused = GitHubIssues(client: FakeGitHub(Self.failure("FORBIDDEN", Self.restricted)).client())
        #expect(try await refused.resolve("12", in: app).standing?.state == .notAuthorized)
    }

    @Test func gitHubIsNotAskedWhenThereIsNothingToAsk() async throws {
        let gitHub = FakeGitHub("")
        #expect(try await GitHubIssues(client: gitHub.client()).find("#12", in: nil) == TicketAnswer())
        #expect(gitHub.requests.isEmpty)
    }

    @Test(arguments: [
        ("https://github.com/Octo/my.app/issues/7", "Octo", "my.app", 7),
        ("http://www.github.com/octo/app/issues/7?x=1#issuecomment-5", "octo", "app", 7),
        ("other/thing#7", "other", "thing", 7),
        ("#7", "here", "repo", 7),
        ("7", "here", "repo", 7),
    ])
    func whatAnIssueIsCalled(_ text: String, _ owner: String, _ name: String, _ number: Int) throws {
        let reference = try #require(IssueReference(text, in: GitHubRepository(owner: "here", name: "repo")))
        #expect(reference.repository == GitHubRepository(owner: owner, name: name))
        #expect(reference.number == number)
    }

    @Test(arguments: ["", "#0", "#x", "12a", "https://github.com/octo/app/pull/7", "https://example.com/octo/app/issues/7", "#1234567890"])
    func whatIsNoIssue(_ text: String) {
        #expect(IssueReference(text, in: GitHubRepository(owner: "here", name: "repo")) == nil)
    }

    @Test(arguments: [
        "git@github.com:octo/my.app.git", "https://github.com/octo/my.app", "https://github.com/octo/my.app.git/",
        "https://user:secret@github.com/octo/my.app.git", "ssh://git@github.com/octo/my.app.git",
        "ssh://git@ssh.github.com:443/octo/my.app.git", "git@GitHub.com:octo/my.app\n",
    ])
    func remotesOnGitHub(_ remote: String) {
        #expect(GitHubRepository(remote: remote) == GitHubRepository(owner: "octo", name: "my.app"))
    }

    @Test(arguments: ["", "git@gitlab.com:octo/app.git", "https://notgithub.com/octo/app", "https://github.com.example.com/octo/app", "/Users/me/app"])
    func otherRemotes(_ remote: String) {
        #expect(GitHubRepository(remote: remote) == nil)
    }

    // MARK: Comments

    private static func comment(_ id: String, by author: String = "{\"login\":\"dana\"}", isHidden: Bool = false) -> String {
        """
        {"id":"\(id)","body":"It **fails**.","createdAt":"2026-12-24T01:40:53Z",
        "url":"https://github.com/octo/app/issues/12#issuecomment-1","isMinimized":\(isHidden),"author":\(author)}
        """
    }

    private static func comments(_ nodes: [String], of total: Int) -> String {
        "{\"data\":{\"repository\":{\"issue\":{\"comments\":{\"totalCount\":\(total),\"nodes\":[\(nodes.joined(separator: ","))]}}}}}"
    }

    @Test func commentsAreRead() async throws {
        let gitHub = FakeGitHub(Self.comments([Self.comment("a"), Self.comment("b", by: "null")], of: 2))
        let answer = try await GitHubIssues(client: gitHub.client()).comments(on: "octo/app#12")
        let first = TicketComment(
            id: "a", author: .init(name: "dana"), body: "It **fails**.", created: "2026-12-24T01:40:53Z",
            url: "https://github.com/octo/app/issues/12#issuecomment-1")
        #expect(answer.comments.first == first)
        // Whose account is gone is GitHub's ghost.
        #expect(answer.comments.last?.author?.name == "ghost")
        #expect(answer.omitted == nil && answer.standing == nil)
        #expect(gitHub.requests.first?.variables == ["owner": "octo", "name": "app", "number": "12"])
    }

    @Test func commentsLeftOutAreCounted() async throws {
        let gitHub = FakeGitHub(Self.comments([Self.comment("a"), Self.comment("b", isHidden: true)], of: 130))
        let answer = try await GitHubIssues(client: gitHub.client()).comments(on: "octo/app#12")
        #expect(answer.comments.map(\.id) == ["a"])
        #expect(answer.omitted == 129)
    }

    @Test func whatStandsInTheWayOfCommentsIsSaid() async throws {
        let refused = FakeGitHub(Self.failure("FORBIDDEN", Self.restricted))
        #expect(try await GitHubIssues(client: refused.client()).comments(on: "octo/app#12").standing?.state == .notAuthorized)
        let gone = FakeGitHub(Self.failure("NOT_FOUND", "Could not resolve to an issue."))
        #expect(try await GitHubIssues(client: gone.client()).comments(on: "octo/app#12") == TicketComments())
    }

    /// As GitHub answers who went over a secondary limit.
    @Test func whileGitHubLimitsItIsNotAskedAndTheAppIsToldHowLong() async throws {
        let gitHub = FakeGitHub(
            "{\"message\":\"You have exceeded a secondary rate limit.\"}", status: 403, headers: ["Retry-After": "120"])
        let issues = GitHubIssues(client: gitHub.client(budget: GitHubBudget()))
        let first = try #require(try await issues.find("#12", in: app).standing)
        #expect(first.state == .unreachable)
        #expect((110...120).contains(try #require(first.retryAfter)))
        #expect(gitHub.requests.count == 1)
        // Whatever is asked for, and whoever asks.
        #expect((110...120).contains(try #require(try await issues.find("#13", in: app).standing?.retryAfter)))
        #expect(try await issues.comments(on: "octo/app#12").standing?.retryAfter != nil)
        #expect(try await issues.search("login", in: app).standing?.retryAfter != nil)
        #expect(try await issues.standing(in: app).retryAfter != nil)
        #expect(gitHub.requests.count == 1)
    }

    /// The points of the hour are used up: nothing more until there are new ones.
    @Test func withNoPointsLeftGitHubIsNotAskedUntilThereAreNewOnes() async throws {
        let reset = Int(Date().timeIntervalSince1970) + 900
        let gitHub = FakeGitHub(
            Self.found(Self.issue),
            headers: ["X-RateLimit-Limit": "5000", "X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "\(reset)"])
        let issues = GitHubIssues(client: gitHub.client(budget: GitHubBudget()))
        #expect(try await issues.find("#12", in: app).ticket != nil)
        let wait = try #require(try await issues.find("#12", in: app).standing?.retryAfter)
        #expect((880...900).contains(wait))
        #expect(gitHub.requests.count == 1)
    }

    /// The other sign-in may be another user's, whose limits are not the first's.
    @Test func theLimitsOfTheOtherSignInAreNotTheFirsts() async throws {
        let reset = "\(Int(Date().timeIntervalSince1970) + 900)"
        let gitHub = FakeGitHub { request in
            guard request.token == "gh" else { return .init(body: Self.failure("FORBIDDEN", Self.restricted)) }
            return .init(
                headers: ["X-RateLimit-Limit": "5000", "X-RateLimit-Remaining": "0", "X-RateLimit-Reset": reset],
                body: "{\"data\":{\"viewer\":{\"id\":\"work\"}}}")
        }
        let issues = GitHubIssues(client: gitHub.client(fallback: "gh", budget: GitHubBudget()))
        for _ in 0..<2 {
            let standing = try #require(try await issues.find("#12", in: app).standing)
            #expect(standing.state == .notAuthorized && standing.retryAfter == nil)
        }
        #expect(gitHub.requests.filter { $0.token == "token" && !$0.body.contains("viewer {") }.count == 2)
    }

    @Test func whatElseStandsInTheWaySaysNoTime() async throws {
        let down = GitHubIssues(client: FakeGitHub("<html>", status: 502).client(budget: GitHubBudget()))
        #expect(try await down.find("#12", in: app).standing == TicketStanding(.unreachable, message: "GitHub could not be reached."))
    }

    // MARK: Searching

    // MARK: Changing

    private static let statuses = """
        {"nodes":[{"id":"S1","name":"Todo","category":{"key":"planned"}},{"id":"S2","name":"In progress","category":{"key":"started"}},
        {"id":"S3","name":"Done","category":{"key":"completed"}},{"id":"S4","name":"Not planned","category":{"key":"not_planned"}},
        {"id":"S5","name":"Duplicate","category":{"key":"duplicate"}}]}
        """

    /// An issue as it is now. With `status`, the id of one of `statuses`, it is in a repository that has them.
    private static func now(
        _ state: String = "OPEN", status: String? = nil, maySet: Bool = true, mayClose: Bool = true, mayReopen: Bool = true
    ) -> String {
        let names = ["S1": "Todo", "S2": "In progress", "S3": "Done", "S4": "Not planned"]
        let keys = ["S1": "planned", "S2": "started", "S3": "completed", "S4": "not_planned"]
        let fields = status.map {
            ",\"viewerCanSetStatus\":\(maySet),\"status\":{\"id\":\"\($0)\",\"name\":\"\(names[$0] ?? "")\",\"category\":{\"key\":\"\(keys[$0] ?? "")\"}}"
        }
        let issue = Self.issue.replacingOccurrences(
            of: "\"state\":\"OPEN\"",
            with: "\"id\":\"I_12\",\"state\":\"\(state)\",\"viewerCanClose\":\(mayClose),\"viewerCanReopen\":\(mayReopen)\(fields ?? "")")
        let list = status == nil ? "" : "\"planningStatuses\":\(statuses),"
        return "{\"data\":{\"repository\":{\(list)\"issueOrPullRequest\":\(issue)}}}"
    }

    /// Answers what an issue is now, and a change with `change`.
    private static func changing(_ change: FakeGitHub.Reply, from state: String = "OPEN", status: String? = nil) -> FakeGitHub {
        FakeGitHub { $0.body.contains("mutation") ? change : .init(body: now(state, status: status)) }
    }

    private static func done(_ mutation: String) -> FakeGitHub.Reply {
        .init(body: "{\"data\":{\"\(mutation)\":{\"clientMutationId\":null}}}")
    }

    // Where issues have statuses

    @Test func anIssueHasGitHubsOwnStatus() async throws {
        func status(_ state: String, _ id: String) async throws -> Ticket.Status? {
            try await GitHubIssues(client: FakeGitHub(Self.now(state, status: id)).client()).find("#12", in: app).ticket?.status
        }
        #expect(try await status("OPEN", "S1") == .init(name: "Todo", category: .toDo))
        #expect(try await status("OPEN", "S2") == .init(name: "In progress", category: .inProgress))
        #expect(try await status("CLOSED", "S3") == .init(name: "Done", category: .done))
        // Over, under its own name.
        #expect(try await status("CLOSED", "S4") == .init(name: "Not planned", category: .done))
    }

    @Test func theMovesAreTheOtherStatusesAndTakeNoQuestionToGitHub() async throws {
        let gitHub = FakeGitHub(Self.now(status: "S2"))
        let issues = GitHubIssues(client: gitHub.client())
        #expect(try await issues.find("#12", in: app).ticket != nil)
        let moves = try await issues.moves(of: "octo/app#12").moves
        #expect(moves.map(\.id) == ["status.S1", "status.S3", "status.S4", "status.S5"])
        #expect(moves.map(\.name) == ["Todo", "Done", "Not planned", "Duplicate"])
        #expect(moves.map(\.status?.category) == [.toDo, .done, .done, .done])
        // GitHub asks which issue it is a duplicate of.
        #expect(moves.map(\.asksForMore) == [nil, nil, nil, true])
        #expect(gitHub.requests.count == 1)
        // One that was not read yet is read first.
        let other = GitHubIssues(client: gitHub.client())
        #expect(try await other.moves(of: "octo/app#12").moves.count == 4)
        #expect(gitHub.requests.count == 2)
    }

    @Test func anIssueIsMovedToAStatusByItsId() async throws {
        let gitHub = Self.changing(Self.done("setIssueStatus"), status: "S2")
        let issues = GitHubIssues(client: gitHub.client())
        #expect(try await issues.move("octo/app#12", by: "status.S3") == TicketChange(.done))
        #expect(gitHub.requests.count == 2)
        #expect(gitHub.requests.last?.body.contains("setIssueStatus") == true)
        #expect(gitHub.requests.last?.variables == ["id": "I_12", "status": "S3"])
        // What was kept is from before the move: the next one reads the issue again.
        _ = try await issues.moves(of: "octo/app#12")
        #expect(gitHub.requests.count == 3)
    }

    @Test(arguments: [
        ("status.S2", "This issue is In progress already."), ("status.S5", "GitHub has no such move for this issue."),
        ("status.S9", "GitHub has no such move for this issue."), ("close.completed", "This issue is closed already."),
    ])
    func aStatusItCannotMoveToChangesNothing(_ move: String, _ message: String) async throws {
        let state = move == "close.completed" ? "CLOSED" : "OPEN"
        let gitHub = Self.changing(Self.done("setIssueStatus"), from: state, status: "S2")
        #expect(try await GitHubIssues(client: gitHub.client()).move("octo/app#12", by: move) == TicketChange(.refused, message: message))
        #expect(!gitHub.requests.contains { $0.body.contains("mutation") })
    }

    @Test func whoMayNotSetTheStatusHasNoMovesAndIsToldSo() async throws {
        let issues = GitHubIssues(client: FakeGitHub(Self.now(status: "S2", maySet: false)).client())
        #expect(
            try await issues.find("#12", in: app).ticket?.unavailable
                == ["status.change": "You may not change the status of issues in octo/app."])
        #expect(try await issues.moves(of: "octo/app#12") == TicketMoves())
    }

    @Test func whenGitHubNoLongerKnowsTheStatusesIssuesAreStillRead() async throws {
        let unknown = "{\"errors\":[{\"message\":\"Field 'planningStatuses' doesn't exist on type 'Repository'\"}]}"
        let gitHub = FakeGitHub { .init(body: $0.body.contains("planningStatuses") ? unknown : Self.now()) }
        let issues = GitHubIssues(client: gitHub.client())
        #expect(try await issues.find("#12", in: app).ticket?.status == .init(name: "Open", category: .toDo))
        #expect(gitHub.requests.count == 2)
        #expect(try await issues.moves(of: "octo/app#12").moves.map(\.id) == ["close.completed", "close.not_planned", "close.duplicate"])
        // That they are gone is not asked at every read, but again after a while: another user may have them.
        #expect(try await issues.find("#12", in: app).ticket != nil)
        #expect(gitHub.requests.count == 3)
        issues.memory.lostStatuses(at: Date() - GitHubIssues.Memory.statusesDelay)
        #expect(try await issues.find("#12", in: app).ticket != nil)
        #expect(gitHub.requests.count == 5)
    }

    /// The trouble was another field: the statuses are asked for the next time too.
    @Test func theStatusesAreNotGivenUpForAnotherFieldGitHubDoesNotKnow() async throws {
        let unknown = "{\"errors\":[{\"message\":\"Field 'issueType' doesn't exist on type 'Issue'\"}]}"
        let gitHub = FakeGitHub(unknown)
        let issues = GitHubIssues(client: gitHub.client())
        await #expect(throws: PluginServer.Refusal.self) { try await issues.find("#12", in: app) }
        #expect(gitHub.requests.count == 2)
        #expect(issues.memory.hasStatuses())
    }

    // Where they have none

    @Test func anOpenIssueCanBeClosedAndAClosedOneReopened() async throws {
        let open = try await GitHubIssues(client: FakeGitHub(Self.now()).client()).moves(of: "octo/app#12")
        #expect(open.moves.map(\.id) == ["close.completed", "close.not_planned", "close.duplicate"])
        #expect(open.moves.map(\.status?.name) == ["Closed", "Closed as not planned", "Closed as duplicate"])
        // GitHub asks which issue it is a duplicate of.
        #expect(open.moves.map(\.asksForMore) == [nil, nil, true])
        let closed = try await GitHubIssues(client: FakeGitHub(Self.now("CLOSED")).client()).moves(of: "octo/app#12")
        #expect(closed.moves == [TicketMove(id: "reopen", name: "Reopen", status: .init(name: "Open", category: .toDo))])
    }

    @Test(arguments: [now(mayClose: false), now("CLOSED", mayReopen: false), found("null")])
    func whoMayNotMoveItHasNoMoves(_ body: String) async throws {
        #expect(try await GitHubIssues(client: FakeGitHub(body).client()).moves(of: "octo/app#12") == TicketMoves())
    }

    @Test func whatStandsInTheWayOfTheMovesIsSaid() async throws {
        let gitHub = FakeGitHub(Self.failure("FORBIDDEN", Self.restricted))
        let answer = try await GitHubIssues(client: gitHub.client()).moves(of: "octo/app#12")
        #expect(answer.moves.isEmpty && answer.standing?.state == .notAuthorized)
    }

    @Test func theTicketSaysWhenTheUserMayNotMoveIt() async throws {
        func ticket(_ state: String, _ fields: String) async throws -> Ticket? {
            let issue = Self.issue.replacingOccurrences(of: "\"state\":\"OPEN\"", with: "\"state\":\"\(state)\",\(fields)")
            return try await GitHubIssues(client: FakeGitHub(Self.found(issue)).client()).find("#12", in: app).ticket
        }
        #expect(
            try await ticket("OPEN", "\"viewerCanClose\":false,\"viewerCanReopen\":false")?.unavailable
                == ["status.change": "You may not close issues in octo/app."])
        #expect(
            try await ticket("CLOSED", "\"viewerCanClose\":true,\"viewerCanReopen\":false")?.unavailable
                == ["status.change": "You may not reopen issues in octo/app."])
        #expect(try await ticket("OPEN", "\"viewerCanClose\":true,\"viewerCanReopen\":false")?.unavailable == nil)
    }

    @Test(arguments: [("close.completed", "COMPLETED"), ("close.not_planned", "NOT_PLANNED")])
    func anIssueIsClosedWithItsReason(_ move: String, _ reason: String) async throws {
        let gitHub = Self.changing(Self.done("closeIssue"))
        #expect(try await GitHubIssues(client: gitHub.client()).move("octo/app#12", by: move) == TicketChange(.done))
        #expect(gitHub.requests.count == 2)
        let change = try #require(gitHub.requests.last)
        #expect(change.body.contains("closeIssue"))
        #expect(change.variables == ["id": "I_12", "reason": reason])
    }

    @Test func anIssueIsReopened() async throws {
        let gitHub = Self.changing(Self.done("reopenIssue"), from: "CLOSED")
        #expect(try await GitHubIssues(client: gitHub.client()).move("octo/app#12", by: "reopen") == TicketChange(.done))
        #expect(gitHub.requests.last?.body.contains("reopenIssue") == true)
        #expect(gitHub.requests.last?.variables == ["id": "I_12"])
    }

    @Test(arguments: [
        ("OPEN", "reopen", "This issue is open already."), ("CLOSED", "close.completed", "This issue is closed already."),
        ("OPEN", "close.duplicate", "GitHub has no such move for this issue."),
        ("OPEN", "delete", "GitHub has no such move for this issue."),
    ])
    func aMoveItCannotMakeChangesNothing(_ state: String, _ move: String, _ message: String) async throws {
        let gitHub = Self.changing(Self.done("closeIssue"), from: state)
        let change = try await GitHubIssues(client: gitHub.client()).move("octo/app#12", by: move)
        #expect(change == TicketChange(.refused, message: message))
        #expect(!gitHub.requests.contains { $0.body.contains("mutation") })
    }

    @Test(arguments: [FakeGitHub.Reply(status: 502, body: "<html>"), .init(isOffline: true)])
    func aChangeGitHubDidNotAnswerMayHaveGoneThroughAndIsNotSentAgain(_ reply: FakeGitHub.Reply) async throws {
        let gitHub = Self.changing(reply)
        let issues = GitHubIssues(client: gitHub.client())
        #expect(try await issues.move("octo/app#12", by: "close.completed") == TicketChange(.unknown, message: "GitHub did not answer."))
        #expect(try await issues.addComment("Hello", to: "octo/app#12", under: nil).outcome == .unknown)
        #expect(gitHub.requests.filter { $0.body.contains("mutation") }.count == 2)
    }

    @Test func whenTheIssueCannotBeReadNothingIsChanged() async throws {
        let gitHub = FakeGitHub { _ in .init(isOffline: true) }
        let change = try await GitHubIssues(client: gitHub.client()).move("octo/app#12", by: "close.completed")
        #expect(change.outcome == .refused && change.standing?.state == .unreachable)
        #expect(gitHub.requests.count == 1)
    }

    @Test func aRefusalIsInGitHubsWords() async throws {
        let words = "octocat does not have the correct permissions to execute `CloseIssue`"
        let gitHub = Self.changing(.init(body: Self.failure("FORBIDDEN", words, data: "{\"closeIssue\":null}")))
        let issues = GitHubIssues(client: gitHub.client())
        #expect(
            try await issues.move("octo/app#12", by: "close.completed")
                == TicketChange(.refused, message: "GitHub answered: \(words)"))
        let restricted = Self.changing(.init(body: Self.failure("FORBIDDEN", Self.restricted, data: "{\"addComment\":null}")))
        let change = try await GitHubIssues(client: restricted.client()).addComment("Hello", to: "octo/app#12", under: nil)
        #expect(change.outcome == .refused && change.standing?.state == .notAuthorized)
        let gone = FakeGitHub(Self.failure("NOT_FOUND", "Could not resolve to an issue or pull request with the number of 12."))
        #expect(
            try await GitHubIssues(client: gone.client()).addComment("Hello", to: "octo/app#12", under: nil)
                == TicketChange(.refused, message: "This issue is not there anymore, or you may not change it."))
    }

    @Test func aCommentIsAddedAndNeverInPlaceOfAReply() async throws {
        let gitHub = Self.changing(Self.done("addComment"))
        let issues = GitHubIssues(client: gitHub.client())
        #expect(try await issues.addComment("It **works**.", to: "octo/app#12", under: nil) == TicketChange(.done))
        #expect(gitHub.requests.last?.body.contains("addComment") == true)
        #expect(gitHub.requests.last?.variables == ["id": "I_12", "body": "It **works**."])
        #expect(try await issues.addComment("Yes", to: "octo/app#12", under: "c1").outcome == .refused)
        #expect(gitHub.requests.count == 2)
    }

    @Test func aSearchLeavesOutWhatIsNoIssue() async throws {
        let gitHub = FakeGitHub("{\"data\":{\"search\":{\"nodes\":[\(Self.issue),null,{\"__typename\":\"PullRequest\"}]}}}")
        let issues = GitHubIssues(client: gitHub.client())
        #expect(try await issues.search("login", in: app).tickets.map(\.key) == ["octo/app#12"])
        #expect(try await issues.search("login", in: nil).tickets.count == 1)
        #expect(gitHub.requests.map { $0.variables["text"] } == ["is:issue repo:octo/app login", "is:issue involves:@me login"])
    }

    /// One closed organization must not hide what the others have.
    @Test func aSearchOfAllShowsWhatItGot() async throws {
        let body = Self.failure("FORBIDDEN", Self.restricted, data: "{\"search\":{\"nodes\":[\(Self.issue),null]}}")
        let issues = GitHubIssues(client: FakeGitHub(body).client())
        #expect(try await issues.search("login", in: nil).tickets.count == 1)
        let ofOne = try await issues.search("login", in: app)
        #expect(ofOne.tickets.isEmpty)
        #expect(ofOne.standing?.state == .notAuthorized)
    }

    // MARK: What stands in the way

    /// Both ways GitHub may say it: with an answer to the query, and without.
    @Test(arguments: [200, 403]) func anOrganizationThatHasNotApprovedTheAppIsNamed(_ status: Int) async throws {
        let body = status == 200 ? Self.failure("FORBIDDEN", Self.restricted) : "{\"message\":\"\(Self.restricted)\"}"
        let gitHub = FakeGitHub(body, status: status, headers: ["X-OAuth-Client-Id": "Ov23abc"])
        let issues = GitHubIssues(client: gitHub.client())
        let expected = TicketStanding(
            .notAuthorized, message: "An owner of octo has to approve TTYrant on GitHub. You can ask for it there.",
            url: "https://github.com/settings/connections/applications/Ov23abc")
        #expect(try await issues.find("#12", in: app) == TicketAnswer(standing: expected))
        #expect(try await issues.standing(in: app) == expected)
    }

    @Test func theSignInMayBeThatOfTheGitHubCLI() async throws {
        let gitHub = FakeGitHub(
            Self.failure("FORBIDDEN", Self.singleSignOn), headers: ["X-OAuth-Client-Id": "178c6fc778ccc68e1d6a"])
        let standing = try await GitHubIssues(client: gitHub.client()).standing(in: app)
        #expect(standing.state == .notAuthorized)
        #expect(
            standing.message
                == "octo uses single sign-on. Give the GitHub CLI access to it on GitHub. TTYrant uses its sign-in.")
    }

    /// `token` is octocat's and refused; what `gh` gets is up to each test.
    private func gitHub(ghUser: String = "octocat", gh: String) -> FakeGitHub {
        FakeGitHub { request in
            let isGh = request.token == "gh"
            // Whose token it is, and not an issue's `viewerCanClose`.
            if request.body.contains("viewer {") {
                return .init(body: "{\"data\":{\"viewer\":{\"id\":\"\(isGh ? ghUser : "octocat")\"}}}")
            }
            return .init(
                headers: ["X-OAuth-Client-Id": isGh ? "gh" : "ours"], body: isGh ? gh : Self.failure("FORBIDDEN", Self.restricted))
        }
    }

    @Test func whatAnOrganizationRefusesTTYrantTheGitHubCLIMayGet() async throws {
        let gitHub = gitHub(gh: Self.found(Self.issue))
        let answer = try await GitHubIssues(client: gitHub.client(fallback: "gh")).find("#12", in: app)
        #expect(answer.ticket?.key == "octo/app#12")
        #expect(answer.standing == nil)
        #expect(gitHub.requests.first?.token == "token")
    }

    /// Settings tells of it, whether or not the other sign-in got the answer.
    @Test(arguments: [nil, "gh"]) func aRefusalIsTold(_ fallback: String?) async throws {
        let told = OSAllocatedUnfairLock(initialState: [GitHubRefusal]())
        let client = gitHub(gh: Self.found(Self.issue)).client(fallback: fallback, onRefused: { one in told.withLock { $0.append(one) } })
        let answer = try await GitHubIssues(client: client).find("#12", in: app)
        #expect((answer.ticket != nil) == (fallback != nil))
        #expect(told.withLock { $0 } == [.init(.approval, organization: "octo", app: "ours")])
    }

    @Test func thatItIsNotThereIsAnAnswerToo() async throws {
        let gitHub = gitHub(gh: Self.failure("NOT_FOUND", "Could not resolve to an issue."))
        #expect(try await GitHubIssues(client: gitHub.client(fallback: "gh")).find("#12", in: app) == TicketAnswer())
    }

    /// Nothing is asked of the organization as somebody else.
    @Test func theSignInOfAnotherUserIsNotUsed() async throws {
        let gitHub = gitHub(ghUser: "work", gh: Self.found(Self.issue))
        let answer = try await GitHubIssues(client: gitHub.client(fallback: "gh")).find("#12", in: app)
        #expect(answer.ticket == nil)
        #expect(answer.standing?.state == .notAuthorized)
        #expect(!gitHub.requests.contains { $0.token == "gh" && !$0.body.contains("viewer {") })
    }

    /// The user is told what to do for TTYrant, not for `gh`.
    @Test(arguments: [failure("FORBIDDEN", restricted), failure("OTHER", "Something broke."), "<html>"])
    func whenBothAreRefusedTheFirstRefusalIsSaid(_ gh: String) async throws {
        let answer = try await GitHubIssues(client: gitHub(gh: gh).client(fallback: "gh")).find("#12", in: app)
        #expect(answer.standing?.url == "https://github.com/settings/connections/applications/ours")
    }

    @Test func aSearchOfAllIsWholeWithTheOtherSignIn() async throws {
        let part = Self.failure("FORBIDDEN", Self.restricted, data: "{\"search\":{\"nodes\":[\(Self.issue),null]}}")
        let whole = "{\"data\":{\"search\":{\"nodes\":[\(Self.issue),\(Self.issue)]}}}"
        for (gh, count) in [(whole, 2), (part, 1)] {
            let gitHub = FakeGitHub { request in
                if request.body.contains("viewer {") { return .init(body: "{\"data\":{\"viewer\":{\"id\":\"octocat\"}}}") }
                return .init(body: request.token == "gh" ? gh : part)
            }
            let results = try await GitHubIssues(client: gitHub.client(fallback: "gh")).search("login", in: nil)
            #expect(results.tickets.count == count)
        }
    }

    /// Only an organization's refusal is a reason to try another sign-in.
    @Test(arguments: [401, 429, 502]) func otherFailuresDoNotTryIt(_ status: Int) async throws {
        let gitHub = FakeGitHub("{\"message\":\"No\"}", status: status)
        #expect(try await GitHubIssues(client: gitHub.client(fallback: "gh")).find("#12", in: app).ticket == nil)
        #expect(gitHub.requests.map(\.token) == ["token"])
    }

    @Test func withoutATokenGitHubIsNotAsked() async throws {
        let gitHub = FakeGitHub("")
        let issues = GitHubIssues(client: gitHub.client { nil })
        #expect(try await issues.standing(in: nil).state == .signedOut)
        #expect(try await issues.find("#12", in: app).standing?.state == .signedOut)
        #expect(gitHub.requests.isEmpty)
    }

    @Test(arguments: [
        (FakeGitHub.Reply(status: 401, body: "{\"message\":\"Bad credentials\"}"), TicketStanding.State.signedOut),
        (.init(status: 502, body: "<html>"), .unreachable),
        (.init(status: 429), .unreachable),
        (.init(status: 403, headers: ["Retry-After": "60"], body: "{\"message\":\"Slow down\"}"), .unreachable),
        (.init(body: "{\"errors\":[{\"type\":\"RATE_LIMITED\",\"message\":\"API rate limit exceeded\"}]}"), .unreachable),
        (.init(isOffline: true), .unreachable),
        (.init(body: "{\"data\":{\"viewer\":{\"login\":\"octocat\"}}}"), .ready),
    ])
    func howItStands(_ reply: FakeGitHub.Reply, _ state: TicketStanding.State) async throws {
        let issues = GitHubIssues(client: FakeGitHub { _ in reply }.client())
        #expect(try await issues.standing(in: nil).state == state)
    }

    @Test func aTokenRenewedMeanwhileIsTried() async throws {
        let token = OSAllocatedUnfairLock(initialState: "old")
        let gitHub = FakeGitHub { request in
            guard request.token == "old" else { return .init(body: Self.found(Self.issue)) }
            token.withLock { $0 = "new" }
            return .init(status: 401, body: "{\"message\":\"Bad credentials\"}")
        }
        let issues = GitHubIssues(client: gitHub.client { token.withLock { $0 } })
        #expect(try await issues.find("#12", in: app).ticket != nil)
        #expect(gitHub.requests.map(\.token) == ["old", "new"])
    }

    @Test func anythingElseIsAnErrorInGitHubsWords() async throws {
        let gitHub = FakeGitHub(Self.failure("OTHER", "Something broke."))
        let error = await #expect(throws: PluginServer.Refusal.self) {
            try await GitHubIssues(client: gitHub.client()).find("#12", in: app)
        }
        #expect(error?.message == "GitHub answered: Something broke.")
    }

    @Test func aCanceledCallIsNoFailureOfGitHubs() async throws {
        let gitHub = FakeGitHub { _ in .init(hangs: true) }
        let issues = GitHubIssues(client: gitHub.client())
        let call = Task { try await issues.find("#12", in: app) }
        while gitHub.requests.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        call.cancel()
        await #expect(throws: CancellationError.self) { try await call.value }
    }

    // MARK: Several in one query

    private static func holder(_ number: String, in repository: String) -> String {
        "{\"issueOrPullRequest\":{\"__typename\":\"Issue\",\"number\":\(number),\"title\":\"T\",\"url\":\"https://example.com\","
            + "\"state\":\"OPEN\",\"repository\":{\"nameWithOwner\":\"\(repository)\"}}}"
    }

    @Test func severalIssuesAreOneQuery() async throws {
        let gitHub = FakeGitHub { request in
            FakeGitHub.batch(request, errors: ",\"errors\":[{\"type\":\"NOT_FOUND\",\"path\":[\"p2\"],\"message\":\"No.\"}]") { part in
                part["number"] == "3" ? "{\"issueOrPullRequest\":null}" : Self.holder(part["number"] ?? "0", in: "\(part["owner"] ?? "")/\(part["name"] ?? "")")
            }
        }
        let ids = ["o/r#1", "p/s#2", "o/r#3"]
        let found = try await GitHubIssues(client: gitHub.client()).tickets(ids)
        #expect(gitHub.requests.count == 1)
        #expect(try ids.map { try found[$0]?.get().ticket?.id } == ["o/r#1", "p/s#2", nil])
    }

    /// One organization's refusal of the whole query is not the others'.
    @Test func aRefusalOfTheWholeQueryIsOnlyItsOwners() async throws {
        let gitHub = FakeGitHub { request in
            if request.parts.contains(where: { $0["owner"] == "acme" }) {
                return .init(status: 403, body: "{\"message\":\"Resource protected by organization SAML enforcement.\"}")
            }
            return FakeGitHub.batch(request) { Self.holder($0["number"] ?? "0", in: "o/r") }
        }
        let found = try await GitHubIssues(client: gitHub.client()).tickets(["o/r#1", "acme/r#2"])
        #expect(try found["o/r#1"]?.get().ticket?.id == "o/r#1")
        #expect(try found["acme/r#2"]?.get().standing?.state == .notAuthorized)
    }

    @Test func withoutANetworkEachIsToldOf() async throws {
        let gitHub = FakeGitHub { _ in .init(isOffline: true) }
        let found = try await GitHubIssues(client: gitHub.client()).tickets(["o/r#1", "o/r#2"])
        #expect(gitHub.requests.count == 1)
        #expect(try found.values.allSatisfy { try $0.get().standing?.state == .unreachable } && found.count == 2)
    }
}
