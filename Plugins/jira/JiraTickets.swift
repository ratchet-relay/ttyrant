import Foundation
import PluginKit
import RegexBuilder

/// Answers the app's questions about tickets with Jira's.
struct JiraTickets: Sendable {
    let client: JiraClient
    /// Nil when the user has not signed in.
    let signIn: JiraSignIn?

    static var handlers: [String: PluginServer.Handler] {
        @Sendable func jira(_ call: PluginServer.Call) -> JiraTickets {
            JiraTickets(client: .shared, signIn: JiraSignIn(call.settings))
        }
        return [
            "tickets/resolve": { params, call in try JSON(encoding: await jira(call).resolve(params["text"]?.text ?? "")) },
            "tickets/ticket": { params, call in try JSON(encoding: await jira(call).ticket(params["id"]?.text ?? "")) },
            "tickets/search": { params, call in try JSON(encoding: await jira(call).search(params["text"]?.text ?? "")) },
            "tickets/comments": { params, call in try JSON(encoding: await jira(call).comments(on: params["id"]?.text ?? "")) },
            "tickets/standing": { _, call in try JSON(encoding: await jira(call).standing()) },
            "tickets/blanks": { _, call in try JSON(encoding: await jira(call).blanks()) },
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
            /\/(?:browse|issues|jira\/[a-z]+\/(?:c\/)?projects\/[a-z0-9_]+\/issues)\//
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
                    ["project", "search"], ["startAt": String(start), "maxResults": "50", "expand": "projectKeys"], as: signIn)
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
        case .limited, .unreachable: TicketStanding(.unreachable, message: words)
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
            status: .init(name: fields.status.name, category: category), type: fields.issuetype?.name,
            assignee: fields.assignee.map { .init(name: $0.displayName) },
            description: description.isEmpty ? nil : description, extra: extra.isEmpty ? nil : extra,
            commentCount: fields.comment?.total)
    }

    private var category: Ticket.Status.Category {
        switch fields.status.statusCategory?.key {
        case "done": .done
        case "indeterminate": .inProgress
        default: .toDo
        }
    }
}
