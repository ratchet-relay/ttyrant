import AppKit
import Observation
import SwiftUI
import TTYrantKit

/// What a subagent's tab shows: one subagent of an agent's turn, what it
/// was asked, what it did and what it used. It follows the subagent while
/// it runs: the hooks say when it starts, calls a tool and stops, and its
/// own transcript says the rest.
@MainActor
@Observable
final class SubagentModel {
    /// The agent's pane, as the hooks name it.
    let agentPane: String
    /// The agent's name when the tab opened.
    let agentTitle: String
    /// The subagent as last known: from the agent while there is one, else as saved.
    private(set) var subagent: Agent.Subagent
    /// What its transcript says, nil until that is read and when it cannot be.
    private(set) var activity: SubagentActivity?
    /// Whether the transcript has been looked for yet.
    private(set) var hasLooked = false

    var font = NSFont.systemFont(ofSize: 13)
    var codeFont = NSFont(name: "Monaco", size: 12) ?? .monospacedSystemFont(ofSize: 12, weight: .regular)
    var background = Color.black

    /// The transcript of the session that started it, which its own sits beside.
    private let sessionTranscript: String?
    @ObservationIgnored private weak var store: AgentStore?
    @ObservationIgnored private var reader: SubagentReader?
    @ObservationIgnored private var following: Task<Void, Never>?

    /// How often a running subagent's transcript is read.
    private let pace: Duration

    init(
        agentPane: String, subagent: Agent.Subagent, agentTitle: String, sessionTranscript: String?, store: AgentStore?,
        pace: Duration = .seconds(2)
    ) {
        self.pace = pace
        self.agentPane = agentPane
        self.subagent = subagent
        self.agentTitle = agentTitle
        self.sessionTranscript = sessionTranscript
        self.store = store
        if let live { self.subagent = live }
        observe()
        follow()
    }

    private var live: Agent.Subagent? {
        store?.roster[agentPane]?.subagent(subagent.id)
    }

    /// Looks again whenever the agents change.
    private func observe() {
        withObservationTracking {
            _ = live
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.sync()
                self.observe()
            }
        }
    }

    private func sync() {
        guard let live, live != subagent else { return }
        let stood = subagent.isRunning
        subagent = live
        // Started again, or stopped: its last words may not be written yet.
        if stood != live.isRunning { follow() }
    }

    /// Reads the transcript now and for as long as the subagent runs, then
    /// once more: what it reports last is written as it stops.
    private func follow() {
        following?.cancel()
        following = Task { [weak self, pace] in
            // The model is not held while waiting: a closed tab lets go of it.
            while !Task.isCancelled {
                guard let runs = await self?.readAndTell() else { return }
                guard (try? await Task.sleep(for: pace)) != nil else { return }
                if !runs { break }
            }
            await self?.read()
        }
    }

    /// Reads the transcript and says whether the subagent still runs.
    private func readAndTell() async -> Bool {
        await read()
        return subagent.isRunning
    }

    private func read() async {
        let id = subagent.id
        let session = sessionTranscript
        let known = reader
        let read = await Task.detached(priority: .utility) { () -> SubagentReader? in
            var reader = known ?? session.flatMap { SubagentFile.transcript(subagent: id, transcript: $0) }.map(SubagentReader.init(path:))
            reader?.read()
            return reader
        }.value
        guard !Task.isCancelled else { return }
        reader = read
        if read?.activity != activity { activity = read?.activity }
        if !hasLooked { hasLooked = true }
    }

    /// Stops following: the tab is closed.
    func stop() {
        following?.cancel()
        following = nil
    }

    // MARK: Saving

    /// What a subagent's tab saves, to come back after a relaunch.
    struct Saved: Codable {
        var agentPane: String
        var agentTitle: String
        var subagent: Agent.Subagent
        var sessionTranscript: String?
    }

    var saved: Saved {
        Saved(agentPane: agentPane, agentTitle: agentTitle, subagent: subagent, sessionTranscript: sessionTranscript)
    }

    convenience init(saved: Saved, store: AgentStore?, pace: Duration = .seconds(2)) {
        var subagent = saved.subagent
        // One saved while it ran is over now: its Claude did not come back with it.
        subagent.ended = subagent.ended ?? subagent.tools.last?.date ?? subagent.started
        self.init(
            agentPane: saved.agentPane, subagent: subagent, agentTitle: saved.agentTitle,
            sessionTranscript: saved.sessionTranscript, store: store, pace: pace)
    }
}

