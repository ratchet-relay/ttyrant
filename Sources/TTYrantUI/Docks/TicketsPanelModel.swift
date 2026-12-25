import AppKit
import Observation
import PluginHost
import PluginKit
import TTYrantKit

/// The ticket a window's Tickets panel shows, read through its plugin.
@MainActor
@Observable
final class TicketsPanelModel {
    /// Why something could not be read, for the user.
    struct Problem: Equatable {
        var message: String
        var url: String?
    }

    /// A comment with its Markdown read, and how deep it is under those it answers.
    struct Comment: Identifiable, Equatable, Sendable {
        var id: String { comment.id }
        var comment: TicketComment
        var depth: Int
        var blocks: [MarkdownBlock]
        var created: Date?
    }

    /// What is known of a ticket. What was read stays when reading it again fails.
    struct Known: Equatable {
        /// As the agent lists it, until its plugin has said more.
        var listed: AgentTicket
        var ticket: Ticket?
        var description: [MarkdownBlock] = []
        /// When the ticket was last read.
        var read: Date?
        var problem: Problem?
        /// Nil until they were read.
        var comments: [Comment]?
        /// What `comments` was made from.
        fileprivate var answer: TicketComments?
        var omitted = 0
        var commentsProblem: Problem?
        /// Why this ticket's comments cannot be read, though the plugin reads comments.
        var commentsUnavailable: String? { ticket?.unavailable?["comments.read"] }
    }

    let finder: TicketFinder
    var font = NSFont.systemFont(ofSize: 13)
    var codeFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    @ObservationIgnored var onHide: () -> Void = {}

    private(set) var shown: Known?
    private(set) var isLoading = false

    /// Those shown before, to have at once when they are shown again; the latest last.
    @ObservationIgnored private var earlier: [Known] = []
    private static let earlierLimit = 20
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private var tried: Date?

    /// How long after a failure the ticket on show is read again.
    static let retryDelay: TimeInterval = 60

    init(finder: TicketFinder) { self.finder = finder }

    /// Whether the plugin of the ticket on show reads comments.
    var readsComments: Bool { plugin?.comments != nil || shown?.comments != nil }

    private var plugin: TicketPlugin? { finder.plugins().first { $0.id == shown?.listed.plugin } }

    /// Shows a ticket: what is known of it at once, and the rest as it arrives.
    func show(_ ticket: AgentTicket) {
        if shown?.listed.id != ticket.id {
            if let shown {
                earlier.append(shown)
                if earlier.count > Self.earlierLimit { earlier.removeFirst() }
            }
            let index = earlier.firstIndex { $0.listed.id == ticket.id }
            shown = index.map { earlier.remove(at: $0) } ?? Known(listed: ticket)
        }
        load()
    }

    /// Reads the ticket on show again, when that was a while ago or did not work.
    func refresh() {
        guard let shown, !isLoading else { return }
        let failed = shown.problem != nil || shown.commentsProblem != nil
        let delay = failed ? Self.retryDelay : TicketFinder.refreshDelay
        if tried.map({ -$0.timeIntervalSinceNow >= delay }) ?? true { load() }
    }

    /// Reads the ticket on show, instead of any reading under way.
    func load() {
        loading?.cancel()
        guard let listed = shown?.listed else { return }
        tried = Date()
        guard let plugin else {
            loading = nil
            isLoading = false
            shown?.problem = Problem(message: "The plugin this ticket is from is off.")
            return
        }
        isLoading = true
        loading = Task {
            async let ticket: Void = readTicket(listed, plugin)
            async let comments: Void = readComments(listed, plugin)
            _ = await (ticket, comments)
            if !Task.isCancelled { isLoading = false }
        }
    }

    private func readTicket(_ listed: AgentTicket, _ plugin: TicketPlugin) async {
        do {
            let answer = try await plugin.ticket(listed.ticket)
            let blocks = await Self.blocks(answer.ticket?.description ?? "")
            // Canceled, another ticket may be on show.
            guard !Task.isCancelled else { return }
            guard let ticket = answer.ticket else {
                shown?.problem = Self.problem(
                    answer.standing, otherwise: "This ticket is not there anymore, or you can no longer see it.")
                return
            }
            let now = AgentTicket(ticket, plugin: plugin.id, reason: listed.reason)
            if shown?.ticket != ticket {
                shown?.ticket = ticket
                shown?.description = blocks
                shown?.listed.update(from: now)
            }
            shown?.read = Date()
            shown?.problem = nil
            // The agents' lists have it as it is now too.
            finder.change { $0.update(ticket: listed.id, from: now) }
        } catch {
            guard !Task.isCancelled else { return }
            shown?.problem = Problem(message: plugin.describe(error))
        }
    }

    private func readComments(_ listed: AgentTicket, _ plugin: TicketPlugin) async {
        guard let read = plugin.comments else { return }
        do {
            let answer = try await read(listed.ticket)
            guard !Task.isCancelled else { return }
            if let standing = answer.standing, standing.state != .ready {
                shown?.commentsProblem = Self.problem(standing, otherwise: "The comments could not be read.")
                return
            }
            if shown?.answer != answer {
                let comments = await Self.threads(answer.comments)
                guard !Task.isCancelled else { return }
                shown?.comments = comments
                shown?.omitted = max(answer.omitted ?? 0, 0)
                shown?.answer = answer
            }
            shown?.commentsProblem = nil
        } catch {
            guard !Task.isCancelled else { return }
            shown?.commentsProblem = Problem(message: plugin.describe(error))
        }
    }

    private static func problem(_ standing: TicketStanding?, otherwise message: String) -> Problem {
        Problem(message: standing?.message ?? message, url: standing?.url)
    }

    // MARK: Off the main thread

    @concurrent private nonisolated static func blocks(_ markdown: String) async -> [MarkdownBlock] { parse(markdown) }

    private nonisolated static func parse(_ markdown: String) -> [MarkdownBlock] {
        MarkdownBlock.parse(markdown).filter {
            // Notes to who writes the ticket, which templates are full of.
            guard case .html(let html) = $0 else { return true }
            let text = html.trimmingCharacters(in: .whitespacesAndNewlines)
            return !(text.hasPrefix("<!--") && text.hasSuffix("-->"))
        }
    }

    /// Each comment, with those that answer it right after it.
    @concurrent nonisolated static func threads(_ comments: [TicketComment]) async -> [Comment] {
        let ids = Set(comments.map(\.id))
        var replies: [String: [TicketComment]] = [:]
        var roots: [TicketComment] = []
        for comment in comments {
            if let parent = comment.parent, ids.contains(parent) {
                replies[parent, default: []].append(comment)
            } else {
                roots.append(comment)
            }
        }
        var threads: [Comment] = []
        var placed: Set<String> = []
        func place(_ start: TicketComment) {
            var waiting = [(start, 0)]
            while let (comment, depth) = waiting.popLast() {
                guard placed.insert(comment.id).inserted else { continue }
                threads.append(Comment(
                    comment: comment, depth: depth, blocks: parse(comment.body), created: comment.created.flatMap(date)))
                waiting += (replies[comment.id] ?? []).reversed().map { ($0, depth + 1) }
            }
        }
        roots.forEach(place)
        // Those that answer each other in a circle have no root. None is lost.
        comments.forEach { if !placed.contains($0.id) { place($0) } }
        return threads
    }

    nonisolated static func date(_ text: String) -> Date? {
        (try? Date.ISO8601FormatStyle().parse(text))
            ?? (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text))
    }
}
