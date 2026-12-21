import AppKit
import Observation
import SwiftUI
import TTYrantKit

/// What a review tab shows: one agent turn, every file it changed, and
/// whether the user has looked it over. It follows the turn while the
/// agent is there, so a running turn's changes come in as they are made.
@MainActor
@Observable
final class ReviewModel {
    /// The agent's pane, as the hooks name it, and the turn's number there.
    let agentPane: String
    let turnID: Int
    /// The turn as last known: from the agent while there is one, else as saved.
    private(set) var turn: Agent.Turn
    /// The agent's name when the tab opened.
    let agentTitle: String
    /// Each file's change and its colored tokens, by `key(root:path:)`.
    private(set) var diffs: [String: GitDiff] = [:]
    private(set) var tokens: [String: [Int: [CodeToken]]] = [:]
    /// The repositories whose snapshots git has since pruned: their
    /// changes can no longer be shown.
    private(set) var missing: Set<String> = []
    /// The files folded away, by key.
    var folded: Set<String> = []
    /// The file to bring into view, and the one last brought there.
    var scrollTarget: String?
    private(set) var current: Int?

    var font = NSFont.systemFont(ofSize: 13)
    var codeFont = NSFont(name: "Monaco", size: 12) ?? .monospacedSystemFont(ofSize: 12, weight: .regular)
    var codeColors = CodeColors(Appearance())
    var wraps = true
    var colorsSyntax = true
    var background = Color.black

    /// The comment being written: on a line, or in place of one written before.
    var draft: Draft?
    var draftText = ""
    struct Draft: Equatable {
        var root: String
        var path: String
        var line: GitDiff.Line
        /// The comment being changed; nil for a new one.
        var editing: UUID?
    }
    /// Whether sending comments to Claude also submits them.
    var submitsComments = false

    @ObservationIgnored private weak var store: AgentStore?
    /// Called once the user has removed the turn from the Agents panel.
    @ObservationIgnored var onRemoved: () -> Void = {}
    /// Pastes text into the agent's pane, pressing Return after it when
    /// asked to; false when the pane is gone.
    @ObservationIgnored var send: (_ text: String, _ submits: Bool) -> Bool = { _, _ in false }
    /// The working tree each repository's diffs were read against.
    @ObservationIgnored private var loadedAfter: [String: String] = [:]
    @ObservationIgnored private var loading = 0

    /// The most files a review reads diffs for.
    nonisolated static let fileLimit = 300

    init(agentPane: String, turn: Agent.Turn, agentTitle: String, store: AgentStore?) {
        self.agentPane = agentPane
        turnID = turn.id
        self.turn = turn
        self.agentTitle = agentTitle
        self.store = store
        observe()
        load()
    }

    nonisolated static func key(root: String, path: String) -> String { root + "\n" + path }

    /// Every file of the turn in the order shown, with its repository.
    var files: [(part: Agent.Turn.Part, file: GitSnapshot.File)] {
        turn.parts.flatMap { part in (part.files ?? []).map { (part, $0) } }
    }

    private var live: Agent.Turn? {
        store?.roster[agentPane]?.turns.first { $0.id == turnID }
    }

    private var isRemoved: Bool {
        store?.removedTurns.contains(.init(pane: agentPane, session: turn.sessionID, started: turn.started)) == true
    }