/// A tab on one subagent: what it was asked, its tool calls in order, its
/// report and the tokens it used.
final class SubagentPane: NSObject, Pane {
    static let kind = "subagent"

    let model: SubagentModel
    private let padded = PaddedView()
    private let hosting: NSHostingView<SubagentView>

    var onTitleChange: (() -> Void)?
    var onDirectoryChange: (() -> Void)?
    var onClose: (() -> Void)?

    init(model: SubagentModel, appearance: Appearance) {
        self.model = model
        hosting = NSHostingView(rootView: SubagentView(model: model))
        hosting.sizingOptions = []
        super.init()
        padded.contentInset = 0
        padded.content = hosting
        apply(appearance)
        watchTitle()
    }

    /// A subagent's tab as it was saved, or nil when what was saved cannot be read.
    convenience init?(settings: [String: String], store: AgentStore?, appearance: Appearance) {
        guard let json = settings["subagent"].map({ Data($0.utf8) }),
            let saved = try? JSONDecoder().decode(SubagentModel.Saved.self, from: json)
        else { return nil }
        self.init(model: SubagentModel(saved: saved, store: store), appearance: appearance)
    }

    /// The description comes after the subagent has started, and the tab is named for it.
    private func watchTitle() {
        withObservationTracking {
            _ = model.subagent.title
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.onTitleChange?()
                self?.watchTitle()
            }
        }
    }

    var view: NSView { padded }
    var keyView: NSView { hosting }
    var showsFocus: Bool {
        get { padded.showsFocus }
        set { padded.showsFocus = newValue }
    }

    var title: String { "Subagent: \(model.subagent.title.prefix(40))" }
    var currentDirectory: String? { nil }
    var isBusy: Bool { false }
    var busyWith: String? { nil }
    var savedKind: String? { Self.kind }
    var savedSettings: [String: String]? {
        guard let json = try? JSONEncoder().encode(model.saved) else { return nil }
        return ["subagent": String(decoding: json, as: UTF8.self)]
    }

    func apply(_ appearance: Appearance) {
        padded.edgeColor = appearance.backgroundColor
        model.font = appearance.appFont
        model.codeFont = appearance.diffFont
        model.background = Color(nsColor: appearance.backgroundColor)
    }

    func viewDidAttach() {}
    func terminate() { model.stop() }
    func releaseOwner() {
        onTitleChange = nil
        onDirectoryChange = nil
        onClose = nil
    }
}

struct SubagentView: View {
    let model: SubagentModel
    @State private var showsWholePrompt = false

    /// How much of a prompt shows before the rest is folded away.
    private static let promptLines = 12

    private var font: Font { Font(model.font as CTFont) }
    private var codeFont: Font { Font(model.codeFont as CTFont) }

    var body: some View {
        let subagent = model.subagent
        let activity = model.activity
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                header(subagent, activity)
                if let tokens = activity?.tokens {
                    section("Tokens") { self.tokens(tokens) }
                } else if model.hasLooked {
                    Text(
                        activity == nil
                            ? "Its transcript cannot be read\(subagent.isRunning ? " yet" : ""). Shown is what its hooks reported: its tool calls and times, with no tokens."
                            : "Its transcript has no token counts\(subagent.isRunning ? " yet" : "").")
                        .foregroundStyle(Color.ink(0.5))
                }
                if let prompt = activity?.prompt {
                    section("Prompt") { self.prompt(prompt) }
                }
                calls(subagent, activity)
                if let report = activity?.report {
                    section(subagent.isRunning ? "Latest reply" : "Final report") {
                        MarkdownView(text: report, font: model.font, codeFont: model.codeFont)
                            .textSelection(.enabled)
                    }
                }
            }
            .padding(20)
            .frame(maxWidth: 1100, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(font)
        .background(model.background)
    }

    private func caption(_ text: String) -> some View {
        Text(text.uppercased())
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(Color.ink(0.45))
    }

