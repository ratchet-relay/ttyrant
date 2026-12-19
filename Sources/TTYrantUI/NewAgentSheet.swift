import AppKit
import Observation
import SwiftUI
import TTYrantKit

/// What the New Agent sheet asks: where the agent works, and for a new
/// working tree its branch and folder.
@MainActor
@Observable
final class NewAgentModel {
    /// The repository's main working tree; new ones go beside it.
    let mainWorktree: String
    /// The directory the agent starts in when no working tree is made.
    let directory: String
    /// What a new branch starts from, such as `origin/main`.
    let base: String

    var makesWorktree = true
    var branch = "" {
        didSet { if !folderWasEdited { folder = suggestedFolder } }
    }
    var folder = ""
    /// Once the user has typed a folder, the branch no longer names it.
    var folderWasEdited = false
    var isWorking = false
    var problem: String?

    /// Called with the directory to start `claude` in.
    @ObservationIgnored var onCreate: (String) -> Void = { _ in }
    @ObservationIgnored var onCancel: () -> Void = {}

    init(mainWorktree: String, directory: String, base: String) {
        self.mainWorktree = mainWorktree
        self.directory = directory
        self.base = base
    }

    private var suggestedFolder: String {
        let branch = branch.trimmingCharacters(in: .whitespaces)
        return branch.isEmpty ? "" : NewWorktree.folder(forBranch: branch, mainWorktree: mainWorktree)
    }

    var canCreate: Bool {
        !isWorking && (!makesWorktree || (!branch.trimmingCharacters(in: .whitespaces).isEmpty && !folder.isEmpty))
    }

    func create() {
        guard canCreate else { return }
        guard makesWorktree else {
            onCreate(directory)
            return
        }
        isWorking = true
        problem = nil
        let (branch, folder, base, repository) = (branch, (folder as NSString).expandingTildeInPath, base, mainWorktree)
        Task.detached(priority: .userInitiated) { [weak self] in
            let refusal = NewWorktree.create(branch: branch, at: folder, from: base, in: repository)
            await self?.finished(folder, refusal)
        }
    }

    private func finished(_ folder: String, _ refusal: String?) {
        isWorking = false
        if let refusal {
            problem = refusal
        } else {
            onCreate(folder)
        }
    }
}

struct NewAgentSheet: View {
    @Bindable var model: NewAgentModel
    @FocusState private var branchHasFocus: Bool

    /// The sheet as a window, for `beginSheet`.
    @MainActor
    static func window(_ model: NewAgentModel) -> NSWindow {
        let window = NSWindow(contentViewController: NSHostingController(rootView: NewAgentSheet(model: model)))
        window.styleMask = [.titled]
        return window
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("New Agent")
                .font(.headline)
            Picker("Works in", selection: $model.makesWorktree) {
                Text("A new worktree").tag(true)
                Text("This directory").tag(false)
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if model.makesWorktree {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 10) {
                    GridRow {
                        Text("Branch").gridColumnAlignment(.trailing)
                        TextField("feature/12-what-it-does", text: $model.branch)
                            .focused($branchHasFocus)
                    }
                    GridRow {
                        Text("Folder")
                        TextField(
                            "Beside the repository",
                            text: Binding(
                                get: { model.folder },
                                set: {
                                    model.folder = $0
                                    model.folderWasEdited = !$0.isEmpty
                                }))
                    }
                    GridRow {
                        Text("From")
                        Text(model.base == "HEAD" ? "The current commit" : model.base)
                            .foregroundStyle(.secondary)
                    }
                }
                .textFieldStyle(.roundedBorder)
            } else {
                Text(PathDisplay.abbreviated(model.directory, home: NSHomeDirectory()))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
            }

            if let problem = model.problem {
                Text(problem)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }

            HStack {
                if model.isWorking { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel", action: model.onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Start Claude", action: model.create)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.canCreate)
            }
        }
        .padding(20)
        .frame(width: 440)
        .onAppear { branchHasFocus = true }
    }
}
