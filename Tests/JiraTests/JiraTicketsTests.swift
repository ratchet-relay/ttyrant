import Foundation
import os
import PluginKit
import Testing
@testable import jira

/// The answers are as Jira Cloud gave them on 2026-12-23 and 24, with other names.
@Suite(.timeLimit(.minutes(1))) struct JiraTicketsTests {
    private static let settings: JSON = [
        "site": "https://Example.atlassian.net/jira/your-work", "email": "dana@example.com", "token": "secret",
    ]

    private static let issue = """
        {"id":"10042","key":"PROJ-7","fields":{"summary":"Login fails",
        "status":{"name":"In Review","statusCategory":{"key":"indeterminate"}},"issuetype":{"name":"Bug"},
        "assignee":{"displayName":"Dana Smith"},"labels":["ui","login"],"priority":{"name":"High"},
        "parent":{"key":"PROJ-1","fields":{"summary":"Accounts"}},
        "comment":{"comments":[],"maxResults":2,"total":2,"startAt":0},
        "description":{"type":"doc","version":1,"content":[{"type":"paragraph","content":[{"type":"text","text":"It fails."}]}]}}}
        """

    private func tickets(_ jira: FakeJira, _ settings: JSON = settings) -> JiraTickets {
        JiraTickets(client: jira.client(), signIn: JiraSignIn(settings))
    }

    private static func issues(_ request: FakeJira.Request) -> FakeJira.Reply? {
        request.path.contains("/issue/") ? .init(body: issue) : nil
    }

    // MARK: Signing in

    @Test func aTokenWithoutScopesIsUsedAtTheSite() async throws {
        let jira = FakeJira(.plain, Self.issues)
        let tickets = tickets(jira)
        let ticket = try #require(try await tickets.find("proj-7").ticket)
        #expect(
            ticket
                == Ticket(
                    id: "example.atlassian.net/10042", key: "PROJ-7", title: "Login fails",
                    url: "https://example.atlassian.net/browse/PROJ-7",
                    status: .init(name: "In Review", category: .inProgress), type: "Bug",
                    assignee: .init(name: "Dana Smith"), description: "It fails.",
                    extra: [
                        .init(label: "Priority", value: "High"), .init(label: "Labels", value: "ui, login"),
                        .init(label: "Parent", value: "PROJ-1 Accounts"),
                    ], commentCount: 2))
        _ = try await tickets.find("PROJ-8")
        #expect(
            jira.requests.map { $0.host + $0.path } == [
                "example.atlassian.net/_edge/tenant_info", "example.atlassian.net/rest/api/3/myself",
                "example.atlassian.net/rest/api/3/issue/PROJ-7", "example.atlassian.net/rest/api/3/issue/PROJ-8",
            ])
        let basic = "Basic " + Data("dana@example.com:secret".utf8).base64EncodedString()
        #expect(jira.requests.map(\.authorization) == [nil, basic, basic, basic])
    }

    @Test func aTokenWithScopesIsUsedAtTheAPIsAddress() async throws {
        let jira = FakeJira(.scoped, Self.issues)
        let ticket = try #require(try await tickets(jira).find("PROJ-7").ticket)
        #expect(ticket.url == "https://example.atlassian.net/browse/PROJ-7")
        let last = try #require(jira.requests.last)
        #expect(last.host + last.path == "api.atlassian.com/ex/jira/\(FakeJira.cloud)/rest/api/3/issue/PROJ-7")
    }

    @Test func theTokenGoesToNoAddressThatIsNoJiraSite() async throws {
        let jira = FakeJira { _ in .init(body: "<html>Hello</html>") }
        let status = try await tickets(jira, ["site": "jira.example.com", "email": "d@example.com", "token": "secret"]).status()
        #expect(status["account"]?["text"] == "There is no Jira Cloud site at jira.example.com.")
        #expect(status["account"]?["problem"] == true)
        #expect(jira.requests.count == 1)
        #expect(jira.requests.allSatisfy { $0.authorization == nil })
    }

    @Test func aSiteThatDoesNotExistIsSaidToBeNone() async throws {
        let jira = FakeJira { _ in .init(status: 404, body: "<html>Page unavailable</html>") }
        #expect(try await tickets(jira).status()["account"]?["text"] == "There is no Jira Cloud site at example.atlassian.net.")
    }

    @Test func aRedirectIsNotFollowed() async throws {
        let jira = FakeJira { request in
            request.path.hasSuffix("/myself") ? .init(status: 302, location: "https://elsewhere.example.com/myself") : nil
        }
        _ = try? await tickets(jira).standing()
        #expect(jira.requests.count == 2)
        #expect(jira.requests.allSatisfy { ["example.atlassian.net", "api.atlassian.com"].contains($0.host) })
    }

    @Test func theAccountsRowSaysWhoIsSignedIn() async throws {
        let row = try await tickets(FakeJira()).status()["account"]
        #expect(row?["text"] == "Signed in to example.atlassian.net as Dana Smith")
        #expect(row?["problem"] == false)
        #expect(try await tickets(FakeJira(), [:]).status()["account"]?["text"] == "Not signed in")
    }

    @Test func aTokenThatLacksAScopeIsSaidTo() async throws {
        let jira = FakeJira(.bad) { request in
            request.host == "api.atlassian.com"
                ? .init(status: 401, body: #"{"code":401,"message":"Unauthorized; scope does not match"}"#) : nil
        }
        let standing = try await tickets(jira).standing()
        #expect(standing.state == .signedOut)
        #expect(standing.message?.contains("lacks a scope") == true)
    }

    // MARK: What is not there

    @Test func aTicketIsMissingOnlyWhenTheSignInIsGood() async throws {
        let jira = FakeJira()
        let tickets = tickets(jira)
        #expect(try await tickets.find("PROJ-9") == TicketAnswer())
        // The token was revoked since.
        jira.use(.bad)
        let answer = try await tickets.find("PROJ-9")
        #expect(answer.ticket == nil)
        #expect(answer.standing?.state == .signedOut)
        #expect(answer.standing?.url == JiraTickets.tokenPage)
    }

    // MARK: What was pasted

    @Test(arguments: [
        ("https://example.atlassian.net/browse/PROJ-7", "example.atlassian.net", "PROJ-7"),
        // As Jira Cloud writes the address of a ticket that is opened by itself.
        ("https://example.atlassian.net/jira/browse/PROJ-7", "example.atlassian.net", "PROJ-7"),
        ("https://example.atlassian.net/jira/issues/proj-7?filter=1", "example.atlassian.net", "PROJ-7"),
        ("HTTP://Example.Atlassian.net/browse/proj-7?focusedCommentId=1#x", "example.atlassian.net", "PROJ-7"),
        ("https://jira.example.com/issues/A1_B-50", "jira.example.com", "A1_B-50"),
        ("https://example.atlassian.net/jira/software/c/projects/PROJ/issues/PROJ-7", "example.atlassian.net", "PROJ-7"),
        ("https://example.atlassian.net/jira/software/projects/PROJ/boards/1?a=b&selectedIssue=PROJ-7", "example.atlassian.net", "PROJ-7"),
        ("https://example.atlassian.net/x?selectedIssue=PROJ-7&c=d", "example.atlassian.net", "PROJ-7"),
    ])
    func aLinkNamesItsSiteAndItsKey(_ link: String, _ host: String, _ key: String) throws {
        let found = try #require(JiraTickets.link(link))
        #expect(found.host == host && found.key == key)
    }

    @Test(arguments: [
        "PROJ-7", "example.atlassian.net/browse/PROJ-7", "https://example.atlassian.net/browse/PROJ-7x",
        "https://example.atlassian.net/jira/software/projects/PROJ/boards/1", "https://example.atlassian.net/browse/PROJ-0",
        "see https://example.atlassian.net/browse/PROJ-7",
    ])
    func whatIsNoLinkToATicketIsNotTakenForOne(_ text: String) {
        #expect(JiraTickets.link(text) == nil)
    }

    @Test func aPastedLinkToTheSiteIsLookedUpByItsKey() async throws {
        let jira = FakeJira(.plain, Self.issues)
        let answer = try await tickets(jira).resolve("https://EXAMPLE.atlassian.net/browse/proj-7?focusedCommentId=1")
        #expect(answer.ticket?.key == "PROJ-7" && answer.standing == nil)
        #expect(jira.requests.last?.path == "/rest/api/3/issue/PROJ-7")
        #expect(try await tickets(jira).resolve("proj-7").ticket?.key == "PROJ-7")
    }

    @Test func aLinkToAnotherSiteIsNotLookedUpAndSaysWhichSiteIsTheUsers() async throws {
        let jira = FakeJira(.plain, Self.issues)
        let answer = try await tickets(jira).resolve("https://other.atlassian.net/browse/PROJ-7")
        #expect(answer == TicketAnswer(standing: TicketStanding(.ready, message: "Not a link to example.atlassian.net")))
        #expect(jira.requests.isEmpty)
    }

    @Test func whatIsNotThereSaysWhereItWasLookedFor() async throws {
        let tickets = tickets(FakeJira())
        let missing = TicketAnswer(standing: TicketStanding(.ready, message: "No ticket PROJ-9 at example.atlassian.net"))
        #expect(try await tickets.resolve("proj-9") == missing)
        #expect(try await tickets.resolve("https://example.atlassian.net/browse/PROJ-9") == missing)
    }

    /// Whichever site it is to: that is not known before the sign-in is.
    @Test func aLinkPastedWithoutASignInWaitsForIt() async throws {
        let jira = FakeJira()
        for settings: JSON in [[:], ["site": "example.atlassian.net", "email": "dana@example.com"]] {
            for link in ["https://example.atlassian.net/browse/PROJ-7", "https://other.atlassian.net/browse/PROJ-7"] {
                let answer = try await tickets(jira, settings).resolve(link)
                #expect(answer.ticket == nil && answer.standing?.state == .signedOut)
            }
        }
        #expect(jira.requests.isEmpty)
    }

    @Test func aRefusedSignInIsNotTriedAgainAtOnce() async throws {
        let now = OSAllocatedUnfairLock(initialState: Date())
        let jira = FakeJira(.bad)
        let tickets = JiraTickets(client: jira.client { now.withLock { $0 } }, signIn: JiraSignIn(Self.settings))
        #expect(try await tickets.find("PROJ-1").standing?.state == .signedOut)
        let count = jira.requests.count
        #expect(try await tickets.find("PROJ-2").standing?.state == .signedOut)
        #expect(jira.requests.count == count)
        // Unless the user asks, or some time has gone by.
        _ = try await tickets.status()
        #expect(jira.requests.count == 2 * count)
        now.withLock { $0 += JiraClient.refusalTime }
        _ = try await tickets.find("PROJ-3")
        #expect(jira.requests.count == 3 * count)
    }

    @Test(arguments: [
        (FakeJira.Reply(status: 429), TicketStanding.State.unreachable), (.init(status: 503), .unreachable),
        (.init(isOffline: true), .unreachable), (.init(status: 403), .notAuthorized),
    ])
    func whatStandsInTheWay(_ reply: FakeJira.Reply, _ state: TicketStanding.State) async throws {
        let jira = FakeJira { $0.path.contains("/issue/") ? reply : nil }
        let answer = try await tickets(jira).find("PROJ-7")
        #expect(answer.ticket == nil)
        #expect(answer.standing?.state == state)
        #expect(answer.standing?.message?.contains("secret") == false)
    }

    @Test func nothingIsAskedWithoutASignInOrAKey() async throws {
        let jira = FakeJira()
        #expect(try await tickets(jira, [:]).find("PROJ-7").standing?.state == .signedOut)
        #expect(try await tickets(jira).find("../myself") == TicketAnswer())
        #expect(try await tickets(jira).ticket("other.atlassian.net/10042") == TicketAnswer())
        #expect(jira.requests.isEmpty)
    }

    @Test func aTicketIsReadAgainByItsIdWhereverItMoved() async throws {
        let jira = FakeJira(.plain, Self.issues)
        #expect(try await tickets(jira).ticket("example.atlassian.net/10042").ticket?.key == "PROJ-7")
        #expect(jira.requests.last?.path == "/rest/api/3/issue/10042")
    }

    // MARK: Comments

    @Test func commentsComeOldestFirstWithWhatTheyAnswer() async throws {
        func comment(_ id: Int, _ text: String, _ more: String = "") -> String {
            """
            {"id":"\(id)","author":{"displayName":"Dana Smith"},"created":"2026-12-24T01:40:5\(id).120+0000",\(more)
            "body":{"type":"doc","content":[{"type":"paragraph","content":[{"type":"text","text":"\(text)"}]}]}}
            """
        }
        let body = #"{"total":5,"comments":[\#(comment(3, "Reply", #""parentId":1,"#)),\#(comment(2, "Two")),\#(comment(1, "One"))]}"#
        let jira = FakeJira { $0.path.hasSuffix("/issue/10042/comment") ? .init(body: body) : nil }
        let answer = try await tickets(jira).comments(on: "example.atlassian.net/10042")
        #expect(answer.comments.map(\.id) == ["1", "2", "3"])
        #expect(answer.comments.map(\.parent) == [nil, nil, "1"])
        #expect(
            answer.comments.first
                == TicketComment(id: "1", author: .init(name: "Dana Smith"), body: "One", created: "2026-12-24T01:40:51.120+00:00"))
        #expect(answer.omitted == 2)
        #expect(jira.requests.last?.query["orderBy"] == "-created")
    }

    @Test func commentsThatCannotBeReadSayWhy() async throws {
        #expect(try await tickets(FakeJira()).comments(on: "example.atlassian.net/10042") == TicketComments())
        #expect(try await tickets(FakeJira()).comments(on: "other.atlassian.net/10042") == TicketComments())
        #expect(try await tickets(FakeJira(.bad)).comments(on: "example.atlassian.net/10042").standing?.state == .signedOut)
    }

    // MARK: Searching

    @Test func aSearchFindsAKeyAndWords() async throws {
        let jira = FakeJira { request in
            request.path.hasSuffix("/search/jql") ? .init(body: "{\"issues\":[\(Self.issue)],\"isLast\":true}") : Self.issues(request)
        }
        let found = try await tickets(jira).search("PROJ-7")
        #expect(found.tickets.map(\.key) == ["PROJ-7"])
        #expect(found.tickets.allSatisfy { $0.description == nil })
        #expect(try await tickets(jira).search("login").tickets.count == 1)
        #expect(jira.requests.last?.query["jql"] == #"text ~ "login*" ORDER BY updated DESC"#)
    }

    @Test func aSearchCannotBecomeAnotherQuery() {
        #expect(JiraTickets.query(#"a" OR project = X \ "#) == #"text ~ "a OR project X*" ORDER BY updated DESC"#)
        #expect(JiraTickets.query("!?") == nil)
        #expect(JiraTickets.query("")?.contains("currentUser()") == true)
    }

    // MARK: The key pattern

    @Test func everyProjectFillsThePattern() async throws {
        let jira = FakeJira { request in
            guard request.path.hasSuffix("/project/search") else { return nil }
            let start = Int(request.query["startAt"] ?? "") ?? 0
            let projects = (start..<min(start + 50, 120)).map { #"{"key":"P\#($0)","projectKeys":["P\#($0)","OLD\#($0)"]}"# }
            return .init(body: #"{"values":[\#(projects.joined(separator: ","))],"isLast":\#(start >= 100)}"#)
        }
        let blanks = try await tickets(jira).blanks()
        #expect(blanks["site"] == ["example.atlassian.net"])
        #expect(blanks["project"]?.count == 240)
        #expect(Set(blanks["project"] ?? []).isSuperset(of: ["P0", "P119", "OLD119"]))
        await #expect(throws: PluginServer.Refusal.self) { try await tickets(FakeJira(.bad)).blanks() }
    }
}
