import Foundation

/// A ticket a plugin has read by itself.
public struct TicketReading: Codable, Equatable, Sendable {
    /// What the plugin knows the ticket by, as the context names it.
    public var id: String
    /// When the plugin began to ask, in seconds since 1970. What the user has
    /// changed since is not in it.
    public var asked: Double
    public var answer: TicketAnswer
    /// Only of a ticket that is open to be read, as are its moves.
    public var comments: TicketComments?
    public var moves: TicketMoves?

    public init(
        id: String, asked: Date, answer: TicketAnswer = TicketAnswer(), comments: TicketComments? = nil, moves: TicketMoves? = nil
    ) {
        self.id = id
        self.asked = asked.timeIntervalSince1970
        self.answer = answer
        self.comments = comments
        self.moves = moves
    }
}

/// What a plugin that provides `tickets` tells unasked: the content of its `PluginUpdate`.
public struct TicketUpdate: Codable, Equatable, Sendable {
    public var tickets: [TicketReading]

    public init(tickets: [TicketReading]) { self.tickets = tickets }
}
