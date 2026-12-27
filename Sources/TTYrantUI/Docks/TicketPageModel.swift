import AppKit
import Observation
import PluginHost
import PluginKit
import TTYrantKit

/// The ticket an agent's page shows, read through its plugin.
@MainActor
@Observable
final class TicketPageModel {
    /// Why something could not be read, for the user.
    struct Problem: Equatable {
        var message: String
        var url: String?
        var needsSignIn = false
    }

    /// A comment with its Markdown read, and how deep it is under those it answers.
    struct Comment: Identifiable, Equatable, Sendable {
        var id: String { comment.id }
        var comment: TicketComment
        var depth: Int
        var blocks: [MarkdownBlock]
        var created: Date?
    }

    /// The moves a ticket can make, as its plugin gave them when the ticket was read.
    struct Moves: Equatable {
        /// The status they are from.
        var from: Ticket.Status
        /// Nil until they arrived.
        var list: [TicketMove]?
        var problem: Problem?
    }

    /// A change on its way to the platform.
    enum Sending: Equatable {
        case move
        case comment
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

        /// Read with the ticket, to be there when their menu opens.
        var moves: Moves?
        var sending: Sending?
        /// Why the last move was not made, or that it is not known whether it was.
        var moveProblem: Problem?
        /// The comment being written. It stays until it was added.
        var draft = ""
        /// The comment the draft answers, if any.
        var replyingTo: String?
        /// Why the draft was not added, or that it is not known whether it was.
        var commentProblem: Problem?
    }

