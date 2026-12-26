import AppKit
import PluginKit
import SwiftUI
import TTYrantKit

/// One ticket with its description and comments, drawn from the fields every
/// platform's tickets have.
struct TicketsPanelView: View {
    let model: TicketsPanelModel

    /// The panel as an AppKit view, sized by the dock and not by its contents.
    static func hosted(_ model: TicketsPanelModel) -> NSView {
        let view = NSHostingView(rootView: TicketsPanelView(model: model))
        view.sizingOptions = []
        return view
    }

    private var font: Font { Font(model.font as CTFont) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                if let shown = model.shown {
                    TicketMark(mark: model.finder.mark(shown.listed.plugin), size: 16).foregroundStyle(Color.ink(0.72))
                }
                Text(model.shown?.listed.key ?? "Tickets")
                    .font(font.weight(.semibold))
                    .foregroundStyle(Color.ink(0.88))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                if let ticket = model.shown?.listed {
                    if model.isLoading {
                        ProgressView().controlSize(.small).frame(width: 24, height: 24).help("Loading")
                    } else {
                        PanelHeaderButton(icon: .refresh, help: "Refresh") { model.load() }
                    }
                    PanelHeaderButton(icon: .globe, help: "Open in Browser") { ticket.openInBrowser() }
                }
                PanelHeaderButton(icon: .subtract, help: "Hide", action: model.onHide)
            }
            .padding(.leading, 14)
            .padding(.trailing, 8)
            .frame(height: 40)

            if let shown = model.shown {
                ScrollView {
                    TicketBody(model: model, shown: shown)
                        .padding(.horizontal, 14)
                        .padding(.bottom, 14)
                }
                // Another ticket starts at its top; an update stays where it is.
                .id(shown.listed.id)
            } else {
                Text("Click an agent's ticket to read it here.")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(Color.ink(0.5))
                    .padding(.horizontal, 14)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .font(font)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        // Kept current while it is on screen.
        .task {
            while !Task.isCancelled {
                model.refresh()
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }
}

private struct TicketBody: View {
    let model: TicketsPanelModel
    let shown: TicketsPanelModel.Known

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 14) {
            Text(shown.listed.title)
                .font(Font(NSFont.systemFont(ofSize: model.font.pointSize + 3, weight: .semibold) as CTFont))
                .foregroundStyle(Color.ink(0.95))
                .fixedSize(horizontal: false, vertical: true)
            if let problem = shown.problem {
                VStack(alignment: .leading, spacing: 6) {
                    if let read = shown.read {
                        Text("Out of date: last read \(read.formatted(.relative(presentation: .named))).")
                            .foregroundStyle(Agent.warningColor)
                    }
                    ProblemNote(problem: problem)
                }
            }
            fields
            if let problem = shown.moveProblem { ProblemNote(problem: problem) }
            if !shown.description.isEmpty {
                DetailBlock("Description") {
                } content: {
                    ParsedMarkdownView(blocks: shown.description, font: model.font, codeFont: model.codeFont)
                }
            }
            if model.readsComments { comments }
        }
        .textSelection(.enabled)
    }