    /// Looks again whenever the agents change, while the turn is still known.
    private func observe() {
        withObservationTracking {
            _ = live
            _ = store?.removedTurns
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                if self.isRemoved { return self.onRemoved() }
                self.sync()
                self.observe()
            }
        }
    }

    private func sync() {
        guard let live, live != turn else { return }
        turn = live
        load()
    }

    func toggleReviewed() {
        let reviewed = !turn.reviewed
        turn.reviewed = reviewed
        if live != nil {
            store?.mark(turn: turnID, reviewed: reviewed, paneID: agentPane)
        } else if let session = turn.sessionID {
            // Its agent is gone: the turn is marked where it is saved.
            store?.markSaved(session: session, turn: turn.started, reviewed: reviewed)
        }
    }

    // MARK: Comments

    /// Every comment on the turn's lines, sent or not, oldest first.
    var comments: [ReviewComment] { turn.comments ?? [] }
    /// The comments not yet sent to Claude.
    var unsent: [ReviewComment] { comments.filter { $0.sent == nil } }

    func comments(root: String, path: String) -> [ReviewComment] {
        comments.filter { $0.root == root && $0.path == path }
    }

    /// Opens a box to write a comment on a line, in place of any open one.
    func startComment(root: String, path: String, on line: GitDiff.Line) {
        draft = Draft(root: root, path: path, line: line)
        draftText = ""
    }

    /// Opens a comment written before to change it.
    func edit(_ comment: ReviewComment, on line: GitDiff.Line) {
        draft = Draft(root: comment.root, path: comment.path, line: line, editing: comment.id)
        draftText = comment.text
    }

    func cancelDraft() {
        draft = nil
        draftText = ""
    }

    /// Keeps the comment written; an emptied one is removed. A changed
    /// comment waits to be sent again.
    func saveDraft() {
        guard let draft else { return }
        let text = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        var changed = comments
        if let id = draft.editing, let index = changed.firstIndex(where: { $0.id == id }) {
            if text.isEmpty {
                changed.remove(at: index)
            } else if changed[index].text != text {
                changed[index].text = text
                changed[index].sent = nil
            }
        } else if !text.isEmpty {
            let line = draft.line
            let sign = line.kind == .added ? "+" : line.kind == .deleted ? "-" : " "
            changed.append(
                ReviewComment(
                    root: draft.root, path: draft.path, line: line.kind == .deleted ? nil : line.new,
                    oldLine: line.kind == .added ? nil : line.old, code: line.text, sign: sign, text: text))
        }
        cancelDraft()
        update(changed)
    }

    func remove(_ comment: ReviewComment) {
        if draft?.editing == comment.id { cancelDraft() }
        update(comments.filter { $0.id != comment.id })
    }

    /// Whether the comments can go to Claude now.
    enum SendState: Equatable {
        case ready
        /// No Claude runs in the agent's pane any longer.
        case gone
        /// Claude is working, or asking for a permission.
        case busy
    }

    var sendState: SendState {
        guard let agent = store?.roster[agentPane] else { return .gone }
        return agent.state == .working || agent.state == .blocked ? .busy : .ready
    }

    /// Types every unsent comment into the agent's pane as one prompt, and
    /// marks them sent.
    func sendComments() {
        let waiting = unsent
        guard !waiting.isEmpty, sendState == .ready, send(ReviewComment.prompt(waiting), submitsComments) else { return }
        let now = Date()
        let ids = Set(waiting.map(\.id))
        update(comments.map { comment in
            var comment = comment
            if ids.contains(comment.id) { comment.sent = now }
            return comment
        })
    }

    /// Puts the unsent comments on the clipboard as the prompt Send types,
    /// leaving them unsent.
    func copyComments() {
        let waiting = unsent
        guard !waiting.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(ReviewComment.prompt(waiting), forType: .string)
    }

    private func update(_ changed: [ReviewComment]) {
        turn.comments = changed.isEmpty ? nil : changed
        if live != nil {
            store?.set(comments: changed, turn: turnID, paneID: agentPane)
        } else if let session = turn.sessionID {
            // Its agent is gone: the comments are kept where the turn is saved.
            store?.saveComments(changed, session: session, turn: turn.started)
        }
    }

    /// Whether every file is folded away.
    var isAllFolded: Bool {
        let keys = files.map { Self.key(root: $0.part.root, path: $0.file.path) }
        return !keys.isEmpty && keys.allSatisfy(folded.contains)
    }

    /// Folds every file away, or opens them all when they are.
    func toggleAllFolded() {
        folded = isAllFolded ? [] : Set(files.map { Self.key(root: $0.part.root, path: $0.file.path) })
    }

    func toggleFolded(_ key: String) {
        if folded.contains(key) { folded.remove(key) } else { folded.insert(key) }
    }

    /// Brings the next file, or the one before, into view.
    func step(_ offset: Int) {
        let keys = files.map { Self.key(root: $0.part.root, path: $0.file.path) }
        guard !keys.isEmpty else { return }
        let next = current.map { min(max($0 + offset, 0), keys.count - 1) } ?? (offset > 0 ? 0 : keys.count - 1)
        show(keys[next])
    }

    func show(_ key: String) {
        current = files.firstIndex { Self.key(root: $0.part.root, path: $0.file.path) == key }
        folded.remove(key)
        scrollTarget = key
    }

    /// Reads the diffs of every repository whose working tree has moved on
    /// since they were last read. A running turn not yet looked at mid-way
    /// is read against the working tree as it is now.
    func load(force: Bool = false) {
        let parts = turn.parts.filter { part in
            guard part.files?.isEmpty == false else { return false }
            return force || part.after == nil || loadedAfter[part.root] != part.after
        }
        guard !parts.isEmpty else { return }
        loading += 1
        let generation = loading
        let colorsSyntax = colorsSyntax
        Task.detached(priority: .userInitiated) { [weak self] in
            var found: [(String, String?, GitDiff, [Int: [CodeToken]])] = []
            var budget = ReviewModel.fileLimit
            var gone: Set<String> = []
            for part in parts {
                if let saved = part.after, !GitSnapshot.exists(part.before, in: part.root) || !GitSnapshot.exists(saved, in: part.root) {
                    gone.insert(part.root)
                    continue
                }
                guard let after = part.after ?? GitSnapshot.take(in: part.root) else { continue }
                for file in part.files ?? [] where budget > 0 {
                    budget -= 1
                    let diff = GitSnapshot.diff(of: file.path, from: part.before, to: after, in: part.root) ?? GitDiff()
                    let language = colorsSyntax ? CodeLanguage.forPath(file.path) : nil
                    found.append(
                        (ReviewModel.key(root: part.root, path: file.path), part.after, diff, language.map(diff.tokens) ?? [:]))
                }
                if let settled = part.after { found.append((part.root, settled, GitDiff(), [:])) }
            }
            await self?.loaded(found, missing: gone, generation: generation)
        }
    }

    private func loaded(
        _ found: [(String, String?, GitDiff, [Int: [CodeToken]])], missing gone: Set<String>, generation: Int
    ) {
        guard generation == loading else { return }
        if missing != gone { missing = gone }
        for (key, after, diff, tokens) in found {
            if !key.contains("\n") {
                // A repository's marker: its diffs were read against `after`.
                if let after { loadedAfter[key] = after }
                continue
            }
            if diffs[key] != diff { diffs[key] = diff }
            self.tokens[key] = tokens
        }
    }

    // MARK: Saving

    /// What a review tab saves, to come back after a relaunch.
    struct Saved: Codable {
        var agentPane: String
        var agentTitle: String
        var session: String?
        var number: Int
        var prompt: String
        var message: String?
        var started: Date
        var ended: Date?
        var reviewed: Bool
        var parts: [Agent.Turn.Part]
        var comments: [ReviewComment]?
    }

    var saved: Saved {
        Saved(
            agentPane: agentPane, agentTitle: agentTitle, session: turn.sessionID, number: turn.id, prompt: turn.prompt, message: turn.message,
            started: turn.started, ended: turn.ended, reviewed: turn.reviewed, parts: turn.parts,
            comments: turn.comments)
    }

    convenience init?(saved: Saved, store: AgentStore?) {
        var turn = Agent.Turn(id: saved.number, prompt: saved.prompt, sessionID: saved.session, started: saved.started)
        turn.message = saved.message
        // A turn saved while it ran is over now: its Claude did not come back with it.
        turn.ended = saved.ended ?? saved.started
        turn.end = .finished
        turn.reviewed = saved.reviewed
        turn.comments = saved.comments
        turn.snapshots = saved.parts
        turn.touched = Set(saved.parts.map(\.root))
        turn.looked = true
        self.init(agentPane: saved.agentPane, turn: turn, agentTitle: saved.agentTitle, store: store)
    }
}

