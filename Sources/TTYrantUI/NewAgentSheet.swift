import AppKit
import Observation
import SwiftUI
import TTYrantKit

/// What the New Agent dialog asks: the directory the agent works in, in a
/// repository a branch to give it a new working tree for, and whether it gets
/// a tab of its own.
@MainActor
@Observable
final class NewAgentModel {
    /// The directory, as typed.
    private(set) var directory: String
    /// The main working tree of the repository the directory is in; nil when
    /// it is in none.
    private(set) var mainWorktree: String?
    /// What a new branch starts from, such as `origin/main`.
    private(set) var base = "HEAD"
    /// Whether git is being asked about the directory.
    private(set) var isLooking = false

    /// The new working tree's branch. With none, the agent works in the
    /// directory itself.
    var branch = "" {
        didSet {
            // A field writes its text again when it is locked.
            guard branch != oldValue else { return }
            failure = nil
            suggestWorktree()
        }
    }
    /// Where the new working tree goes: named by the repository and the
    /// branch until the user says otherwise.
    private(set) var worktree = "" {
        didSet {
            guard worktree != oldValue else { return }
            worktreeProblem = nil
            failure = nil
        }
    }
    /// Whether the user says where the working tree goes.
    var choosesWorktree = false {
        didSet {
            guard !choosesWorktree else { return }
            parent = nil
            worktreeWasTyped = false
            suggestWorktree()
        }
    }
    private var worktreeWasTyped = false
    /// The directory chosen to hold the working tree; nil for beside the repository.
    private var parent: String?

    /// Why the agent cannot start in the terminal the dialog was opened from;
    /// nil when it can.
    let needsNewTab: String?
    /// The user's choice, which counts only while there is one.
    var wantsNewTab = true
    var opensNewTab: Bool { needsNewTab != nil || wantsNewTab }

    /// Whether the new working tree is being made.
    private(set) var isWorking = false
    private(set) var directoryProblem: String?
    private(set) var worktreeProblem: String?
    /// Why git did not make the working tree.
    private(set) var failure: String?

    /// Called with the directory to start `claude` in, and whether in a new tab.
    @ObservationIgnored var onCreate: (_ directory: String, _ inNewTab: Bool) -> Void = { _, _ in }
    @ObservationIgnored var onCancel: () -> Void = {}

    init(directory: String, needsNewTab: String? = nil) {
        self.directory = PathDisplay.abbreviated(directory, home: NSHomeDirectory())
        self.needsNewTab = needsNewTab
        look()
    }

    private static func fullPath(_ text: String) -> String {
        (text.trimmingCharacters(in: .whitespaces) as NSString).expandingTildeInPath
    }

    private static func isDirectory(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return path.hasPrefix("/") && FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }

    /// Takes the directory the user typed or chose.
    func name(directory text: String) {
        guard text != directory else { return }
        directory = text
        directoryProblem = nil
        failure = nil
        look()
    }

    /// Finds the repository the directory is in, if any. What was known stays
    /// until git answers, so the fields do not come and go while typing.
    private func look() {
        let text = directory, path = Self.fullPath(text)
        isLooking = Self.isDirectory(path) && TerminalWindowController.isInRepository(path)
        guard isLooking else {
            found(nil, base: "HEAD", for: text)
            return
        }
        Task.detached(priority: .userInitiated) { [weak self] in
            let main = NewWorktree.mainWorktree(of: path)
            await self?.found(main, base: main.map(NewWorktree.base(in:)) ?? "HEAD", for: text)
        }
    }

    private func found(_ main: String?, base: String, for text: String) {
        // Another has been typed since.
        guard text == directory else { return }
        isLooking = false
        mainWorktree = main
        self.base = base
        suggestWorktree()
    }

    private var branchName: String { branch.trimmingCharacters(in: .whitespaces) }

    /// Whether the agent gets a new working tree.
    var makesWorktree: Bool { mainWorktree != nil && !branchName.isEmpty }

    private func suggestWorktree() {
        guard !worktreeWasTyped else { return }
        guard makesWorktree, let mainWorktree else {
            worktree = ""
            return
        }
        worktree = PathDisplay.abbreviated(
            NewWorktree.directory(forBranch: branchName, mainWorktree: mainWorktree, in: parent), home: NSHomeDirectory())
    }

    /// Takes where the user typed the working tree goes. Clearing it goes
    /// back to the name the branch gives it.
    func type(worktree text: String) {
        guard text != worktree else { return }
        worktree = text
        worktreeWasTyped = !text.isEmpty
        if text.isEmpty { parent = nil }
    }

    /// Puts the new working tree in `parent`. The branch still names its own
    /// directory there, as git makes a working tree only in a new one.
    func choose(parent: String) {
        self.parent = parent
        worktreeWasTyped = false
        suggestWorktree()
    }

    /// Where the panel to choose the directory starts.
    var directoryChooserStart: String {
        let path = Self.fullPath(directory)
        return Self.isDirectory(path) ? path : NSHomeDirectory()
    }

