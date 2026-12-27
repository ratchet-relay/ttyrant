import Foundation

/// A ticket as a plugin tells the app of it. The app defines the fields, so
/// that every platform's tickets look the same.
public struct Ticket: Codable, Equatable, Sendable {
    public struct Status: Codable, Equatable, Sendable {
        public enum Category: String, Codable, Sendable {
            case toDo = "todo"
            case inProgress = "in_progress"
            case done
        }

        /// The platform's own word for it.
        public var name: String
        public var category: Category

        public init(name: String, category: Category) {
            self.name = name
            self.category = category
        }
    }

    public struct Person: Codable, Equatable, Sendable {
        public var name: String

        public init(name: String) { self.name = name }
    }

    /// What only one platform has. The app shows it and does nothing else with it.
    public struct Detail: Codable, Equatable, Sendable {
        public var label: String
        public var value: String

        public init(label: String, value: String) {
            self.label = label
            self.value = value
        }
    }

    /// What the plugin knows it by. It means nothing to the app.
    public var id: String
    /// What people call it, such as `PROJ-123`.
    public var key: String
    public var title: String
    public var url: String
    public var status: Status

    public var type: String?
    public var assignee: Person?
    /// Markdown. Left out of what a search finds.
    public var description: String?
    public var extra: [Detail]?
    /// The capabilities the plugin declares that cannot be used on this
    /// ticket, each with the reason to show.
    public var unavailable: [String: String]?
    /// How many comments it has. Nil when the plugin does not say.
    public var commentCount: Int?

    public init(
        id: String, key: String, title: String, url: String, status: Status, type: String? = nil,
        assignee: Person? = nil, description: String? = nil, extra: [Detail]? = nil, unavailable: [String: String]? = nil,
        commentCount: Int? = nil
    ) {
        self.id = id
        self.key = key
        self.title = title
        self.url = url
        self.status = status
        self.type = type
        self.assignee = assignee
        self.description = description
        self.extra = extra
        self.unavailable = unavailable
        self.commentCount = commentCount
    }
}

/// Whether a plugin can get at its tickets, and what the user can do when not.
public struct TicketStanding: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable {
        case ready
        /// Something it needs is not on this Mac.
        case missing
        case signedOut = "signed_out"
        /// The user is signed in, but not allowed in there.
        case notAuthorized = "not_authorized"
        /// The platform did not answer, or not now. Worth trying again later.
        case unreachable
    }

    public var state: State
    /// What is wrong and what to do, for the user.
    public var message: String?
    /// Where to do it.
    public var url: String?
    /// For how many seconds from now the platform wants to be left alone, when
    /// it said so. Until then the app asks for nothing the user did not ask for.
    public var retryAfter: Double?

    public init(_ state: State, message: String? = nil, url: String? = nil, retryAfter: Double? = nil) {
        self.state = state
        self.message = message
        self.url = url
        self.retryAfter = retryAfter
    }
}

/// What a plugin answers when asked for one ticket. With neither, there is
/// no such ticket, or the user may not see it. A standing that is ready says
/// the same, and its message, if any, tells the user where was looked.
public struct TicketAnswer: Codable, Equatable, Sendable {
    public var ticket: Ticket?
    /// Why it is not known whether there is one.
    public var standing: TicketStanding?

    public init(ticket: Ticket? = nil, standing: TicketStanding? = nil) {
        self.ticket = ticket
        self.standing = standing
    }
}

/// What a plugin answers to a search.
public struct TicketResults: Codable, Equatable, Sendable {
    public var tickets: [Ticket]
    /// Why it could not search.
    public var standing: TicketStanding?

    public init(tickets: [Ticket] = [], standing: TicketStanding? = nil) {
        self.tickets = tickets
        self.standing = standing
    }
}

/// A comment on a ticket.
public struct TicketComment: Codable, Equatable, Sendable {
    /// What the plugin knows it by. It means nothing to the app.
    public var id: String
    /// The id of the comment it answers, for a platform that says which one that is.
    public var parent: String?
    public var author: Ticket.Person?
    /// Markdown.
    public var body: String
    /// When it was written, in ISO 8601.
    public var created: String?
    /// Its own page, or its place on the ticket's.
    public var url: String?

    public init(
        id: String, parent: String? = nil, author: Ticket.Person? = nil, body: String, created: String? = nil,
        url: String? = nil
    ) {
        self.id = id
        self.parent = parent
        self.author = author
        self.body = body
        self.created = created
        self.url = url
    }
}

/// What a plugin answers when asked for a ticket's comments.
public struct TicketComments: Codable, Equatable, Sendable {
    /// Oldest first.
    public var comments: [TicketComment]
    /// How many more the ticket has that are not among them.
    public var omitted: Int?
    /// Why it could not get them.
    public var standing: TicketStanding?

    public init(comments: [TicketComment] = [], omitted: Int? = nil, standing: TicketStanding? = nil) {
        self.comments = comments
        self.omitted = omitted
        self.standing = standing
    }
}

/// A move a ticket can make from where it is, for the user who asks.
public struct TicketMove: Codable, Equatable, Sendable {
    /// What the plugin knows it by. It means nothing to the app.
    public var id: String
    /// The platform's own word for the move, which can differ from the status it leads to.
    public var name: String
    /// Where it leads.
    public var status: Ticket.Status?
    /// It asks for more than the move itself, such as a resolution. The app
    /// does not make it, and opens the ticket in the browser instead.
    public var asksForMore: Bool?

    public init(id: String, name: String, status: Ticket.Status? = nil, asksForMore: Bool? = nil) {
        self.id = id
        self.name = name
        self.status = status
        self.asksForMore = asksForMore
    }
}

/// What a plugin answers when asked for the moves a ticket can make now.
public struct TicketMoves: Codable, Equatable, Sendable {
    public var moves: [TicketMove]
    /// Why it could not get them.
    public var standing: TicketStanding?

    public init(moves: [TicketMove] = [], standing: TicketStanding? = nil) {
        self.moves = moves
        self.standing = standing
    }
}

/// What a plugin answers when asked to change a ticket: to move it, or to
/// add a comment. It never tries a change twice.
public struct TicketChange: Codable, Equatable, Sendable {
    public enum Outcome: String, Codable, Sendable {
        case done
        /// The platform would not, and nothing changed.
        case refused
        /// The platform's answer never came, so it may have gone through.
        case unknown
    }

    public var outcome: Outcome
    /// The platform's reason, for the user.
    public var message: String?
    /// What stands in the way, when that is why.
    public var standing: TicketStanding?

    public init(_ outcome: Outcome, message: String? = nil, standing: TicketStanding? = nil) {
        self.outcome = outcome
        self.message = message
        self.standing = standing
    }
}
