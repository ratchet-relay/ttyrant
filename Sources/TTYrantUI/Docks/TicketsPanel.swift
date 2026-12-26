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

    /// A drop-down of the moves it can make, where the plugin moves tickets.
    @ViewBuilder private var status: some View {
        if model.movesStatus || shown.sending == .move {
            StatusDropDown(model: model, shown: shown)
        } else if let reason = model.statusUnavailable {
            TicketStatusPill(name: shown.listed.status, progress: shown.listed.progress).help(reason)
        } else {
            TicketStatusPill(name: shown.listed.status, progress: shown.listed.progress)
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

/// The status as a drop-down button. Its menu is the system's, opened once
/// the plugin has said which moves there are.
private struct StatusDropDown: View {
    let model: TicketsPanelModel
    let shown: TicketsPanelModel.Known
    @State private var anchor = MenuAnchor.Holder()
    @State private var isOpen = false

    /// The menu's font, which the button shares so that a status is one size in both.
    static let font = NSFont.menuFont(ofSize: 0)
    static let width: CGFloat = 300

    /// Asked for the moves, or making one.
    private var isBusy: Bool { shown.sending == .move || (shown.moves != nil && !isAnswered) }
    private var isAnswered: Bool { shown.moves?.list != nil || shown.moves?.problem != nil }

    var body: some View {
        Button {
            model.openMoves()
        } label: {
            // A combo box: wide, with its arrow at the far end, in the size its menu is in.
            TicketStatusPill(name: shown.listed.status, progress: shown.listed.progress, markSize: 14, padding: 5) {
                Spacer(minLength: 8)
                if isBusy {
                    ProgressView().controlSize(.small).frame(width: 14, height: 14)
                } else {
                    IconView(.chevronDown, size: 14).foregroundStyle(Color.ink(0.6))
                }
            }
            .font(Font(Self.font as CTFont))
            .frame(minWidth: 150, idealWidth: Self.width, maxWidth: Self.width)
        }
        .buttonStyle(.plain)
        // Not dimmed while its menu is open.
        .disabled(shown.sending != nil)
        .allowsHitTesting(shown.moves == nil)
        .textSelection(.disabled)
        .help("Change the status")
        .background(MenuAnchor(holder: anchor))
        // Also when the answer was there at once.
        .onChange(of: shown.moves) { if isAnswered, !isOpen { open() } }
    }

    /// Shows the menu under the button, and tells the model what came of it.
    private func open() {
        guard let moves = shown.moves, let view = anchor.view else { return }
        let menu = StatusMenu(moves, font: Self.font)
        menu.minimumWidth = view.bounds.width
        isOpen = true
        // A turn later: the menu holds the main thread until it closes, which no view update may.
        DispatchQueue.main.async {
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: view.isFlipped ? view.bounds.maxY + 4 : -4), in: view)
            DispatchQueue.main.async {
                isOpen = false
                if let move = menu.picked {
                    model.move(move)
                } else if let url = menu.pickedLink {
                    model.closeMoves()
                    NSWorkspace.shared.open(url)
                } else {
                    model.closeMoves()
                }
            }
        }
    }
}

/// Gives the menu a view to open from.
private struct MenuAnchor: NSViewRepresentable {
    @MainActor final class Holder {
        weak var view: NSView?
    }

    let holder: Holder

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        holder.view = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) { holder.view = view }
}

/// The moves a ticket can make, each with the status it leads to. Why there are none is said in their place.
@MainActor
final class StatusMenu: NSMenu {
    private let moves: [TicketMove]
    private(set) var picked: TicketMove?
    /// Where to do something about what stands in the way.
    private(set) var pickedLink: URL?
    private let link: URL?

    /// `font` is the one of the button it opens from, so that a status is one size in both.
    init(_ moves: TicketsPanelModel.Moves, font: NSFont = .menuFont(ofSize: 0)) {
        self.moves = moves.list ?? []
        link = moves.problem?.url.flatMap(URL.init(string:)).flatMap { $0.scheme == "https" ? $0 : nil }
        super.init(title: "")
        self.font = font
        autoenablesItems = false
        if let problem = moves.problem {
            addNote(problem.message)
            if link != nil {
                addItem(.separator())
                addItem(withTitle: "Open in Browser", action: #selector(openLink), keyEquivalent: "").target = self
            }
        } else if self.moves.isEmpty {
            addNote("This ticket cannot be moved from here.")
        }
        for (index, move) in self.moves.enumerated() {
            let asksForMore = move.asksForMore == true
            let item = NSMenuItem(title: Self.title(of: move), action: #selector(pick), keyEquivalent: "")
            item.target = self
            item.tag = index
            item.attributedTitle = Self.row(for: move, font: font)
            // The picture of the status has no words of its own.
            item.setAccessibilityTitle(Self.title(of: move))
            if asksForMore { item.toolTip = "This move asks for more, so it is made in the browser." }
            addItem(item)
        }
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("Not used.") }

    /// Whether the move is called something else than the status it leads to.
    private static func isNamed(_ move: TicketMove) -> Bool {
        move.status.map { $0.name.caseInsensitiveCompare(move.name) != .orderedSame } ?? true
    }

    /// In words, for who hears the menu: "Resolve → Done", or the status alone when the move has no name of its own.
    static func title(of move: TicketMove) -> String {
        let place = move.asksForMore == true ? ", in the browser" : ""
        guard let status = move.status else { return move.name + place }
        return (isNamed(move) ? "\(move.name) → \(status.name)" : status.name) + place
    }

    /// As it is drawn: the move's name, an arrow, and the status it leads to as a pill. One that is made in
    /// the browser has the globe that opens the browser everywhere else.
    private static func row(for move: TicketMove, font: NSFont) -> NSAttributedString {
        let words: [NSAttributedString.Key: Any] = [.font: font]
        let row = NSMutableAttributedString()
        func add(_ image: NSImage, lift: CGFloat) {
            let attachment = NSTextAttachment()
            attachment.image = image
            attachment.bounds = NSRect(x: 0, y: lift, width: image.size.width, height: image.size.height)
            row.append(NSAttributedString(attachment: attachment))
        }
        if let status = move.status {
            if isNamed(move) { row.append(NSAttributedString(string: "\(move.name)  →  ", attributes: words)) }
            // On the line as its words would be.
            add(AgentTicket.Progress(status.category).pill(status.name, font: font), lift: font.descender - 2)
        } else {
            row.append(NSAttributedString(string: move.name, attributes: words))
        }
        if move.asksForMore == true {
            row.append(NSAttributedString(string: "  ", attributes: words))
            let size = (font.pointSize * 0.95).rounded()
            add(Icon.globe.image(size: size, color: .secondaryLabelColor), lift: font.descender + 1)
        }
        return row
    }

    private func addNote(_ text: String) {
        let item = NSMenuItem(title: text, action: nil, keyEquivalent: "")
        item.isEnabled = false
        addItem(item)
    }

    @objc private func pick(_ item: NSMenuItem) {
        if moves.indices.contains(item.tag) { picked = moves[item.tag] }
    }

    @objc private func openLink() { pickedLink = link }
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