    private func section(_ title: String, @ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            caption(title)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// What it is and how it stands: type, model, how long, how many calls.
    private func header(_ subagent: Agent.Subagent, _ activity: SubagentActivity?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            caption("Subagent · \(model.agentTitle)")
            Text(subagent.title)
                .font(Font(NSFont.systemFont(ofSize: model.font.pointSize + 2, weight: .medium) as CTFont))
                .foregroundStyle(Color.ink(0.95))
                .textSelection(.enabled)
            HStack(spacing: 6) {
                Text(subagent.isRunning ? "Running" : "Done")
                    .foregroundStyle(subagent.isRunning ? Agent.State.working.color : Color.ink(0.6))
                ElapsedTime(since: subagent.started, until: subagent.ended)
                if let subtitle = subagent.subtitle {
                    Text("·")
                    Text(subtitle).lineLimit(1)
                }
                let count = max(subagent.toolCount, activity?.calls.count ?? 0)
                if count > 0 {
                    Text("·")
                    Text(count == 1 ? "1 tool call" : "\(count) tool calls").monospacedDigit()
                }
            }
            .foregroundStyle(Color.ink(0.5))
        }
    }

    private func tokens(_ tokens: TranscriptTokens) -> some View {
        let total = tokens.total
        let figures = [
            ("Input", total.input, "Read as new: neither from the cache nor written to it"),
            ("Output", total.output, "What it wrote"),
            ("Cache read", total.cacheRead, "Read from the cache"),
            ("Cache write", total.cacheWrite, "Written to the cache"),
            ("Largest context", tokens.largestContext, "The most any one of its replies read"),
        ]
        return HStack(alignment: .top, spacing: 28) {
            ForEach(figures, id: \.0) { name, count, help in
                VStack(alignment: .leading, spacing: 2) {
                    Text(count.formatted())
                        .font(Font(NSFont.monospacedDigitSystemFont(ofSize: model.font.pointSize + 2, weight: .medium) as CTFont))
                        .foregroundStyle(Color.ink(0.92))
                        .textSelection(.enabled)
                    Text(name).foregroundStyle(Color.ink(0.5))
                }
                .fixedSize()
                .help(help)
            }
        }
    }

    @ViewBuilder
    private func prompt(_ prompt: String) -> some View {
        let isLong = prompt.count > 1200 || prompt.split(separator: "\n", omittingEmptySubsequences: false).count > Self.promptLines
        Text(prompt)
            .lineLimit(isLong && !showsWholePrompt ? Self.promptLines : nil)
            .foregroundStyle(Color.ink(0.85))
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
        if isLong {
            Button(showsWholePrompt ? "Show less" : "Show all") { showsWholePrompt.toggle() }
                .buttonStyle(.plain)
                .foregroundStyle(Color.ink(0.55))
        }
    }

    /// Its tool calls in order: the transcript's when it could be read,
    /// else the latest the hooks reported.
    @ViewBuilder
    private func calls(_ subagent: Agent.Subagent, _ activity: SubagentActivity?) -> some View {
        if let calls = activity?.calls, !calls.isEmpty {
            section("Tool calls") {
                LazyVStack(alignment: .leading, spacing: 3) {
                    ForEach(calls) { call in
                        row(date: call.date, name: call.name, detail: call.detail, failed: call.failed)
                    }
                }
            }
        } else if !subagent.tools.isEmpty {
            section(subagent.toolCount > subagent.tools.count ? "Tool calls · the latest \(subagent.tools.count) of \(subagent.toolCount)" : "Tool calls") {
                LazyVStack(alignment: .leading, spacing: 3) {
                    ForEach(subagent.tools) { call in
                        row(date: call.date, name: call.name, detail: call.detail, failed: call.failed)
                    }
                }
            }
        } else if model.hasLooked {
            Text(subagent.isRunning ? "No tool calls yet." : "It made no tool calls.").foregroundStyle(Color.ink(0.5))
        }
    }

    private func row(date: Date?, name: String, detail: String?, failed: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(date.map { $0.formatted(date: .omitted, time: .standard) } ?? "")
                .foregroundStyle(Color.ink(0.4))
                .frame(width: model.codeFont.pointSize * 7, alignment: .leading)
            if failed {
                IconView(.dismissCircleFilled, size: 12)
                    .foregroundStyle(Agent.State.blocked.color)
                    .help("Failed")
            }
            Text(name).foregroundStyle(failed ? Agent.State.blocked.color : Color.ink(0.9))
            if let detail {
                Text(detail)
                    .foregroundStyle(Color.ink(0.6))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(detail)
            }
            Spacer(minLength: 0)
        }
        .font(codeFont)
        .monospacedDigit()
        .textSelection(.enabled)
    }
}