/// A tab that reviews one agent turn: the prompt, every changed file's
/// diff one under another, and Claude's closing message.
final class ReviewPane: NSObject, Pane {
    static let kind = "review"

    let model: ReviewModel
    private let padded = PaddedView()
    private let hosting: NSHostingView<ReviewView>

    var onTitleChange: (() -> Void)?
    var onDirectoryChange: (() -> Void)?
    var onClose: (() -> Void)?

    init(model: ReviewModel, appearance: Appearance) {
        self.model = model
        hosting = NSHostingView(rootView: ReviewView(model: model))
        hosting.sizingOptions = []
        super.init()
        model.onRemoved = { [weak self] in self?.onClose?() }
        padded.contentInset = 0
        padded.content = hosting
        apply(appearance)
    }

    /// A review tab as it was saved, or nil when what was saved cannot be read.
    convenience init?(settings: [String: String], store: AgentStore?, appearance: Appearance) {
        guard let json = settings["turn"].map({ Data($0.utf8) }),
            let saved = try? JSONDecoder().decode(ReviewModel.Saved.self, from: json),
            let model = ReviewModel(saved: saved, store: store)
        else { return nil }
        self.init(model: model, appearance: appearance)
    }

    var view: NSView { padded }
    var keyView: NSView { hosting }
    var showsFocus: Bool {
        get { padded.showsFocus }
        set { padded.showsFocus = newValue }
    }

