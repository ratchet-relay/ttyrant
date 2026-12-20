import AppKit
import Observation
import SwiftUI
import TTYrantKit

/// What the Git panel shows. The window controller fills it from the git
/// monitor of the active pane's directory.
@MainActor
@Observable
final class GitPanelModel {
    var status: GitStatus?
    /// How many of the window's panes are in each working tree, by its path.
    var paneCounts: [String: Int] = [:]
    /// The working trees being looked at or removed, by path.
    var busyWorktrees: Set<String> = []
    var font = NSFont.systemFont(ofSize: 13)

    /// The file whose change the Diff panel shows, and which of its changes.
    var shown: (path: String, staged: Bool)?
    /// What git said when it refused to stage, unstage or commit.
    var problem: String?
    /// The commit message being written. One per window: it stays when the
    /// panel turns to another repository.
    var message = ""
    var isCommitting = false

    /// Called with a file, and whether its staged change is meant, when its row is clicked.
    @ObservationIgnored var onShowDiff: (GitFile, Bool) -> Void = { _, _ in }
    @ObservationIgnored var onStage: ([GitFile]) -> Void = { _ in }
    @ObservationIgnored var onUnstage: ([GitFile]) -> Void = { _ in }
    @ObservationIgnored var onRefresh: () -> Void = {}
    /// Called to commit what is staged, with the message as written.
    @ObservationIgnored var onCommit: (String) -> Void = { _ in }
    /// Called with a working tree's path when its row is clicked.
    @ObservationIgnored var onOpenWorktree: (String) -> Void = { _ in }
    /// Called with a working tree to remove, once its work is merged.
    @ObservationIgnored var onRemoveWorktree: (GitWorktree) -> Void = { _ in }
    /// Called by the header's button that puts the panel away.
    @ObservationIgnored var onHide: () -> Void = {}
}

/// The repository the active pane is in: its branch and what has changed.
struct GitPanelView: View {
    let model: GitPanelModel

    /// The panel as an AppKit view, sized by the dock and not by its contents.
    @MainActor
    static func hosted(_ model: GitPanelModel) -> NSView {
        let view = NSHostingView(rootView: GitPanelView(model: model))
        view.sizingOptions = []
        return view
    }

    private var font: Font { Font(model.font as CTFont) }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Git")
                    .font(font.weight(.semibold))
                    .foregroundStyle(Color(white: 0.88))
                Spacer()
                PanelHeaderButton(symbol: "arrow.clockwise", help: "Refresh", action: model.onRefresh)
                PanelHeaderButton(symbol: "minus", help: "Hide", action: model.onHide)
            }
            .padding(.leading, 14)
            .padding(.trailing, 8)
            .frame(height: 40)

            if let status = model.status {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        GitHeadRow(status: status)
                        if status.worktrees.count > 1 {
                            heading("Worktrees", status.worktrees.count)
                            ForEach(status.worktrees, id: \.path) { worktree in
                                GitWorktreeRow(
                                    worktree: worktree, isCurrent: worktree.path == status.root,
                                    paneCount: model.paneCounts[worktree.path] ?? 0,
                                    isMain: worktree.path == status.worktrees.first?.path,
                                    isBusy: model.busyWorktrees.contains(worktree.path),
                                    open: { model.onOpenWorktree(worktree.path) },
                                    remove: { model.onRemoveWorktree(worktree) })
                            }
                        }
                        if status.files.isEmpty {
                            Text("Nothing to commit")
                                .foregroundStyle(Color(white: 0.5))
                                .padding(.horizontal, 8)
                                .padding(.top, 6)
                        }
                        if let problem = model.problem {
                            Text(problem)
                                .foregroundStyle(GitChange.deleted.color)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                                .padding(.horizontal, 8)
                                .padding(.top, 6)
                        }
                        section("Conflicts", status.conflicts, staged: false, root: status.root)
                        section("Staged", status.stagedFiles, staged: true, root: status.root)
                        section("Changes", status.changedFiles, staged: false, root: status.root)
                        section("Untracked", status.untrackedFiles, staged: false, root: status.root)
                    }
                    .font(font)
                    .padding(.horizontal, 8)
                    .padding(.bottom, 8)
                }
                if !status.stagedFiles.isEmpty || !model.message.isEmpty {
                    GitCommitBox(model: model, staged: status.stagedFiles.count, font: font)
                }
            } else {
                Text("Not a git repository")
                    .font(font)
                    .foregroundStyle(Color(white: 0.5))
                    .padding(.horizontal, 16)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .ignoresSafeArea()
    }

    @ViewBuilder
    private func section(_ title: String, _ files: [GitFile], staged: Bool, root: String) -> some View {
        if !files.isEmpty {
            heading(title, files.count) {
                PanelHeaderButton(
                    symbol: staged ? "minus" : "plus", help: staged ? "Unstage All" : "Stage All",
                    action: { staged ? model.onUnstage(files) : model.onStage(files) })
            }
            ForEach(files, id: \.path) { file in
                GitFileRow(
                    file: file, staged: staged, root: root,
                    isShown: model.shown.map { $0.path == file.path && $0.staged == staged } ?? false,
                    show: { model.onShowDiff(file, staged) },
                    toggle: { staged ? model.onUnstage([file]) : model.onStage([file]) })
            }
        }
    }
}

