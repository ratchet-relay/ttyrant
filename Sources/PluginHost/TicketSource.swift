import Foundation
import PluginKit

/// A plugin asked for its tickets. It gets the text that matched, where that
/// was and the repository's remote, never what was around it.
public struct TicketSource: Sendable {
    /// The plugin's answer is not what was asked for.
    public struct BadAnswer: Error, Equatable {}

    static let role = PluginRole.tickets.rawValue
    static let resolve = PluginMethod(role: role, name: "resolve")
    static let ticket = PluginMethod(role: role, name: "ticket")
    static let search = PluginMethod(role: role, name: "search", capability: "search")
    /// Only asked of a plugin whose patterns have blanks.
    static let blanks = PluginMethod(role: role, name: "blanks")
    static let comments = PluginMethod(role: role, name: "comments", capability: "comments.read")
    static let standing = PluginMethod(role: role, name: "standing")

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

    /// What goes in the blanks of its patterns, by their names.
    public func blanks() async throws -> [String: [String]] { try await ask(Self.blanks, [:], nil) }

    /// Whether the plugin says that it can read comments.
    public var readsComments: Bool { supervisor.plugin.manifest.declares(Self.comments.capability, for: Self.role) }

    /// The comments on a ticket, by the id the plugin gave the ticket.
    public func comments(on id: String) async throws -> TicketComments {
        let answer: TicketComments = try await ask(Self.comments, ["id": .string(id)], nil)
        let ids = answer.comments.map(\.id)
        guard !ids.contains(""), Set(ids).count == ids.count else { throw BadAnswer() }
        return answer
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
