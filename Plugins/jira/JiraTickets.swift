import Foundation
import PluginKit
import RegexBuilder

/// Answers the app's questions about tickets with Jira's.
struct JiraTickets: TicketReader {
    let client: JiraClient
    /// Nil when the user has not signed in.
    let signIn: JiraSignIn?

    static var handlers: [String: PluginServer.Handler] {
        @Sendable func jira(_ call: PluginServer.Call) -> JiraTickets { Jira.tickets(call.app) }
        return [
            "tickets/resolve": { params, call in
                let asked = Date()
                let answer = try await jira(call).resolve(params["text"]?.text ?? "")
                await Jira.desk(call.app).found(answer, asked: asked)
                return try JSON(encoding: answer)
            },
            "tickets/ticket": { params, call in
                try JSON(encoding: await Jira.desk(call.app).ticket(params["id"]?.text ?? ""))
            },
            "tickets/search": { params, call in try JSON(encoding: await jira(call).search(params["text"]?.text ?? "")) },
            "tickets/comments": { params, call in 
                try JSON(encoding: await Jira.desk(call.app).comments(on: params["id"]?.text ?? ""))
             },
            "tickets/moves": { params, call in try JSON(encoding: await jira(call).moves(of: params["id"]?.text ?? "")) },
            "tickets/move": { params, call in
                try JSON(encoding: await jira(call).move(params["id"]?.text ?? "", by: params["move"]?.text ?? ""))
            },
            "tickets/addComment": { params, call in
                try JSON(
                    encoding: await jira(call).addComment(
                        params["body"]?.text ?? "", to: params["id"]?.text ?? "", under: params["parent"]?.text))
            },
            "tickets/standing": { _, call in try JSON(encoding: await jira(call).standing()) },
            "tickets/blanks": { params, call in
                // The app has some, and asks by itself. Without any, no ticket would be found.
                if params["again"] == true, Jira.asksNothingUnasked(call.settings) {
                    throw PluginServer.Refusal("Nothing is asked of Jira now but what the user asks for.")
                }
                return try JSON(encoding: await jira(call).blanks())
            },
            "settings/status": { _, call in try await jira(call).status() },
        ]
    }

    // MARK: Asking

    private static let fields = "summary,status,issuetype,assignee,labels,priority,parent"

    /// The ticket a text names: a key, or a link the user pasted, which the
    /// app takes for one of any site, as it is found before the sign-in is
    /// known. When there is none, it says where it looked.
    func resolve(_ text: String) async throws -> TicketAnswer {
        let link = Self.link(text)
        // Whose site a link is to cannot be said without one.
        guard let signIn else { return try await find(link?.key ?? text) }
        if let link, link.host != signIn.site {
            // Not looked up: the same key at the user's site is another ticket.
            return TicketAnswer(standing: TicketStanding(.ready, message: "Not a link to \(signIn.site)"))
        }
        let key = link?.key ?? text
        var answer = try await find(key)
        if answer == TicketAnswer() {
            answer.standing = TicketStanding(.ready, message: "No ticket \(key.uppercased()) at \(signIn.site)")
        }
        return answer
    }