extension GitPanelView {
    private func heading(_ title: String, _ count: Int) -> some View {
        heading(title, count) { EmptyView() }
    }

    private func heading(_ title: String, _ count: Int, @ViewBuilder button: () -> some View) -> some View {
        HStack(spacing: 6) {
            Text(title)
            Text("\(count)").monospacedDigit()
            Spacer()
            button()
        }
        .font(font.weight(.semibold))
        .foregroundStyle(Color(white: 0.5))
        .padding(.leading, 8)
        .padding(.top, 8)
        .frame(height: 30, alignment: .bottomLeading)
        .accessibilityAddTraits(.isHeader)
    }
}

/// One working tree of the repository. A click goes to a pane that is in
/// it, or opens a tab there.
private struct GitWorktreeRow: View {
    let worktree: GitWorktree
    /// Whether the active pane is in this one.
    let isCurrent: Bool
    let paneCount: Int
    /// The main working tree is never removed.
    let isMain: Bool
    let isBusy: Bool
    let open: () -> Void
    let remove: () -> Void
    @State private var isHovered = false

    private var folder: String { (worktree.path as NSString).lastPathComponent }

    var body: some View {
        HStack(spacing: 6) {
            Text(worktree.name)
                .lineLimit(1)
                .truncationMode(.middle)
                .layoutPriority(1)
            Text(isBusy ? "checking…" : worktree.isPrunable ? "missing" : folder)
                .lineLimit(1)
                .truncationMode(.head)
                .foregroundStyle(Color(white: 0.5))
            Spacer(minLength: 4)
            if paneCount > 0 {
                Text("\(paneCount)")
                    .monospacedDigit()
                    .fixedSize()
                    .foregroundStyle(Color(white: 0.5))
                    .help(paneCount == 1 ? "1 pane here" : "\(paneCount) panes here")
            }
        }
        .foregroundStyle(Color(white: worktree.isPrunable ? 0.5 : isCurrent ? 0.95 : 0.82))
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, minHeight: 26, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(
                    isCurrent
                        ? Color.accentColor.opacity(0.35)
                        : Color(nsColor: isHovered ? TabBarView.tabColor : .clear))
        )
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .onTapGesture(perform: open)
        .help(worktree.path)
        .contextMenu {
            Button(paneCount > 0 ? "Show" : "Open in New Tab", action: open)
                .disabled(worktree.isPrunable)
            Button("Reveal in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: worktree.path)])
            }
            .disabled(worktree.isPrunable)
            Button("Copy Path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(worktree.path, forType: .string)
            }
            if !isMain {
                Divider()
                Button("Remove Worktree…", action: remove)
                    .disabled(isBusy)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isCurrent ? [.isButton, .isSelected] : .isButton)
    }
}

/// Where a commit's message is written, under the files: the first line is
/// its subject. Return starts a new line; Command-Return commits.
private struct GitCommitBox: View {
    let model: GitPanelModel
    let staged: Int
    let font: Font

    private var canCommit: Bool {
        staged > 0 && !model.isCommitting && !model.message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func commit() {
        guard canCommit else { return }
        model.onCommit(model.message)
    }

    var body: some View {
        VStack(spacing: 6) {
            TextEditor(text: Binding(get: { model.message }, set: { model.message = $0 }))
                .font(font)
                .scrollContentBackground(.hidden)
                .padding(.horizontal, 3)
                .padding(.vertical, 5)
                .frame(height: 72)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color(white: 0.11)))
                .overlay(alignment: .topLeading) {
                    if model.message.isEmpty {
                        Text("Commit message")
                            .font(font)
                            .foregroundStyle(Color(white: 0.4))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .allowsHitTesting(false)
                    }
                }
                .disabled(model.isCommitting)
                .onKeyPress(keys: [.return]) { press in
                    guard press.modifiers.contains(.command) else { return .ignored }
                    commit()
                    return .handled
                }
            Button(action: commit) {
                Text(model.isCommitting ? "Committing…" : staged == 1 ? "Commit 1 File" : "Commit \(staged) Files")
                    .font(font.weight(.medium))
                    .frame(maxWidth: .infinity, minHeight: 26)
                    .foregroundStyle(Color(white: canCommit ? 0.95 : 0.5))
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(canCommit ? Color.accentColor.opacity(0.6) : Color(white: 0.16)))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canCommit)
            .help("Commit what is staged (Command-Return)")
        }
        .padding(8)
    }
}