    var title: String {
        let prompt = model.turn.prompt.split(separator: "\n").first.map(String.init) ?? ""
        return prompt.isEmpty ? "Review: turn \(model.turnID)" : "Review: \(prompt.prefix(40))"
    }

    /// The repository the turn worked in last, so the Git panel shows it.
    var currentDirectory: String? { model.turn.parts.last(where: { $0.files?.isEmpty == false })?.root }
    var isBusy: Bool { false }
    var busyWith: String? { nil }
    var savedKind: String? { Self.kind }
    var savedSettings: [String: String]? {
        guard let json = try? JSONEncoder().encode(model.saved) else { return nil }
        return ["turn": String(decoding: json, as: UTF8.self)]
    }

    func apply(_ appearance: Appearance) {
        padded.edgeColor = appearance.backgroundColor
        model.font = appearance.appFont
        model.codeFont = appearance.diffFont
        model.codeColors = CodeColors(appearance)
        model.wraps = appearance.diffWraps
        if model.colorsSyntax != appearance.diffColorsSyntax {
            model.colorsSyntax = appearance.diffColorsSyntax
            model.load(force: true)
        }
        model.background = Color(nsColor: appearance.backgroundColor)
        model.submitsComments = appearance.agentSubmitsReview
    }

    func viewDidAttach() {}
    func terminate() {}
    func releaseOwner() {
        onTitleChange = nil
        onDirectoryChange = nil
        onClose = nil
    }
}

struct ReviewView: View {
    let model: ReviewModel
    @FocusState private var focused: Bool

    private var font: Font { Font(model.font as CTFont) }
    private var codeFont: Font { Font(model.codeFont as CTFont) }

