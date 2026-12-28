import Foundation
import PluginKit

/// A plugin asked for its tickets. It gets the text that matched, where that
/// was and the repository's remote, never what was around it.
public struct TicketSource: Sendable {
    /// The plugin's answer is not what was asked for.
    public struct BadAnswer: Error, Equatable {
        /// It answers a change, which may have gone through all the same.
        public var mayHaveChanged = false
    }

    public static let role = PluginRole.tickets.rawValue
    static let resolve = PluginMethod(role: role, name: "resolve")
    static let ticket = PluginMethod(role: role, name: "ticket")
    static let search = PluginMethod(role: role, name: "search", capability: "search")
    /// Only asked of a plugin whose patterns have blanks.
    static let blanks = PluginMethod(role: role, name: "blanks")
    static let comments = PluginMethod(role: role, name: "comments", capability: "comments.read")
    static let standing = PluginMethod(role: role, name: "standing")
    static let moves = PluginMethod(role: role, name: "moves", capability: "status.change")
    static let move = PluginMethod(role: role, name: "move", capability: "status.change", changes: true)
    static let addComment = PluginMethod(role: role, name: "addComment", capability: "comments.add", changes: true)
    /// A comment can be added under another.
    static let reply = "comments.reply"

    private let supervisor: PluginSupervisor

    /// Nil for a plugin that has no tickets.
    public init?(_ supervisor: PluginSupervisor) {
        guard supervisor.plugin.manifest.declares(nil, for: Self.role) else { return nil }
        self.supervisor = supervisor
    }

    /// The ticket a matched text stands for.
    public func resolve(_ text: String, from place: TicketPattern.Place, remote: String?) async throws -> TicketAnswer {
        // So that the user can see what a plugin was sent.
        supervisor.log.note("Asked for the ticket \"\(text)\" (\(place.rawValue)).")
        return try checked(
            await ask(Self.resolve, ["text": .string(text), "place": .string(place.rawValue)], remote))
    }

    /// A ticket as it is now, by the id the plugin gave it.
    public func ticket(_ id: String) async throws -> TicketAnswer {
        try checked(await ask(Self.ticket, ["id": .string(id)], nil))
    }

    public func search(_ text: String, remote: String?) async throws -> TicketResults {
        let results: TicketResults = try await ask(Self.search, ["text": .string(text)], remote)
        guard results.tickets.allSatisfy(\.isUsable) else { throw BadAnswer() }
        return results
    }

    /// What goes in the blanks of its patterns, by their names. `again` says
    /// that there is something in them already, from an hour ago or more: a
    /// plugin that is to ask for nothing by itself refuses then.
    public func blanks(again: Bool = false) async throws -> [String: [String]] {
        try await ask(Self.blanks, again ? ["again": true] : [:], nil)
    }

    /// Whether the plugin says that it can read comments.
    public var readsComments: Bool { declares(Self.comments.capability) }

    /// The comments on a ticket, by the id the plugin gave the ticket.
    public func comments(on id: String) async throws -> TicketComments {
        let answer: TicketComments = try await ask(Self.comments, ["id": .string(id)], nil)
        guard answer.isUsable else { throw BadAnswer() }
        return answer
    }

    /// Whether the plugin says that it can move a ticket to another status.
    public var changesStatus: Bool { declares(Self.move.capability) }
    /// Whether the plugin says that it can add comments.
    public var addsComments: Bool { declares(Self.addComment.capability) }
    /// Whether the plugin says that it can add a comment under another.
    public var replies: Bool { addsComments && declares(Self.reply) }

    private func declares(_ capability: String?) -> Bool { supervisor.plugin.manifest.declares(capability, for: Self.role) }

    /// The moves a ticket can make now, by the id the plugin gave the ticket.
    public func moves(of id: String) async throws -> TicketMoves {
        let answer: TicketMoves = try await ask(Self.moves, ["id": .string(id)], nil)
        guard answer.isUsable else { throw BadAnswer() }
        return answer
    }

    /// Makes one of the moves the plugin listed. Asked once: a failure is never tried again.
    public func move(_ id: String, by move: String) async throws -> TicketChange {
        supervisor.log.note("Asked to move the ticket \"\(id)\" (\(move)).")
        return try await change(Self.move, ["id": .string(id), "move": .string(move)])
    }

    /// Adds a comment, under the one `parent` names when there is one. Asked
    /// once: a failure is never tried again.
    public func addComment(_ body: String, to id: String, under parent: String? = nil) async throws -> TicketChange {
        var params: [String: JSON] = ["id": .string(id), "body": .string(body)]
        if let parent {
            // Never at the top level in place of a reply.
            guard replies else { throw PluginError.notDeclared }
            params["parent"] = .string(parent)
        }
        supervisor.log.note("Asked to add a comment to the ticket \"\(id)\".")
        return try await change(Self.addComment, params)
    }

    private func change(_ method: PluginMethod, _ params: [String: JSON]) async throws -> TicketChange {
        let result = try await supervisor.call(method, .object(params))
        do {
            return try result.decoded()
        } catch {
            throw BadAnswer(mayHaveChanged: true)
        }
    }

    /// Whether it can get at the tickets, those of the remote's repository when there is one.
    public func standing(remote: String?) async throws -> TicketStanding {
        try await ask(Self.standing, [:], remote)
    }

    private func ask<Answer: Decodable>(
        _ method: PluginMethod, _ params: [String: JSON], _ remote: String?
    ) async throws -> Answer {
        var params = params
        if let remote { params["remote"] = .string(Self.withoutCredentials(remote)) }
        let result = try await supervisor.call(method, .object(params))
        do {
            return try result.decoded()
        } catch {
            throw BadAnswer()
        }
    }

    /// What a plugin has read by itself, from the content of its update.
    public static func readings(in content: JSON) throws -> [TicketReading] {
        let update: TicketUpdate = try content.decoded()
        for reading in update.tickets {
            guard !reading.id.isEmpty, reading.answer.ticket?.isUsable ?? true, reading.comments?.isUsable ?? true,
                reading.moves?.isUsable ?? true
            else { throw BadAnswer() }
        }
        return update.tickets
    }

    private func checked(_ answer: TicketAnswer) throws -> TicketAnswer {
        guard answer.ticket?.isUsable ?? true else { throw BadAnswer() }
        return answer
    }

    /// Some remotes have a token or a password in them.
    public static func withoutCredentials(_ remote: String) -> String {
        remote.replacingOccurrences(of: "^([A-Za-z][A-Za-z0-9+.-]*://)[^/]*@", with: "$1", options: .regularExpression)
    }
}

extension Ticket {
    /// Whether it has what every ticket must have, and a link that only opens a page.
    fileprivate var isUsable: Bool {
        guard ![id, key, title, status.name].contains(where: \.isEmpty), let url = URL(string: url) else { return false }
        return ["https", "http"].contains(url.scheme?.lowercased()) && url.host() != nil
    }
}

extension TicketComments {
    fileprivate var isUsable: Bool {
        let ids = comments.map(\.id)
        return !ids.contains("") && Set(ids).count == ids.count
    }
}

extension TicketMoves {
    fileprivate var isUsable: Bool {
        let ids = moves.map(\.id)
        return !ids.contains("") && Set(ids).count == ids.count && !moves.contains(where: \.name.isEmpty)
    }
}