/// A button in a panel's header.
struct PanelHeaderButton: View {
    let symbol: String
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color(white: 0.72))
        .help(help)
        .accessibilityLabel(help)
    }
}

/// Where HEAD is, and how far it is from its upstream.
private struct GitHeadRow: View {
    let status: GitStatus

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "arrow.triangle.branch")
                .foregroundStyle(Color(white: 0.6))
            Text(status.headName)
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(Color(white: 0.95))
            Spacer(minLength: 4)
            if status.ahead > 0 { count("arrow.up", status.ahead, "ahead of \(status.upstream ?? "upstream")") }
            if status.behind > 0 { count("arrow.down", status.behind, "behind \(status.upstream ?? "upstream")") }
            if status.stashes > 0 { count("tray.full", status.stashes, status.stashes == 1 ? "stash" : "stashes") }
        }
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
        .help(status.root)
    }

    private func count(_ symbol: String, _ number: Int, _ meaning: String) -> some View {
        HStack(spacing: 2) {
            Image(systemName: symbol).imageScale(.small)
            Text("\(number)").monospacedDigit()
        }
        .foregroundStyle(Color(white: 0.65))
        .help("\(number) \(meaning)")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(number) \(meaning)")
    }
}

private struct GitFileRow: View {
    let file: GitFile
    /// Whether the row stands for the file's change in the index.
    let staged: Bool
    let root: String
    var isShown = false
    var show: () -> Void = {}
    /// Stages the file's change, or unstages it.
    var toggle: () -> Void = {}
    @State private var isHovered = false

    private var change: GitChange {
        if file.isConflicted { return .conflicted }
        return (staged ? file.staged : file.unstaged) ?? .modified
    }

    private var lines: GitLines? { staged ? file.stagedLines : file.unstagedLines }
    private var name: String { (file.path as NSString).lastPathComponent }
    private var folder: String { (file.path as NSString).deletingLastPathComponent }
    private var url: URL { URL(fileURLWithPath: root).appendingPathComponent(file.path) }

    var body: some View {
        HStack(spacing: 6) {
            Text(String(change.rawValue))
                .fontWeight(.semibold)
                .foregroundStyle(change.color)
                .frame(width: 12)
                .accessibilityLabel(change.meaning)
            Text(name)
                .lineLimit(1)
                .truncationMode(.middle)
                .strikethrough(change == .deleted)
                .layoutPriority(1)
            if !folder.isEmpty {
                Text(folder)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .foregroundStyle(Color(white: 0.5))
            }
            Spacer(minLength: 4)
            if let added = lines?.added, added > 0 {
                Text("+\(added)").monospacedDigit().fixedSize().foregroundStyle(GitChange.added.color)
            }
            if let deleted = lines?.deleted, deleted > 0 {
                Text("−\(deleted)").monospacedDigit().fixedSize().foregroundStyle(GitChange.deleted.color)
            }
            // Always there, so that it can be found; brighter under the pointer.
            Button(action: toggle) {
                Image(systemName: staged ? "minus" : "plus")
                    .imageScale(.small)
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color(white: isHovered ? 0.95 : 0.5))
            .help(staged ? "Unstage" : "Stage")
        }
        .foregroundStyle(Color(white: 0.82))
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, minHeight: 26, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isShown ? Color.accentColor.opacity(0.35) : Color(nsColor: isHovered ? TabBarView.tabColor : .clear))
        )
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .onTapGesture(perform: show)
        .help(file.originalPath.map { "\($0) → \(file.path)" } ?? file.path)
        .contextMenu {
            Button(staged ? "Unstage" : "Stage", action: toggle)
            Divider()
            Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                .disabled(change == .deleted)
            Button("Copy Path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(url.path, forType: .string)
            }
        }
    }
}

extension GitChange {
    /// Soft colors that sit on the terminal's dark background.
    var color: Color {
        switch self {
        case .added: Color(red: 0.55, green: 0.76, blue: 0.56)
        case .deleted: Color(red: 0.86, green: 0.50, blue: 0.50)
        case .modified, .typeChanged: Color(red: 0.86, green: 0.74, blue: 0.50)
        case .renamed, .copied: Color(red: 0.55, green: 0.74, blue: 0.76)
        case .conflicted: Color(red: 0.90, green: 0.60, blue: 0.40)
        case .untracked: Color(white: 0.6)
        }
    }

    fileprivate var meaning: String {
        switch self {
        case .added: "Added"
        case .deleted: "Deleted"
        case .modified: "Modified"
        case .typeChanged: "Type changed"
        case .renamed: "Renamed"
        case .copied: "Copied"
        case .conflicted: "Conflicted"
        case .untracked: "Untracked"
        }
    }
}