    /// Where the panel to choose what holds the working tree starts.
    var worktreeChooserStart: String {
        parent ?? mainWorktree.map { ($0 as NSString).deletingLastPathComponent } ?? NSHomeDirectory()
    }

    var canCreate: Bool {
        !isWorking && !isLooking && !Self.fullPath(directory).isEmpty
            && (!makesWorktree || !Self.fullPath(worktree).isEmpty)
    }

    func create() {
        guard canCreate else { return }
        directoryProblem = nil
        worktreeProblem = nil
        failure = nil
        let directory = Self.fullPath(directory)
        guard Self.isDirectory(directory) else {
            directoryProblem = "There is no directory at \(self.directory)."
            return
        }
        guard makesWorktree, let mainWorktree else {
            onCreate(directory, opensNewTab)
            return
        }
        let worktree = Self.fullPath(worktree)
        guard worktree.hasPrefix("/") else {
            worktreeProblem = "Give the worktree's full path."
            return
        }
        isWorking = true
        let (branch, base) = (branchName, base)
        Task.detached(priority: .userInitiated) { [weak self] in
            let refusal = NewWorktree.create(branch: branch, at: worktree, from: base, in: mainWorktree)
            await self?.finished(worktree, refusal)
        }
    }

    private func finished(_ worktree: String, _ refusal: String?) {
        isWorking = false
        if let refusal {
            failure = refusal
        } else {
            onCreate(worktree, opensNewTab)
        }
    }
}

struct NewAgentSheet: View {
    @Bindable var model: NewAgentModel
    @FocusState private var focus: Field?
    /// The field that last had the keyboard, to give it back once the fields
    /// are unlocked.
    @State private var lastFocus: Field?

    private enum Field { case directory, branch, worktree }

    var body: some View {
        Dialog(
            title: "New Agent", outcome: model.failure.map { .failure($0) },
            progress: model.isWorking ? "Creating the worktree…" : nil, action: "Start Claude", canAct: model.canCreate,
            canCancel: !model.isWorking, act: { create() }, cancel: { model.onCancel() }
        ) {
            DialogFields {
                DialogRow(label: "Directory", problem: model.directoryProblem) {
                    HStack {
                        TextField(
                            "Where Claude works",
                            text: Binding(get: { model.directory }, set: { model.name(directory: $0) }))
                            .focused($focus, equals: .directory)
                            .accessibilityLabel("Directory")
                        Button(action: chooseDirectory) { IconView(.folder) }
                            .help("Choose the directory")
                            .accessibilityLabel("Choose Directory")
                    }
                }
                if model.mainWorktree != nil {
                    DialogRow(label: "Branch") {
                        TextField("Optional, for a new worktree", text: $model.branch)
                            .help("The new branch starts from \(model.base == "HEAD" ? "the current commit" : model.base)")
                            .focused($focus, equals: .branch)
                            .accessibilityLabel("Branch")
                    }
                    DialogRow(label: "") {
                        Toggle("Choose where the worktree goes", isOn: $model.choosesWorktree)
                            .disabled(!model.makesWorktree)
                    }
                    DialogRow(label: "Worktree", problem: model.worktreeProblem) {
                        HStack {
                            TextField(
                                "Named by the branch",
                                text: Binding(get: { model.worktree }, set: { model.type(worktree: $0) }))
                                .focused($focus, equals: .worktree)
                                .accessibilityLabel("Worktree")
                            Button(action: chooseWorktreeParent) { IconView(.folder) }
                                .help("Choose the directory to put the worktree in")
                                .accessibilityLabel("Choose Worktree Directory")
                        }
                        .disabled(!model.choosesWorktree || !model.makesWorktree)
                    }
                }
                DialogRow(label: "") {
                    Toggle(
                        "Launch in a new tab",
                        isOn: Binding(get: { model.opensNewTab }, set: { model.wantsNewTab = $0 }))
                        .disabled(model.needsNewTab != nil)
                    if let reason = model.needsNewTab { DialogNote(reason) }
                }
            }
        }
        .onAppear { focus = .directory }
        .onChange(of: focus) { if let focus { lastFocus = focus } }
        .onChange(of: model.isWorking) {
            guard !model.isWorking, let lastFocus else { return }
            Task { focus = lastFocus }
        }
    }

    private func create() {
        model.create()
        if model.directoryProblem != nil { focus = .directory }
        if model.worktreeProblem != nil { focus = .worktree }
    }

    private func chooseDirectory() {
        let message = "Choose the directory Claude works in."
        guard let path = FileChooser.chooseDirectory(message, startingIn: model.directoryChooserStart) else { return }
        model.name(directory: PathDisplay.abbreviated(path, home: NSHomeDirectory()))
    }

    private func chooseWorktreeParent() {
        let message = "Choose the directory to put the new worktree in."
        guard let path = FileChooser.chooseDirectory(message, startingIn: model.worktreeChooserStart) else { return }
        model.choose(parent: path)
    }
}