    private var fields: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 5) {
            row("Status") { status }
            if let type = shown.ticket?.type { row("Type") { Text(type) } }
            if let assignee = shown.ticket?.assignee { row("Assignee") { Text(assignee.name) } }
            ForEach(Array((shown.ticket?.extra ?? []).enumerated()), id: \.offset) { _, detail in
                row(detail.label) { Text(detail.value) }
            }
        }
    }

    /// A menu of the moves it can make, where the plugin moves tickets.
    @ViewBuilder private var status: some View {
        let name = Text(shown.listed.status).foregroundStyle(shown.listed.progress.color)
        if shown.sending == .move {
            HStack(spacing: 6) {
                name
                ProgressView().controlSize(.small)
            }
        } else if model.movesStatus {
            Button {
                model.openMoves()
            } label: {
                HStack(spacing: 3) {
                    name
                    IconView(.chevronDown, size: 12).foregroundStyle(Color.ink(0.5))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(shown.sending != nil)
            .textSelection(.disabled)
            .help("Change the status")
            .popover(
                isPresented: Binding(get: { shown.moves != nil }, set: { if !$0 { model.closeMoves() } }), arrowEdge: .bottom
            ) {
                MovesList(moves: shown.moves, font: model.font) { model.move($0) }
            }
        } else if let reason = model.statusUnavailable {
            name.help(reason)
        } else {
            name
        }
    }

    private func row(_ label: String, @ViewBuilder _ value: () -> some View) -> some View {
        GridRow {
            Text(label).foregroundStyle(Color.ink(0.5))
            value()
                .foregroundStyle(Color.ink(0.88))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private var comments: some View {
        DetailBlock("Comments") {
        } content: {
            if let reason = shown.commentsUnavailable {
                Text(reason).foregroundStyle(Color.ink(0.35)).fixedSize(horizontal: false, vertical: true)
            } else {
                // Mostly the same thing stands in the way of both, and is said above.
                if let problem = shown.commentsProblem, problem != shown.problem { ProblemNote(problem: problem) }
                if let comments = shown.comments {
                    if shown.omitted > 0 {
                        Button("\(shown.omitted) more in the browser") { shown.listed.openInBrowser() }
                            .buttonStyle(.link)
                    } else if comments.isEmpty {
                        Text("No comments").foregroundStyle(Color.ink(0.5))
                    }
                } else if shown.commentsProblem == nil {
                    Text("Loading…").foregroundStyle(Color.ink(0.5))
                }
            }
        }
        if shown.commentsUnavailable == nil {
            ForEach(shown.comments ?? []) { comment in
                CommentView(
                    comment: comment, font: model.font, codeFont: model.codeFont,
                    reply: model.replies && shown.replyingTo != comment.id ? { model.reply(to: comment.id) } : nil)
                if shown.replyingTo == comment.id {
                    CommentField(model: model, shown: shown)
                        .padding(.leading, CGFloat(min(comment.depth + 1, CommentView.deepest)) * 16)
                }
            }
        }
        if model.addsComments {
            // A reply to a comment that is gone is still the user's text.
            if !(shown.comments ?? []).contains(where: { $0.id == shown.replyingTo }) {
                CommentField(model: model, shown: shown)
            }
        } else if let reason = model.addingUnavailable {
            Text(reason).foregroundStyle(Color.ink(0.35)).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// The moves of the status menu, each with the status it leads to.
private struct MovesList: View {
    let moves: TicketsPanelModel.Moves?
    let font: NSFont
    let move: (TicketMove) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let problem = moves?.problem {
                ProblemNote(problem: problem).padding(6)
            } else if let list = moves?.list {
                if list.isEmpty {
                    Text("This ticket cannot be moved from here.").foregroundStyle(Color.ink(0.6)).padding(6)
                }
                ForEach(list, id: \.id) { MoveRow(move: $0, action: move) }
            } else {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Loading…").foregroundStyle(Color.ink(0.6))
                }
                .padding(6)
            }
        }
        .font(Font(font as CTFont))
        .padding(6)
        .frame(minWidth: 200, maxWidth: 360, alignment: .leading)
    }
}

private struct MoveRow: View {
    let move: TicketMove
    let action: (TicketMove) -> Void
    @State private var isHovered = false

    /// Where it leads, when its name does not say so already.
    private var leadsTo: Ticket.Status? {
        move.status.flatMap { $0.name.caseInsensitiveCompare(move.name) == .orderedSame ? nil : $0 }
    }

    var body: some View {
        Button {
            action(move)
        } label: {
            HStack(spacing: 10) {
                Text(move.name).foregroundStyle(Color.ink(0.9))
                Spacer(minLength: 0)
                if let leadsTo { Text(leadsTo.name).foregroundStyle(AgentTicket.Progress(leadsTo.category).color) }
                if move.asksForMore == true { IconView(.globe, size: 12).foregroundStyle(Color.ink(0.5)) }
            }
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 4).fill(Color.ink(1, opacity: isHovered ? 0.1 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(move.asksForMore == true ? "This move asks for more: make it in the browser" : "")
    }
}

/// Where a comment is written, at the end or under the one it answers.
private struct CommentField: View {
    let model: TicketsPanelModel
    let shown: TicketsPanelModel.Known

    private var isReply: Bool { shown.replyingTo != nil }
    private var isSending: Bool { shown.sending == .comment }
    private var font: Font { Font(model.font as CTFont) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextEditor(text: Binding(get: { model.draft }, set: { model.draft = $0 }))
                .font(font)
                .scrollContentBackground(.hidden)
                .padding(.horizontal, 3)
                .padding(.vertical, 5)
                .frame(height: 72)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.ink(0.11)))
                .overlay(alignment: .topLeading) {
                    if shown.draft.isEmpty {
                        Text(isReply ? "Reply" : "Add a comment")
                            .foregroundStyle(Color.ink(0.4))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .allowsHitTesting(false)
                    }
                }
                .disabled(isSending)
            if let problem = shown.commentProblem { ProblemNote(problem: problem) }
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                if isSending { ProgressView().controlSize(.small) }
                if isReply { Button("Cancel") { model.reply(to: nil) }.disabled(isSending) }
                Button(isReply ? "Reply" : "Comment") { model.addComment() }
                    .disabled(shown.sending != nil || shown.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .textSelection(.disabled)
    }
}

private struct CommentView: View {
    let comment: TicketsPanelModel.Comment
    let font: NSFont
    let codeFont: NSFont
    /// Nil where a comment cannot be answered.
    var reply: (() -> Void)?

    /// Deeper replies stay at this depth: the panel is narrow.
    static let deepest = 3

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(comment.comment.author?.name ?? "Unknown").fontWeight(.semibold).foregroundStyle(Color.ink(0.88))
                if let created = comment.created {
                    Text(created.formatted(.relative(presentation: .named)))
                        .foregroundStyle(Color.ink(0.45))
                        .help(created.formatted(date: .long, time: .shortened))
                }
                Spacer(minLength: 0)
                if let reply { Button("Reply", action: reply).buttonStyle(.link).textSelection(.disabled) }
            }
            .lineLimit(1)
            ParsedMarkdownView(blocks: comment.blocks, font: font, codeFont: codeFont)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.ink(1, opacity: 0.04)))
        .padding(.leading, CGFloat(min(comment.depth, Self.deepest)) * 16)
    }
}

private struct ProblemNote: View {
    let problem: TicketsPanelModel.Problem

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(problem.message).foregroundStyle(Color.ink(0.6)).fixedSize(horizontal: false, vertical: true)
            if let url = problem.url.flatMap(URL.init(string:)), url.scheme == "https" {
                Button("Open in Browser") { NSWorkspace.shared.open(url) }.help(url.absoluteString)
            }
        }
    }
}

extension AgentTicket {
    @MainActor func openInBrowser() {
        if let url = URL(string: url), ["https", "http"].contains(url.scheme?.lowercased()) { NSWorkspace.shared.open(url) }
    }
}

extension AgentTicket.Progress {
    @MainActor var color: Color {
        switch self {
        case .toDo: Color.hue(red: 0.45, green: 0.78, blue: 0.5)
        case .inProgress: Color.hue(red: 0.9, green: 0.75, blue: 0.4)
        case .done: Color.hue(red: 0.69, green: 0.55, blue: 0.95)
        }
    }
}