    var body: some View {
        let turn = model.turn
        VStack(spacing: 0) {
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12, pinnedViews: [.sectionHeaders]) {
                        header(turn)
                        let names = turn.parts.filter { $0.files?.isEmpty == false }.count > 1
                        ForEach(turn.parts) { part in
                            if let files = part.files, !files.isEmpty {
                                if names {
                                    Label(PathDisplay.abbreviated(part.root, home: NSHomeDirectory()), systemImage: "arrow.triangle.branch")
                                        .foregroundStyle(Color.ink(0.6))
                                        .padding(.top, 6)
                                }
                                ForEach(files) { file in
                                    fileSection(part, file)
                                }
                            }
                        }
                        if turn.parts.allSatisfy({ $0.files?.isEmpty != false }) {
                            Text(turn.parts.isEmpty && turn.looked ? "Not in a git repository." : turn.isRunning ? "No files changed yet." : "This turn changed no files.")
                                .foregroundStyle(Color.ink(0.5))
                        }
                        if let message = turn.message?.trimmingCharacters(in: .whitespacesAndNewlines), !message.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                caption("Claude said")
                                MarkdownView(text: message, font: model.font, codeFont: model.codeFont)
                                    .textSelection(.enabled)
                            }
                            .padding(.top, 8)
                        }
                    }
                    .padding(20)
                    .frame(maxWidth: 1100, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: model.scrollTarget) { _, target in
                    guard let target else { return }
                    withAnimation(.easeOut(duration: 0.15)) { reader.scrollTo(target, anchor: .top) }
                    model.scrollTarget = nil
                }
                .onAppear {
                    if let target = model.scrollTarget {
                        DispatchQueue.main.async { reader.scrollTo(target, anchor: .top) }
                        model.scrollTarget = nil
                    }
                }
            }
            footer(turn)
        }
        .font(font)
        .background(model.background)
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear { focused = true }
        .onKeyPress("]") {
            guard model.draft == nil else { return .ignored }
            model.step(1)
            return .handled
        }
        .onKeyPress("[") {
            guard model.draft == nil else { return .ignored }
            model.step(-1)
            return .handled
        }
    }

    private func caption(_ text: String) -> some View {
        Text(text.uppercased())
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(Color.ink(0.45))
    }

    private func header(_ turn: Agent.Turn) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                caption("Turn \(turn.id) · \(model.agentTitle)")
                if turn.reviewed {
                    Label("Reviewed", systemImage: "checkmark.circle.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(DiffColors.added)
                }
            }
            Text(turn.prompt.isEmpty ? "(no text)" : turn.prompt)
                .font(Font(NSFont.systemFont(ofSize: model.font.pointSize + 2, weight: .medium) as CTFont))
                .foregroundStyle(Color.ink(0.95))
                .textSelection(.enabled)
            TimelineView(.periodic(from: .now, by: 1)) { timeline in
                let (label, color) = TurnCard.label(turn)
                HStack(spacing: 6) {
                    Text(label).foregroundStyle(color)
                    Text(AgentTime.elapsed((turn.ended ?? timeline.date).timeIntervalSince(turn.started))).monospacedDigit()
                    if turn.toolCount > 0 {
                        Text("·")
                        Text(turn.toolCount == 1 ? "1 tool call" : "\(turn.toolCount) tool calls").monospacedDigit()
                    }
                    let failed = turn.failedCommands.count
                    if failed > 0 {
                        Text("·")
                        Text(failed == 1 ? "1 command failed" : "\(failed) commands failed")
                            .foregroundStyle(Agent.State.blocked.color)
                    }
                }
                .foregroundStyle(Color.ink(0.5))
            }
        }
        .padding(.bottom, 4)
    }

    private func fileSection(_ part: Agent.Turn.Part, _ file: GitSnapshot.File) -> some View {
        let key = ReviewModel.key(root: part.root, path: file.path)
        let isFolded = model.folded.contains(key)
        return Section {
            if !isFolded {
                if file.isTooLarge == true {
                    Text("Untracked and over \(GitSnapshot.largestUntracked / 1_048_576) MB, so left out of the snapshots: changed, with no diff to show.")
                        .foregroundStyle(Color.ink(0.45))
                        .padding(.horizontal, 10)
                } else if model.missing.contains(part.root) {
                    Text("This turn's snapshot is no longer in the repository: git has pruned it.")
                        .foregroundStyle(Color.ink(0.45))
                        .padding(.horizontal, 10)
                } else if let diff = model.diffs[key] {
                    lines(diff, part: part, file: file)
                } else {
                    Text("Loading…").foregroundStyle(Color.ink(0.45)).padding(.horizontal, 10)
                }
            }
        } header: {
            Button {
                model.toggleFolded(key)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: isFolded ? "chevron.right" : "chevron.down")
                        .imageScale(.small)
                        .frame(width: 12)
                        .foregroundStyle(Color.ink(0.5))
                    Text(file.path)
                        .fontWeight(.medium)
                        .foregroundStyle(Color.ink(0.9))
                        .lineLimit(1)
                        .truncationMode(.head)
                    Spacer(minLength: 8)
                    if let added = file.added, let deleted = file.deleted {
                        if added > 0 { Text("+\(added)").foregroundStyle(DiffColors.added) }
                        if deleted > 0 { Text("−\(deleted)").foregroundStyle(DiffColors.deleted) }
                    } else {
                        Text(file.isTooLarge == true ? "too large" : "binary").foregroundStyle(Color.ink(0.45))
                    }
                }
                .monospacedDigit()
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 6).fill(model.background))
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.ink(1, opacity: 0.07)).padding(-0.5))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .id(key)
        }
    }

    private func lines(_ diff: GitDiff, part: Agent.Turn.Part, file: GitSnapshot.File) -> some View {
        let key = ReviewModel.key(root: part.root, path: file.path)
        let comments = model.comments(root: part.root, path: file.path)
        // Comments on lines the diff no longer shows, as a running turn moves on.
        let stray = comments.filter { comment in !diff.lines.contains { $0.kind != .hunk && comment.isOn(line: $0.new, old: $0.old) } }
        let largest = diff.lines.reduce(0) { max($0, $1.old ?? 0, $1.new ?? 0) }
        let digits = CGFloat(max(2, String(largest).count))
        let digitWidth = ("0" as NSString).size(withAttributes: [.font: model.codeFont]).width
        let numberWidth = digits * digitWidth + 4
        let tokens = model.tokens[key]
        return VStack(alignment: .leading, spacing: 0) {
            if diff.lines.isEmpty {
                Text("No change left in this file.").foregroundStyle(Color.ink(0.45)).padding(10)
            }
            ForEach(diff.lines) { line in
                let on = line.kind == .hunk ? [] : comments.filter { $0.isOn(line: line.new, old: line.old) }
                ReviewLineRow(model: model, root: part.root, path: file.path, line: line, comments: on) {
                    DiffLineRow(line: line, tokens: tokens?[line.id], colors: model.codeColors, numberWidth: numberWidth, wraps: true)
                }
            }
            if !stray.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    caption("On lines no longer in this diff")
                    ForEach(stray) { CommentCard(model: model, comment: $0, line: nil) }
                }
                .padding(10)
            }
        }
        .font(codeFont)
        .textSelection(.enabled)
        .padding(.vertical, 4)
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.ink(1, opacity: 0.06)))
    }

    private func footer(_ turn: Agent.Turn) -> some View {
        let totals = turn.totals
        return HStack(spacing: 10) {
            Text(totals.files == 1 ? "1 file" : "\(totals.files) files").monospacedDigit()
            if totals.added > 0 { Text("+\(totals.added)").foregroundStyle(DiffColors.added).monospacedDigit() }
            if totals.deleted > 0 { Text("−\(totals.deleted)").foregroundStyle(DiffColors.deleted).monospacedDigit() }
            if totals.files > 1 {
                Button(model.isAllFolded ? "Expand All" : "Collapse All") { model.toggleAllFolded() }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.ink(0.75))
                    .help(model.isAllFolded ? "Show every file's changes" : "Fold every file down to its name")
            }
            Text("[ and ] move between files").foregroundStyle(Color.ink(0.4))
            Spacer()
        }
        .foregroundStyle(Color.ink(0.6))
        .overlay(alignment: .trailing) {
            HStack(spacing: 10) {
                sendButtons
                Button { model.toggleReviewed() } label: {
                    Label(turn.reviewed ? "Reviewed" : "Mark Reviewed", systemImage: turn.reviewed ? "checkmark.circle.fill" : "checkmark")
                }
                .buttonStyle(ReviewButtonStyle(reviewed: turn.reviewed))
                // While a comment is written, Command-Return keeps it instead.
                .keyboardShortcut(model.draft == nil ? KeyboardShortcut(.return, modifiers: .command) : nil)
                .disabled(turn.isRunning)
            .help(
                turn.isRunning
                    ? "The turn is still running"
                    : turn.reviewed ? "Click to mark it not reviewed (Command-Return)" : "Command-Return")
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 40)
        .background(Color.ink(1, opacity: 0.04))
        .overlay(alignment: .top) { Rectangle().fill(Color.ink(1, opacity: 0.08)).frame(height: 1) }
    }
}

