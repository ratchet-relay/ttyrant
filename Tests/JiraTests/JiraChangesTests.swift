import Foundation
import PluginKit
import Testing
@testable import jira

/// The moves are as Jira Cloud gave them on 2026-12-26, with other names.
@Suite(.timeLimit(.minutes(1))) struct JiraChangesTests {
    private static let settings: JSON = ["site": "example.atlassian.net", "email": "dana@example.com", "token": "secret"]
    private static let ticket = "example.atlassian.net/10042"

    private static let moves = """
        {"transitions":[
        {"id":"11","name":"Start","hasScreen":false,"isAvailable":true,"isGlobal":true,
         "to":{"id":"3","name":"In Progress","statusCategory":{"id":4,"key":"indeterminate"}}},
        {"id":"231","name":"Closed (2)","hasScreen":true,"isAvailable":true,
         "to":{"id":"6","name":"Closed","statusCategory":{"id":3,"key":"done"}}},
        {"id":"41","name":"Review","hasScreen":false,"isAvailable":false,
         "to":{"id":"7","name":"In Review","statusCategory":{"id":4,"key":"indeterminate"}}}]}
        """

    private static let comments = """
        {"total":3,"comments":[{"id":"1003","parentId":1002},{"id":"1002"},{"id":"1001"}]}
        """

    private func tickets(_ jira: FakeJira) -> JiraTickets {
        JiraTickets(client: jira.client(), signIn: JiraSignIn(Self.settings))
    }

    /// A site with one ticket, which answers a POST with `change`.
    private func site(_ token: FakeJira.Token = .plain, _ change: FakeJira.Reply = .init(status: 204, body: "")) -> FakeJira {
        FakeJira(token) { request in
            if request.method == "POST" { return change }
            if request.path.hasSuffix("/issue/10042/transitions") { return .init(body: Self.moves) }
            if request.path.hasSuffix("/issue/10042/comment") { return .init(body: Self.comments) }
            return nil
        }
    }

    private func sent(_ jira: FakeJira) -> [FakeJira.Request] { jira.requests.filter { $0.method == "POST" } }

    private func json(_ text: String) throws -> JSON { try JSONDecoder().decode(JSON.self, from: Data(text.utf8)) }

    // MARK: Moves

    @Test func movesSayWhereTheyLeadAndWhichAskForMore() async throws {
        let jira = site()
        #expect(
            try await tickets(jira).moves(of: Self.ticket)
                == TicketMoves(moves: [
                    .init(id: "11", name: "Start", status: .init(name: "In Progress", category: .inProgress)),
                    .init(id: "231", name: "Closed (2)", status: .init(name: "Closed", category: .done), asksForMore: true),
                ]))
        #expect(sent(jira).isEmpty)
    }

    @Test func movesThatCannotBeReadSayWhy() async throws {
        #expect(try await tickets(FakeJira()).moves(of: Self.ticket) == TicketMoves())
        #expect(try await tickets(FakeJira()).moves(of: "other.atlassian.net/10042") == TicketMoves())
        #expect(try await tickets(FakeJira(.bad)).moves(of: Self.ticket).standing?.state == .signedOut)
    }

    @Test func aMoveIsAskedForOnce() async throws {
        let jira = site()
        #expect(try await tickets(jira).move(Self.ticket, by: "11") == TicketChange(.done))
        let posts = sent(jira)
        #expect(posts.map { $0.host + $0.path } == ["example.atlassian.net/rest/api/3/issue/10042/transitions"])
        #expect(try json(posts[0].body) == ["transition": ["id": "11"]])
    }

    @Test func aMoveThatAsksForMoreOrIsNotThereIsNotMade() async throws {
        let jira = site()
        for move in ["231", "41", "99", ""] {
            let change = try await tickets(jira).move(Self.ticket, by: move)
            #expect(change.outcome == .refused)
            #expect(change.message == "Jira has no such move for this ticket now.")
        }
        #expect(try await tickets(jira).move("other.atlassian.net/10042", by: "11").outcome == .refused)
        #expect(sent(jira).isEmpty)
    }

    @Test func aMoveJiraRefusesSaysWhy() async throws {
        let jira = site(.plain, .init(status: 400, body: #"{"errorMessages":["It is closed."],"errors":{}}"#))
        #expect(try await tickets(jira).move(Self.ticket, by: "11") == TicketChange(.refused, message: "Jira answered: It is closed."))
        #expect(sent(jira).count == 1)
    }

    @Test func aMoveWithoutAnAnswerMayHaveBeenMade() async throws {
        for reply in [FakeJira.Reply(isOffline: true), FakeJira.Reply(status: 502, body: "")] {
            let jira = site(.plain, reply)
            #expect(try await tickets(jira).move(Self.ticket, by: "11") == TicketChange(.unknown, message: "Jira did not answer."))
            #expect(sent(jira).count == 1)
        }
    }

    @Test func aChangeATokenMayNotMakeSaysSo() async throws {
        // A token with scopes that lacks the one to write.
        let scoped = site(.scoped, .init(status: 401, body: #"{"code":401,"message":"Unauthorized; scope does not match"}"#))
        let change = try await tickets(scoped).move(Self.ticket, by: "11")
        #expect(change.outcome == .refused)
        #expect(change.standing?.state == .signedOut)
        #expect(change.message?.contains("write:jira-work") == true)

        let forbidden = site(.plain, .init(status: 403, body: "{}"))
        let other = try await tickets(forbidden).addComment("Hello", to: Self.ticket, under: nil)
        #expect(other.outcome == .refused)
        #expect(other.standing?.state == .notAuthorized)

        // Nothing is sent with a token Jira does not take.
        let bad = site(.bad)
        #expect(try await tickets(bad).addComment("Hello", to: Self.ticket, under: nil).standing?.state == .signedOut)
        #expect(sent(bad).isEmpty)
    }

    @Test func aTicketThatIsGoneIsNotChanged() async throws {
        let jira = FakeJira()
        let gone = TicketChange(.refused, message: "This ticket is not there anymore, or you may not change it.")
        #expect(try await tickets(jira).move(Self.ticket, by: "11") == gone)
        #expect(try await tickets(jira).addComment("Hello", to: Self.ticket, under: nil) == gone)
    }

    // MARK: Comments

    @Test func aCommentIsAddedOnceAsADocument() async throws {
        let jira = site(.plain, .init(status: 201, body: #"{"id":"1004"}"#))
        #expect(try await tickets(jira).addComment("Hello **there**", to: Self.ticket, under: nil) == TicketChange(.done))
        let posts = sent(jira)
        #expect(posts.map(\.path) == ["/rest/api/3/issue/10042/comment"])
        #expect(
            try json(posts[0].body) == [
                "body": [
                    "type": "doc", "version": 1,
                    "content": [
                        [
                            "type": "paragraph",
                            "content": [
                                ["type": "text", "text": "Hello "], ["type": "text", "text": "there", "marks": [["type": "strong"]]],
                            ],
                        ]
                    ],
                ]
            ])
        // Nothing was read for it but the sign-in.
        #expect(jira.requests.count == 3)
    }

    @Test func aReplyGoesUnderTheFirstCommentOfItsThread() async throws {
        let jira = site(.plain, .init(status: 201, body: "{}"))
        #expect(try await tickets(jira).addComment("One", to: Self.ticket, under: "1002").outcome == .done)
        // Jira's threads are one deep, so an answer to a reply is one to what the reply answers.
        #expect(try await tickets(jira).addComment("Two", to: Self.ticket, under: "1003").outcome == .done)
        #expect(try sent(jira).map { try json($0.body)["parentId"] } == [.integer(1002), .integer(1002)])
    }

    @Test func aReplyToACommentThatIsGoneIsNotAddedAtTheTop() async throws {
        let jira = site()
        let change = try await tickets(jira).addComment("One", to: Self.ticket, under: "999")
        #expect(change == TicketChange(.refused, message: "The comment to reply to is not there anymore."))
        #expect(sent(jira).isEmpty)
    }

    @Test func aCommentJiraRefusesSaysWhy() async throws {
        let refusal = #"{"errorMessages":[],"errors":{"comment":"Comment body can not be empty!"}}"#
        let jira = site(.plain, .init(status: 400, body: refusal))
        #expect(
            try await tickets(jira).addComment("Hello", to: Self.ticket, under: nil)
                == TicketChange(.refused, message: "Jira answered: Comment body can not be empty!"))
    }

    @Test func aCommentWithoutAnAnswerMayHaveBeenAdded() async throws {
        let jira = site(.plain, .init(isOffline: true))
        #expect(try await tickets(jira).addComment("Hello", to: Self.ticket, under: nil).outcome == .unknown)
        #expect(sent(jira).count == 1)
    }
}
