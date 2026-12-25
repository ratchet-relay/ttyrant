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
                if let logo = model.shown.flatMap({ model.finder.logo($0.listed.plugin) }) {
                    PluginLogo(logo: logo, size: 18).accessibilityHidden(true)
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
            row("Status") { Text(shown.listed.status).foregroundStyle(shown.listed.progress.color) }
            if let type = shown.ticket?.type { row("Type") { Text(type) } }
            if let assignee = shown.ticket?.assignee { row("Assignee") { Text(assignee.name) } }
            ForEach(Array((shown.ticket?.extra ?? []).enumerated()), id: \.offset) { _, detail in
                row(detail.label) { Text(detail.value) }
            }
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
            ForEach(shown.comments ?? []) { CommentView(comment: $0, font: model.font, codeFont: model.codeFont) }
        }
    }
}

private struct CommentView: View {
    let comment: TicketsPanelModel.Comment
    let font: NSFont
    let codeFont: NSFont

    /// Deeper replies stay at this depth: the panel is narrow.
    private static let deepest = 3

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