extension ReviewView {
    /// Copy and Send for the comments not yet sent; nothing when there are none.
    @ViewBuilder fileprivate var sendButtons: some View {
        let count = model.unsent.count
        if count > 0 {
            Button { model.copyComments() } label: { Image(systemName: "doc.on.doc") }
                .buttonStyle(.plain)
                .foregroundStyle(Color.ink(0.75))
                .help("Copy the comments as the prompt Send would type")
            let state = model.sendState
            Button { model.sendComments() } label: {
                Label(count == 1 ? "Send 1 Comment" : "Send \(count) Comments", systemImage: "paperplane")
            }
            .buttonStyle(.plain)
            .foregroundStyle(state == .ready ? Color.accentColor : Color.ink(0.4))
            .disabled(state != .ready)
            .help(sendHelp(state))
        }
    }

    private func sendHelp(_ state: ReviewModel.SendState) -> String {
        switch state {
        case .ready:
            model.submitsComments
                ? "Send the comments to Claude as one prompt"
                : "Type the comments into Claude's prompt as one message, for you to send"
        case .gone: "Claude is no longer running in the agent's pane: copy the comments instead"
        case .busy: "Claude is busy: send them once it is done, or copy them"
        }
    }
}

/// One line of a review's diff: a button to comment on it under the
/// pointer, its comments under it, and the box to write one.
private struct ReviewLineRow<Row: View>: View {
    let model: ReviewModel
    let root: String
    let path: String
    let line: GitDiff.Line
    let comments: [ReviewComment]
    @ViewBuilder let row: () -> Row
    @State private var isHovered = false