    let finder: TicketFinder
    var font = NSFont.systemFont(ofSize: 13)
    var codeFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)

    private(set) var shown: Known?
    private(set) var isLoading = false

    @ObservationIgnored private var loading: Task<Void, Never>?
    /// What the plugin read by itself, until it is shown.
    @ObservationIgnored private var taking: Task<Void, Never>?
    /// Whether it was ever read, or tried to.
    @ObservationIgnored private var wasTried = false
    /// Whether the last reading found no plugin to ask.
    @ObservationIgnored private var lacksPlugin = false

    init(finder: TicketFinder) { self.finder = finder }

    /// Whether the plugin of the ticket on show reads comments.
    var readsComments: Bool { plugin?.comments != nil || shown?.comments != nil }

    private var plugin: TicketPlugin? { finder.plugins().first { $0.id == shown?.listed.plugin } }

    /// Opens a ticket's page, which is where a move that asks for more is made.
    @ObservationIgnored var openInBrowser: (AgentTicket) -> Void = { $0.openInBrowser() }

    /// What a declared capability cannot be used for on the ticket on show; nil when it can.
    private func unavailable(_ capability: String) -> String? { shown?.ticket?.unavailable?[capability] }

    /// Whether the status on show opens a menu of moves. Not before the ticket was read.
    var movesStatus: Bool {
        plugin?.moves != nil && plugin?.move != nil && shown?.ticket != nil && statusUnavailable == nil
    }

    /// Why this ticket cannot be moved, though the plugin moves tickets.
    var statusUnavailable: String? { plugin?.move == nil ? nil : unavailable("status.change") }

    /// Whether a comment can be added to the ticket on show.
    var addsComments: Bool { plugin?.addComment != nil && shown?.ticket != nil && addingUnavailable == nil }

    /// Why no comment can be added to this ticket, though the plugin adds comments.
    var addingUnavailable: String? { plugin?.addComment == nil ? nil : unavailable("comments.add") }

    /// Whether a comment of the ticket on show can be answered.
    var replies: Bool { addsComments && plugin?.replies == true && unavailable("comments.reply") == nil }

    var draft: String {
        get { shown?.draft ?? "" }
        set { if shown != nil, shown?.sending != .comment { shown?.draft = newValue } }
    }

    /// Shows the page's ticket: what is known of it at once, and the rest as it arrives.
    func show(_ ticket: AgentTicket) {
        if shown == nil { shown = Known(listed: ticket) }
        load()
    }

    /// Puts back the ticket that was on show when the app quit. It is read
    /// once the page is on screen, so that a hidden one starts no plugin.
    func restore(_ ticket: AgentTicket) {
        guard shown == nil else { return }
        shown = Known(listed: ticket)
    }

    /// Reads the ticket on show if its plugin could not be asked before, or had no sign-in.
    func pluginsReady() {
        let lackedSignIn = [shown?.problem, shown?.commentsProblem].contains { $0?.needsSignIn == true }
        if lacksPlugin ? plugin != nil || isLoading : lackedSignIn { load() }
    }

    /// Why there is no sign-in for the ticket on show, though the user is signed in.
    var signInTrouble: SignInTrouble? { shown.flatMap { finder.signInTrouble($0.listed.plugin) } }

    /// Has the plugin keep up with the ticket on show while the page is on
    /// screen, until the task is canceled. The page reads it only the first
    /// time: with each switch of tabs it would be read again.
    func keepCurrent() async {
        guard let id = shown?.listed.id else { return }
        if !wasTried { load() }
        await finder.keepOpen(id)
    }

    /// Reads the ticket on show, instead of any reading under way.
    func load() {
        loading?.cancel()
        taking?.cancel()
        guard let listed = shown?.listed else { return }
        wasTried = true
        lacksPlugin = plugin == nil
        guard let plugin else {
            loading = nil
            isLoading = finder.isStarting(listed.plugin)
            shown?.problem = isLoading ? nil : Problem(message: "The plugin this ticket is from is off.")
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
            let began = Date()
            let answer = try await plugin.ticket(listed.ticket)
            let blocks = await Self.blocks(answer.ticket?.description ?? "")
            // Canceled, it is being read again.
            guard !Task.isCancelled else { return }
            // The agents' lists have it as it is now too.
            finder.take(answer, of: listed.id, asked: began)
            show(answer, blocks, from: plugin)
            if let ticket = answer.ticket { await readMoves(of: ticket, plugin) }
        } catch {
            guard !Task.isCancelled else { return }
            shown?.problem = Problem(message: plugin.describe(error))
        }
    }

    /// Shows how the ticket stands, with its description read.
    private func show(_ answer: TicketAnswer, _ blocks: [MarkdownBlock], from plugin: TicketPlugin) {
        guard let ticket = answer.ticket else {
            shown?.problem = Self.problem(
                finder.explained(answer.standing, by: plugin.id),
                otherwise: "This ticket is not there anymore, or you can no longer see it.")
            return
        }
        if shown?.ticket != ticket {
            // The moves on the menu were from where it was.
            if let moves = shown?.moves, moves.from != ticket.status { shown?.moves = nil }
            shown?.ticket = ticket
            shown?.description = blocks
            shown?.listed.update(from: AgentTicket(ticket, plugin: plugin.id, reason: .prompt))
        }
        shown?.read = Date()
        shown?.problem = nil
    }

    /// Shows what the plugin has read by itself, unless the ticket is being
    /// read or changed at the user's word: that is newer.
    func take(_ reading: TicketReading) {
        guard shown != nil, !isLoading, shown?.sending == nil, let plugin else { return }
        taking?.cancel()
        taking = Task {
            let blocks = await Self.blocks(reading.answer.ticket?.description ?? "")
            let comments = await Self.threads(reading.comments?.comments ?? [])
            // Reading it again cancels this, and so does a change once it is made.
            guard !Task.isCancelled, shown?.sending == nil else { return }
            show(reading.answer, blocks, from: plugin)
            if let answer = reading.comments { show(answer, comments, from: plugin) }
            if let ticket = reading.answer.ticket, let moves = reading.moves, movesStatus {
                shown?.moves = Self.moves(moves, from: ticket.status)
            }
        }
    }

    private func readComments(_ listed: AgentTicket, _ plugin: TicketPlugin) async {
        guard let read = plugin.comments else { return }
        do {
            let answer = try await read(listed.ticket)
            guard !Task.isCancelled else { return }
            finder.heed(answer.standing, of: plugin.id)
            let comments = await Self.threads(answer.comments)
            guard !Task.isCancelled else { return }
            show(answer, comments, from: plugin)
        } catch {
            guard !Task.isCancelled else { return }
            shown?.commentsProblem = Problem(message: plugin.describe(error))
        }
    }

    /// Shows the comments, put in their threads.
    private func show(_ answer: TicketComments, _ comments: [Comment], from plugin: TicketPlugin) {
        if let standing = finder.explained(answer.standing, by: plugin.id), standing.state != .ready {
            shown?.commentsProblem = Self.problem(standing, otherwise: "The comments could not be read.")
            return
        }
        if shown?.answer != answer {
            shown?.comments = comments
            shown?.omitted = max(answer.omitted ?? 0, 0)
            shown?.answer = answer
        }
        shown?.commentsProblem = nil
    }

    // MARK: Changes, each only on the user's click

    /// Those read before stay until the answer is there.
    private func readMoves(of ticket: Ticket, _ plugin: TicketPlugin) async {
        guard movesStatus, let ask = plugin.moves, let listed = shown?.listed else { return }
        var moves = Moves(from: ticket.status)
        do {
            moves = Self.moves(try await ask(listed.ticket), from: ticket.status)
        } catch {
            moves.problem = Problem(message: plugin.describe(error))
        }
        guard !Task.isCancelled else { return }
        if shown?.ticket?.status == ticket.status { shown?.moves = moves }
    }

    private static func moves(_ answer: TicketMoves, from status: Ticket.Status) -> Moves {
        guard let standing = answer.standing, standing.state != .ready else { return Moves(from: status, list: answer.moves) }
        return Moves(from: status, problem: problem(standing, otherwise: "The moves could not be read."))
    }

    /// Makes a move of the menu. One that asks for more is made in the browser.
    func move(_ move: TicketMove) {
        // A menu that was open while the ticket changed has moves that are no longer true.
        guard let shown, let moves = shown.moves, moves.list?.contains(move) == true, shown.sending == nil,
            let plugin, let send = plugin.move
        else { return }
        let from = moves.from
        self.shown?.moveProblem = nil
        if move.asksForMore == true {
            openInBrowser(shown.listed)
            return
        }
        let id = shown.listed.id
        self.shown?.sending = .move
        finder.beginChange(of: id)
        Task {
            let problem = await Self.make(move, from: from, of: id.ticket, plugin, send)
            finder.endChange(of: id)
            self.shown?.moveProblem = problem
            // Read again whatever came of it. Until then the status on show may be the old one, which no move is from.
            load()
            await loading?.value
            self.shown?.sending = nil
        }
    }

    /// Nil when the move was made.
    private static func make(
        _ move: TicketMove, from: Ticket.Status, of ticket: String, _ plugin: TicketPlugin,
        _ send: @Sendable (String, String) async throws -> TicketChange
    ) async -> Problem? {
        // Somebody else may have moved it since the menu was opened.
        do {
            let answer = try await plugin.ticket(ticket)
            guard let now = answer.ticket else {
                return problem(answer.standing, otherwise: "This ticket is not there anymore, or you can no longer see it.")
            }
            guard now.status == from else {
                return Problem(message: "Somebody moved this ticket to \(now.status.name) in the meantime. Nothing was changed.")
            }
        } catch {
            return Problem(message: plugin.describe(error))
        }
        do {
            return problem(try await send(ticket, move.id), "moved", plugin)
        } catch {
            return Problem(message: plugin.describe(error))
        }
    }

    /// Answers a comment with the draft, or stops answering one with nil. The draft stays.
    func reply(to comment: String?) {
        guard shown?.sending != .comment, comment == nil || replies else { return }
        shown?.replyingTo = comment
    }

    /// Adds the draft as a comment, under the one it answers. It is kept until it was added.
    func addComment() {
        guard addsComments, let shown, shown.sending == nil, let plugin, let send = plugin.addComment else { return }
        let text = shown.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        // Never at the top level in place of a reply.
        if shown.replyingTo != nil, !replies { return }
        let (id, parent) = (shown.listed.id, shown.replyingTo)
        self.shown?.sending = .comment
        finder.beginChange(of: id)
        self.shown?.commentProblem = nil
        Task {
            let problem: Problem?
            do {
                problem = Self.problem(try await send(id.ticket, text, parent), "added", plugin)
            } catch {
                problem = Problem(message: plugin.describe(error))
            }
            finder.endChange(of: id)
            self.shown?.sending = nil
            self.shown?.commentProblem = problem
            if problem == nil {
                self.shown?.draft = ""
                self.shown?.replyingTo = nil
            }
            load()
        }
    }

    /// What to tell the user of a change; nil when it was made.
    private static func problem(_ change: TicketChange, _ done: String, _ plugin: TicketPlugin) -> Problem? {
        switch change.outcome {
        case .done: nil
        case .refused:
            Problem(
                message: change.message ?? change.standing?.message ?? "\(plugin.name) refused. Nothing was changed.",
                url: change.standing?.url)
        case .unknown:
            Problem(message: [change.message, "It is not known whether it was \(done)."].compactMap(\.self).joined(separator: " "))
        }
    }

    private static func problem(_ standing: TicketStanding?, otherwise message: String) -> Problem {
        Problem(message: standing?.message ?? message, url: standing?.url, needsSignIn: standing?.state == .signedOut)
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