    /// The site and the key of a link to a ticket, or to a board with one
    /// open, as the patterns for pasted links in the manifest match them.
    static func link(_ text: String) -> (host: String, key: String)? {
        let key = /[a-z][a-z0-9_]+-[1-9][0-9]{0,8}/
        let host = /[a-z0-9-]+(?:\.[a-z0-9-]+)+/
        let page = Regex {
            /https?:\/\//
            Capture { host }
            /\/(?:(?:jira\/)?(?:browse|issues)|jira\/[a-z]+\/(?:c\/)?projects\/[a-z0-9_]+\/issues)\//
            Capture { key }
            /(?:[\/?#].*)?/
        }
        let board = Regex {
            /https?:\/\//
            Capture { host }
            /\/[^\s?#]*\?(?:[^\s#]*&)?selectedIssue=/
            Capture { key }
            /(?:[&#].*)?/
        }
        guard let match = text.wholeMatch(of: page.ignoresCase()) ?? text.wholeMatch(of: board.ignoresCase()) else { return nil }
        return (match.1.lowercased(), match.2.uppercased())
    }

    /// The ticket with a key. The app's other patterns leave nothing else of a link.
    func find(_ key: String) async throws -> TicketAnswer {
        guard key.wholeMatch(of: /[A-Za-z][A-Za-z0-9_]+-[0-9]{1,9}/) != nil else { return TicketAnswer() }
        return try await load(key.uppercased())
    }

    /// The ticket with an id of `Issue.ticket`, which stays the same when it
    /// moves to another project. One of a site signed in to before is not found.
    func ticket(_ id: String) async throws -> TicketAnswer {
        guard let number = number(of: id) else { return TicketAnswer() }
        return try await load(number)
    }

    /// Jira's own id of a ticket; nil for one of another site.
    private func number(of id: String) -> String? {
        let parts = id.split(separator: "/").map(String.init)
        guard parts.count == 2, parts[1].wholeMatch(of: /[0-9]+/) != nil, signIn == nil || signIn?.site == parts[0] else {
            return nil
        }
        return parts[1]
    }

    /// The latest hundred.
    func comments(on id: String) async throws -> TicketComments {
        struct Page: Decodable {
            var comments: [Comment]
            var total: Int?
        }
        guard let number = number(of: id) else { return TicketComments() }
        do {
            let page: Page = try await client.get(
                ["issue", number, "comment"], ["orderBy": "-created", "maxResults": "100"], as: signedIn())
            let omitted = (page.total ?? 0) - page.comments.count
            return TicketComments(
                comments: page.comments.reversed().map(\.comment), omitted: omitted > 0 ? omitted : nil)
        } catch JiraError.notFound {
            return TicketComments()
        } catch let error as JiraError {
            return TicketComments(standing: try Self.standing(error))
        }
    }

    private func load(_ name: String) async throws -> TicketAnswer {
        do {
            let signIn = try signedIn()
            let issue: Issue = try await client.get(["issue", name], ["fields": Self.fields + ",description,comment"], as: signIn)
            return TicketAnswer(ticket: issue.ticket(at: signIn.site))
        } catch JiraError.notFound {
            return TicketAnswer()
        } catch let error as JiraError {
            return TicketAnswer(standing: try Self.standing(error))
        }
    }

    /// Without a text, the user's own that are not done.
    func search(_ text: String) async throws -> TicketResults {
        struct Found: Decodable { var issues: [Issue] }
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let signIn = try signedIn()
            var tickets: [Ticket] = []
            // On its own, as a search for a key that is not there is an error.
            if let ticket = try await find(text).ticket { tickets.append(ticket) }
            if let query = Self.query(text) {
                let found: Found = try await client.get(
                    ["search", "jql"], ["jql": query, "fields": Self.fields, "maxResults": "20"], as: signIn)
                tickets += found.issues.map { $0.ticket(at: signIn.site) }.filter { new in !tickets.contains { $0.id == new.id } }
            }
            // The same as in what a search finds.
            for index in tickets.indices { tickets[index].description = nil }
            return TicketResults(tickets: tickets)
        } catch JiraError.notFound {
            return TicketResults()
        } catch let error as JiraError {
            return TicketResults(standing: try Self.standing(error))
        }
    }

    /// A search in Jira's own language for tickets with all the words; nil
    /// when there is no word in the text. Only letters and digits are kept:
    /// the rest has a meaning in a search.
    static func query(_ text: String) -> String? {
        guard !text.isEmpty else { return "assignee = currentUser() AND statusCategory != Done ORDER BY updated DESC" }
        let words = text.split { !$0.isLetter && !$0.isNumber }.prefix(20)
        guard !words.isEmpty else { return nil }
        // The last one may not be typed to its end.
        return "text ~ \"\(words.joined(separator: " "))*\" ORDER BY updated DESC"
    }

    // MARK: Changing

    /// A move as Jira answers it.
    private struct Transition: Decodable {
        var id: String
        var name: String
        var to: Issue.Status?
        /// Jira asks for more in a window of its own before it makes the move.
        var hasScreen: Bool?
        /// False for one the workflow has from here, but not now.
        var isAvailable: Bool?

        var move: TicketMove {
            TicketMove(id: id, name: name, status: to?.ticketStatus, asksForMore: hasScreen == true ? true : nil)
        }
    }

    private static let noSuchMove = TicketChange(.refused, message: "Jira has no such move for this ticket now.")
    private static let gone = TicketChange(.refused, message: "This ticket is not there anymore, or you may not change it.")
    private static let unanswered = TicketChange(.unknown, message: "Jira did not answer.")

    /// The moves the workflow lets this user make from where the ticket is.
    private func transitions(of number: String, as signIn: JiraSignIn) async throws -> [Transition] {
        struct Answer: Decodable { var transitions: [Transition] }
        let answer: Answer = try await client.get(["issue", number, "transitions"], as: signIn)
        return answer.transitions.filter { $0.isAvailable != false }
    }

    func moves(of id: String) async throws -> TicketMoves {
        guard let number = number(of: id) else { return TicketMoves() }
        do {
            return TicketMoves(moves: try await transitions(of: number, as: signedIn()).map(\.move))
        } catch JiraError.notFound {
            return TicketMoves()
        } catch let error as JiraError {
            return TicketMoves(standing: try Self.standing(error))
        }
    }

    func move(_ id: String, by move: String) async throws -> TicketChange {
        guard let number = number(of: id) else { return Self.gone }
        return try await change { signIn in
            // Read again: Jira would make a move with a window without asking for what the window asks.
            guard let now = try await transitions(of: number, as: signIn).first(where: { $0.id == move }), now.hasScreen != true
            else { return Self.noSuchMove }
            let wasAnswered = try await client.post(
                ["issue", number, "transitions"], ["transition": ["id": .string(move)]], as: signIn)
            return wasAnswered ? TicketChange(.done) : Self.unanswered
        }
    }

    /// Under `parent` when there is one. Jira's threads are one deep, so the
    /// answer to a reply goes under the comment that the reply answers.
    func addComment(_ body: String, to id: String, under parent: String?) async throws -> TicketChange {
        guard let number = number(of: id) else { return Self.gone }
        return try await change { signIn in
            var comment: [String: JSON] = ["body": await JiraMarkdown.comment(body)]
            if let parent {
                guard let first = try await thread(of: parent, on: number, as: signIn) else {
                    // Never at the top level in place of a reply.
                    return TicketChange(.refused, message: "The comment to reply to is not there anymore.")
                }
                comment["parentId"] = .integer(first)
            }
            let wasAnswered = try await client.post(["issue", number, "comment"], .object(comment), as: signIn)
            return wasAnswered ? TicketChange(.done) : Self.unanswered
        }
    }

    /// The first comment of the thread a comment is in, among the latest
    /// hundred, which are those the app shows; nil when it is not one of them.
    private func thread(of comment: String, on number: String, as signIn: JiraSignIn) async throws -> Int? {
        struct Page: Decodable { var comments: [Comment] }
        let page: Page = try await client.get(
            ["issue", number, "comment"], ["orderBy": "-created", "maxResults": "100"], as: signIn)
        guard let found = page.comments.first(where: { $0.id == comment }) else { return nil }
        return found.parentId ?? Int(found.id)
    }

    /// Why nothing was changed, of what `send` throws. Throws what the user can do nothing about.
    private func change(_ send: (JiraSignIn) async throws -> TicketChange) async throws -> TicketChange {
        do {
            return try await send(signedIn())
        } catch JiraError.notFound {
            return Self.gone
        } catch let error as JiraError {
            if case .other = error { return TicketChange(.refused, message: Self.words(error)) }
            let standing = try Self.standing(error)
            return TicketChange(.refused, message: standing.message, standing: standing)
        }
    }

    func standing() async throws -> TicketStanding {
        do {
            try await client.check(signedIn())
            return TicketStanding(.ready)
        } catch let error as JiraError {
            return try Self.standing(error)
        }
    }

    /// What the app's patterns look for: the site, and the keys of every
    /// project the user can see, with those the projects had before.
    func blanks() async throws -> [String: [String]] {
        struct Page: Decodable {
            struct Project: Decodable {
                var key: String
                var projectKeys: [String]?
            }
            var values: [Project]
            var isLast: Bool?
        }
        do {
            let signIn = try signedIn()
            var keys: Set<String> = []
            var start = 0
            // An end to it, should Jira never call a page the last.
            for _ in 0..<200 {
                let page: Page = try await client.get(
                    ["project", "search"], ["startAt": String(start), "maxResults": "50", "expand": "projectKeys"], as: signIn, for: "Listing projects")
                for project in page.values { keys.formUnion([project.key] + (project.projectKeys ?? [])) }
                start += page.values.count
                if page.isLast ?? true || page.values.isEmpty { break }
            }
            return ["site": [signIn.site], "project": keys.sorted()]
        } catch let error as JiraError {
            throw PluginServer.Refusal(try Self.standing(error).message ?? "Jira has no projects.")
        }
    }

    /// The account's row in Settings. Asks Jira each time, as the user may
    /// have changed something there.
    func status() async throws -> JSON {
        func row(_ text: String, isProblem: Bool) -> JSON { ["account": ["text": .string(text), "problem": .bool(isProblem)]] }
        do {
            let signIn = try signedIn()
            let user = try await client.check(signIn).user
            return row("Signed in to \(signIn.site) as \(user.isEmpty ? signIn.email : user)", isProblem: false)
        } catch JiraError.signedOut {
            return row("Not signed in", isProblem: false)
        } catch let error as JiraError {
            return row(Self.words(error), isProblem: true)
        }
    }

    private func signedIn() throws -> JiraSignIn {
        guard let signIn else { throw JiraError.signedOut }
        return signIn
    }

    // MARK: What stands in the way

    static let tokenPage = "https://id.atlassian.com/manage-profile/security/api-tokens"

    private static func words(_ error: JiraError) -> String {
        switch error {
        case .signedOut: "TTYrant is not signed in to Jira."
        case .refused:
            "Jira does not take this email and API token. The token may be mistyped, expired or revoked: Atlassian ends one after a year at most, or after 90 days without use."
        case .missingScopes: "The API token lacks a scope. It needs read:jira-work, write:jira-work and read:jira-user."
        case .noSite(let site): "There is no Jira Cloud site at \(site)."
        case .notAllowed: "Your Jira account is not allowed to do this."
        case .notFound: "Jira did not find it."
        case .limited: "Jira was asked too much in a short time. TTYrant can try again later."
        case .unreachable: "Jira could not be reached."
        case .other(let words): "Jira answered: \(words)"
        }
    }

    /// Throws what the user can do nothing about.
    private static func standing(_ error: JiraError) throws -> TicketStanding {
        let place = " on the Accounts page in Settings."
        let words = words(error)
        return switch error {
        case .signedOut: TicketStanding(.signedOut, message: words + " Sign in" + place)
        case .refused, .missingScopes:
            TicketStanding(.signedOut, message: words + " Create a new one and sign in again" + place, url: tokenPage)
        case .noSite: TicketStanding(.signedOut, message: words + " Sign in again" + place)
        case .notAllowed: TicketStanding(.notAuthorized, message: words)
        case .limited(let seconds): TicketStanding(.unreachable, message: words, retryAfter: seconds)
        case .unreachable: TicketStanding(.unreachable, message: words)
        case .notFound: TicketStanding(.ready)
        case .other: throw PluginServer.Refusal(words)
        }
    }
}

/// A comment as Jira answers it.
struct Comment: Decodable, Sendable {
    struct Person: Decodable { var displayName: String? }

    var id: String
    /// The comment it answers: a number, though ids are texts. Jira's reference does not have it.
    var parentId: Int?
    /// Nil when the account is gone.
    var author: Person?
    var body: JSON?
    var created: String?

    var comment: TicketComment {
        TicketComment(
            id: id, parent: parentId.map(String.init), author: author?.displayName.map { .init(name: $0) },
            body: body.map(JiraDocument.markdown) ?? "", created: created.map(Self.standard))
    }

    /// Jira writes the time zone as `+0000`, and ISO 8601 with colons in the time wants `+00:00`.
    static func standard(_ time: String) -> String {
        guard let zone = time.wholeMatch(of: /(.*[+-][0-9]{2})([0-9]{2})/) else { return time }
        return "\(zone.1):\(zone.2)"
    }
}

/// A ticket as Jira answers it.
struct Issue: Decodable, Sendable {
    struct Name: Decodable { var name: String }
    struct Person: Decodable { var displayName: String }
    struct Status: Decodable {
        struct Category: Decodable { var key: String }
        var name: String
        var statusCategory: Category?

        var ticketStatus: Ticket.Status {
            switch statusCategory?.key {
            case "done": .init(name: name, category: .done)
            case "indeterminate": .init(name: name, category: .inProgress)
            default: .init(name: name, category: .toDo)
            }
        }
    }
    struct Parent: Decodable {
        struct Fields: Decodable { var summary: String? }
        var key: String
        var fields: Fields?
    }
    struct Comments: Decodable { var total: Int? }
    struct Fields: Decodable {
        // Which fields there are is up to the project, but for these two.
        var summary: String
        var status: Status
        var issuetype: Name?
        var assignee: Person?
        var labels: [String]?
        var priority: Name?
        var parent: Parent?
        var description: JSON?
        var comment: Comments?
    }

    var id: String
    /// As it is now, also when it was asked for by one it had before.
    var key: String
    var fields: Fields

    func ticket(at site: String) -> Ticket {
        var extra: [Ticket.Detail] = []
        if let priority = fields.priority { extra.append(.init(label: "Priority", value: priority.name)) }
        if let labels = fields.labels, !labels.isEmpty {
            extra.append(.init(label: "Labels", value: labels.joined(separator: ", ")))
        }
        if let parent = fields.parent {
            extra.append(.init(label: "Parent", value: [parent.key, parent.fields?.summary].compactMap { $0 }.joined(separator: " ")))
        }
        let description = fields.description.map(JiraDocument.markdown) ?? ""
        return Ticket(
            id: "\(site)/\(id)", key: key, title: fields.summary, url: "https://\(site)/browse/\(key)",
            status: fields.status.ticketStatus, type: fields.issuetype?.name,
            assignee: fields.assignee.map { .init(name: $0.displayName) },
            description: description.isEmpty ? nil : description, extra: extra.isEmpty ? nil : extra,
            commentCount: fields.comment?.total)
    }
}