    private var isDrafting: Bool {
        guard let draft = model.draft, draft.editing == nil else { return false }
        return draft.root == root && draft.path == path && draft.line.id == line.id
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            row()
                .overlay(alignment: .leading) {
                    if isHovered, line.kind != .hunk, !isDrafting {
                        Button { model.startComment(root: root, path: path, on: line) } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(Color.white)
                                .frame(width: 15, height: 15)
                                .background(RoundedRectangle(cornerRadius: 4).fill(Color.accentColor))
                        }
                        .buttonStyle(.plain)
                        .padding(.leading, 2)
                        .help("Comment on this line")
                    }
                }
                .onHover { isHovered = $0 }
            if !comments.isEmpty || isDrafting {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(comments) { CommentCard(model: model, comment: $0, line: line) }
                    if isDrafting { CommentComposer(model: model) }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
            }
        }
    }
}

/// A comment as written, or the box to change it while it is open.
private struct CommentCard: View {
    let model: ReviewModel
    let comment: ReviewComment
    /// The diff line it sits on; nil when the diff no longer shows it.
    let line: GitDiff.Line?

    var body: some View {
        if model.draft?.editing == comment.id {
            CommentComposer(model: model)
        } else {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    if line == nil {
                        Text(comment.location(showingRoot: false))
                            .font(Font(model.codeFont as CTFont))
                            .foregroundStyle(Color.ink(0.5))
                    }
                    if let sent = comment.sent {
                        Label("Sent \(sent.formatted(date: .omitted, time: .shortened))", systemImage: "paperplane")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Color.ink(0.45))
                    }
                    Spacer(minLength: 4)
                    if let line {
                        Button { model.edit(comment, on: line) } label: { Image(systemName: "pencil") }
                            .buttonStyle(.plain)
                            .help("Change the comment")
                    }
                    Button { model.remove(comment) } label: { Image(systemName: "trash") }
                        .buttonStyle(.plain)
                        .help("Remove the comment")
                }
                .foregroundStyle(Color.ink(0.55))
                Text(comment.text)
                    .font(Font(model.font as CTFont))
                    .foregroundStyle(Color.ink(0.9))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.ink(1, opacity: 0.06)))
            .overlay(alignment: .leading) {
                Rectangle().fill(Color.accentColor.opacity(comment.sent == nil ? 0.8 : 0.3)).frame(width: 2)
            }
            .opacity(comment.sent == nil ? 1 : 0.6)
        }
    }
}

/// The box a comment is written in: Command-Return keeps it, Escape drops it.
private struct CommentComposer: View {
    @Bindable var model: ReviewModel
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            TextEditor(text: $model.draftText)
                .font(Font(model.font as CTFont))
                .scrollContentBackground(.hidden)
                .frame(minHeight: 54, maxHeight: 160)
                .padding(4)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.ink(1, opacity: 0.05)))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.accentColor.opacity(focused ? 0.7 : 0.3)))
                .focused($focused)
            HStack(spacing: 10) {
                Button("Cancel") { model.cancelDraft() }
                    .keyboardShortcut(.cancelAction)
                Button(model.draft?.editing == nil ? "Comment" : "Save") { model.saveDraft() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(model.draft?.editing == nil && model.draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .controlSize(.small)
        }
        .onAppear { focused = true }
    }
}

/// The footer's review button: filled in the accent color until the turn is
/// reviewed, then a green mark that takes it back on a click.
private struct ReviewButtonStyle: ButtonStyle {
    let reviewed: Bool
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        let fill: Color = reviewed ? DiffColors.added.opacity(isHovered ? 0.22 : 0.14) : Color.accentColor
        configuration.label
            .fontWeight(.medium)
            .foregroundStyle(reviewed ? DiffColors.added : Color.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 6).fill(fill))
            .brightness(configuration.isPressed ? -0.08 : !reviewed && isHovered ? 0.06 : 0)
            .opacity(isEnabled ? 1 : 0.4)
            .contentShape(Rectangle())
            .onHover { isHovered = $0 }
    }
}
