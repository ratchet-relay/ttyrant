import AppKit
import Foundation
import PluginKit
import SwiftUI
import Testing
import TTYrantKit
@testable import TTYrantUI

/// The Tickets panel, with a made-up plugin that answers when it is told to.
@MainActor
@Suite(.timeLimit(.minutes(1))) struct TicketsPanelTests {
    private struct Failure: Error {}

    /// Holds each question until the test answers it.
    @MainActor private final class Platform {
        var tickets: [(id: String, answer: CheckedContinuation<TicketAnswer, any Error>)] = []
        var comments: [(id: String, answer: CheckedContinuation<TicketComments, any Error>)] = []
        var isOn = true
        var readsComments = true

        var plugin: TicketPlugin {
            var plugin = TicketPlugin(
                id: "made-up", matcher: .init([]), resolve: { _, _, _ in TicketAnswer() },
                ticket: { [weak self] in try await self?.ticket($0) ?? TicketAnswer() })
            if readsComments { plugin.comments = { [weak self] in try await self?.comments(on: $0) ?? TicketComments() } }
            plugin.describe = { _ in "It broke." }
            return plugin
        }

        private func ticket(_ id: String) async throws -> TicketAnswer {
            try await withCheckedThrowingContinuation { tickets.append((id, $0)) }
        }

        private func comments(on id: String) async throws -> TicketComments {
            try await withCheckedThrowingContinuation { comments.append((id, $0)) }
        }

        func answer(_ ticket: Result<TicketAnswer, any Error>, _ comments: Result<TicketComments, any Error>) async {
            await until { !self.tickets.isEmpty && !self.comments.isEmpty }
            self.tickets.removeFirst().answer.resume(with: ticket)
            self.comments.removeFirst().answer.resume(with: comments)
        }
    }

    private static func until(_ isTrue: () -> Bool) async {
        while !isTrue(), !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
    }

    private static func ticket(_ key: String, status: String = "Doing", unavailable: [String: String]? = nil) -> Ticket {
        Ticket(
            id: key, key: key, title: "Title of \(key)", url: "https://example.com/\(key)",
            status: .init(name: status, category: .inProgress), type: "Bug", assignee: .init(name: "Dana"),
            description: "<!-- Say what is wrong -->\n\nIt **fails**.", extra: [.init(label: "Sprint", value: "14")],
            unavailable: unavailable)
    }

    private static func listed(_ key: String) -> AgentTicket {
        AgentTicket(
            plugin: "made-up", ticket: key, key: key, title: "Old title", url: "https://example.com/\(key)", status: "Open",
            progress: .toDo, reason: .branch)
    }

    private func open(_ platform: Platform) -> TicketsPanelModel {
        let finder = TicketFinder()
        finder.plugins = { platform.isOn ? [platform.plugin] : [] }
        return TicketsPanelModel(finder: finder)
    }

    @Test func whatIsKnownShowsAtOnceAndTheRestAsItArrives() async throws {
        let platform = Platform()
        let model = open(platform)
        model.show(Self.listed("A-1"))
        #expect(model.shown?.listed.title == "Old title")
        #expect(model.isLoading)
        await Self.until { !platform.tickets.isEmpty && !platform.comments.isEmpty }
        platform.tickets.removeFirst().answer.resume(returning: TicketAnswer(ticket: Self.ticket("A-1")))
        await Self.until { model.shown?.ticket != nil }
        #expect(model.shown?.listed.title == "Title of A-1")
        #expect(model.shown?.listed.status == "Doing")
        // The template's note is left out.
        #expect(model.shown?.description.count == 1)
        #expect(model.shown?.comments == nil && model.isLoading)
        platform.comments.removeFirst().answer.resume(
            returning: TicketComments(comments: [TicketComment(id: "1", body: "One")], omitted: 2))
        await Self.until { !model.isLoading }
        #expect(model.shown?.comments?.map(\.id) == ["1"])
        #expect(model.shown?.omitted == 2)
        #expect(model.shown?.problem == nil && model.shown?.commentsProblem == nil)
    }

    @Test func whatWasReadStaysWhenThePluginFailsOrIsOff() async throws {
        let platform = Platform()
        let model = open(platform)
        model.show(Self.listed("A-1"))
        await platform.answer(
            .success(TicketAnswer(ticket: Self.ticket("A-1"))),
            .success(TicketComments(comments: [TicketComment(id: "1", body: "One")])))
        await Self.until { !model.isLoading }
        model.load()
        await platform.answer(.failure(Failure()), .failure(Failure()))
        await Self.until { !model.isLoading }
        #expect(model.shown?.problem?.message == "It broke." && model.shown?.commentsProblem?.message == "It broke.")
        #expect(model.shown?.ticket != nil && model.shown?.read != nil && model.shown?.comments?.count == 1)
        platform.isOn = false
        model.load()
        #expect(!model.isLoading)
        #expect(model.shown?.problem?.message == "The plugin this ticket is from is off.")
        #expect(model.shown?.ticket != nil && model.readsComments)
    }

    @Test func whatStandsInTheWayIsSaidWithWhereToGo() async throws {
        let platform = Platform()
        let model = open(platform)
        let standing = TicketStanding(.notAuthorized, message: "Ask acme.", url: "https://example.com/ask")
        model.show(Self.listed("A-1"))
        await platform.answer(.success(TicketAnswer(standing: standing)), .success(TicketComments(standing: standing)))
        await Self.until { !model.isLoading }
        let problem = TicketsPanelModel.Problem(message: "Ask acme.", url: "https://example.com/ask")
        #expect(model.shown?.problem == problem && model.shown?.commentsProblem == problem)
        #expect(model.shown?.listed.title == "Old title")
    }

    @Test func aLateAnswerIsNotTakenForAnotherTicket() async throws {
        let platform = Platform()
        let model = open(platform)
        model.show(Self.listed("A-1"))
        await Self.until { !platform.tickets.isEmpty && !platform.comments.isEmpty }
        model.show(Self.listed("B-2"))
        await platform.answer(.success(TicketAnswer(ticket: Self.ticket("A-1"))), .failure(Failure()))
        await platform.answer(.success(TicketAnswer(ticket: Self.ticket("B-2"))), .success(TicketComments()))
        await Self.until { !model.isLoading }
        #expect(model.shown?.ticket?.key == "B-2")
        #expect(model.shown?.commentsProblem == nil && model.shown?.comments == [])
        // Shown again, one that was read is there at once.
        model.show(Self.listed("A-1"))
        #expect(model.shown?.ticket == nil)
        model.show(Self.listed("B-2"))
        #expect(model.shown?.ticket?.key == "B-2")
        await Self.until { platform.tickets.count == 2 && platform.comments.count == 2 }
        for _ in 0..<2 { await platform.answer(.failure(Failure()), .failure(Failure())) }
    }

    @Test func commentsAreShownOnlyWhereThePluginReadsThem() {
        let platform = Platform()
        platform.readsComments = false
        #expect(!open(platform).readsComments)
    }

    @Test func aReplyComesUnderWhatItAnswers() async {
        func comment(_ id: String, _ parent: String? = nil) -> TicketComment { .init(id: id, parent: parent, body: id) }
        let threads = await TicketsPanelModel.threads([
            comment("1"), comment("2"), comment("3", "1"), comment("4", "3"), comment("5", "1"), comment("6", "gone"),
            comment("7", "8"), comment("8", "7"),
        ])
        #expect(threads.map(\.id) == ["1", "3", "4", "5", "2", "6", "7", "8"])
        #expect(threads.map(\.depth) == [0, 1, 2, 1, 0, 0, 0, 1])
    }

    @Test(arguments: ["2026-12-24T01:40:53Z", "2026-12-24T01:40:53.120Z", "2026-12-24T02:40:53+01:00"])
    func datesAreRead(_ text: String) throws {
        #expect(Int(try #require(TicketsPanelModel.date(text)).timeIntervalSince1970) == 1_766_540_453 + 365 * 86400)
    }

    /// An update draws in place: the scroll view stays the same and where it was.
    @Test func anUpdateKeepsTheScrollPosition() async throws {
        let platform = Platform()
        let model = open(platform)
        let view = TicketsPanelView.hosted(model)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }
        func scroll() -> NSScrollView? {
            func find(_ view: NSView) -> NSScrollView? {
                (view as? NSScrollView) ?? view.subviews.lazy.compactMap(find).first
            }
            view.layoutSubtreeIfNeeded()
            return find(view)
        }
        func comments(_ count: Int) -> TicketComments {
            .init(comments: (1...count).map { .init(id: "\($0)", body: "Comment \($0)\n\nwith more\n\nin it") })
        }
        model.show(Self.listed("A-1"))
        await platform.answer(.success(TicketAnswer(ticket: Self.ticket("A-1"))), .success(comments(20)))
        await Self.until { !model.isLoading && (scroll()?.documentView?.frame.height ?? 0) > 800 }
        let before = try #require(scroll())
        before.contentView.scroll(to: NSPoint(x: 0, y: 250))
        before.reflectScrolledClipView(before.contentView)
        try await Task.sleep(for: .milliseconds(100))
        let place = before.contentView.bounds.origin.y
        #expect(place > 0)
        model.load()
        await platform.answer(.success(TicketAnswer(ticket: Self.ticket("A-1", status: "Done"))), .success(comments(21)))
        await Self.until { !model.isLoading }
        try await Task.sleep(for: .milliseconds(100))
        #expect(scroll() === before)
        #expect(abs(before.contentView.bounds.origin.y - place) < 1)
    }

    @Test func clickingATicketOpensThePanel() {
        let app = AppDelegate(connections: ConnectionStore(), panels: PanelStore())
        let controller = TerminalWindowController(app: app, docks: [:])
        defer { controller.window?.close() }
        controller.agentsModel.onShowTicket(Self.listed("A-1"))
        #expect(controller.layout.isShowing(TerminalWindowController.ticketsPanel))
        #expect(controller.ticketsModel.shown?.listed.key == "A-1")
    }
}
