import AppKit
import DatabaseDriver
import Observation
import SwiftUI

/// The statements a designer tab wants to run, for the user to read. This is
/// the only way from the designer to the database.
@MainActor
@Observable
final class TableDesignReview {
    enum Phase: Equatable {
        case asking
        /// Connecting, and seeing that the table is still what was edited.
        case checking
        /// The database has the statements.
        case running
        /// It was asked to stop, and has not said how that went.
        case stopping
        /// Some statements are done and the rest are not.
        case halfApplied
    }

    /// What is edited changed after the tab read it.
    struct Outdated: Error {}

    let name: String
    let place: String
    let isNew: Bool
    let script: TableScript
    let warnings: [String]
    /// What is changed, in a word.
    let noun: String
    let dialect: SQLDialect?
    private(set) var phase = Phase.asking
    private(set) var failure: String?
    /// Where in the script the database points.
    private(set) var mark: NSRange?
    /// What the database said was wrong with the statements, while that is shown.
    @ObservationIgnored private var error: DatabaseError?

    /// Runs the statements, calling back right before they are sent.
    @ObservationIgnored var perform: (_ willSend: @escaping @MainActor () -> Void) async throws -> Void = { _ in }
    /// The question, and who gets to a new table.
    @ObservationIgnored var confirm: @MainActor (String, String) -> Bool = { Confirm.ask($0, detail: $1, button: "Create") }
    @ObservationIgnored var onApplied: () -> Void = {}
    @ObservationIgnored var onHalfApplied: () -> Void = {}
    /// The sheet was closed on an error.
    @ObservationIgnored var onFailed: (DatabaseError) -> Void = { _ in }
    @ObservationIgnored var onClose: () -> Void = {}
    @ObservationIgnored private var task: Task<Void, Never>?

    init(name: String, place: String, isNew: Bool, script: TableScript, warnings: [String], noun: String = "table", dialect: SQLDialect?) {
        self.name = name
        self.place = place
        self.isNew = isNew
        self.script = script
        self.warnings = warnings
        self.noun = noun
        self.dialect = dialect
    }

    /// A table's is a script of statements; a routine is one thing that is saved.
    var action: String { noun == "table" ? "Run" : "Save" }

    /// Asks about a warning, unless the sheet was closed meanwhile.
    func goesOn(despite warning: String) async -> Bool {
        await Confirm.fromTask { self.task?.isCancelled == false && self.confirm("Create “\(self.name)”?", warning) }
    }

    func run() {
        guard phase == .asking else { return }
        phase = .checking
        failure = nil
        mark = nil
        error = nil
        task = Task {
            do {
                try await perform { self.phase = .running }
                onClose()
                onApplied()
            } catch {
                failed(error)
            }
        }
    }

    private func failed(_ error: any Error) {
        // Canceled before anything was sent: the sheet is gone already.
        if phase == .checking, Task.isCancelled { return }
        // The user said no to a warning.
        if phase == .checking, error is CancellationError {
            phase = .asking
            return
        }
        if error is Outdated {
            failure = "The \(noun) was changed after this tab read it, so nothing was run. Cancel, then reload the tab to see it as it is now."
            phase = .asking
            return
        }
        let wasSent = phase != .checking
        let error = error as? DatabaseError
        self.error = error
        mark = error?.position.flatMap { QueryText.mark($0, of: script.sql, in: script.sql) }
        let done = error?.resultsBefore.count ?? 0
        // Without a transaction, what was done stays done. When the
        // connection is lost, nobody said how far it got.
        if wasSent, !isNew, !script.isAtomic, done > 0 || error?.kind == .connection {
            let what = done > 0 ? "\(done) of \(script.statements.count) statements ran and cannot be taken back." : "Some statements may have run."
            failure = [error.map(ConnectionStore.describe), what].compactMap { $0 }.joined(separator: "\n")
            phase = .halfApplied
            onHalfApplied()
            return
        }
        if phase == .stopping, error?.kind == .canceled { return onClose() }
        failure = error.map(ConnectionStore.describe) ?? "The statements could not be run."
        phase = .asking
    }

    /// Closes the sheet. Once the database has the statements, asks it to
    /// stop and waits to hear how that went.
    func cancel() {
        task?.cancel()
        switch phase {
        case .asking, .checking, .halfApplied:
            onClose()
            if let error { onFailed(error) }
        case .running: phase = .stopping
        case .stopping: break
        }
    }
}

struct TableDesignReviewSheet: View {
    let model: TableDesignReview

    @MainActor
    static func window(_ model: TableDesignReview) -> NSWindow {
        let window = NSWindow(contentViewController: NSHostingController(rootView: TableDesignReviewSheet(model: model).themedDialog()))
        window.styleMask = [.titled]
        return window
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(model.isNew ? "Create “\(model.name)”?" : "Change “\(model.name)”?").font(.headline)
                Text(model.place).foregroundStyle(.secondary)
            }
            if !model.warnings.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(model.warnings, id: \.self) { Label($0, icon: .warning) }
                }
                .foregroundStyle(Color.part(.warning))
                .fixedSize(horizontal: false, vertical: true)
            }
            DialogSQL(sql: model.script.sql, dialect: model.dialect, mark: model.mark)
            Text(
                model.script.isAtomic
                    ? "It runs in one transaction: all of it is done, or none."
                    : "This database cannot take these statements back. If one fails, those before it stay done.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let failure = model.failure {
                Label(failure, icon: .error)
                    .foregroundStyle(Color.part(.failure))
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            HStack {
                if let progress {
                    ProgressView().controlSize(.small)
                    Text(progress).foregroundStyle(.secondary)
                }
                Spacer()
                Button(model.phase == .halfApplied ? "Close" : "Cancel") { model.cancel() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(model.phase == .stopping)
                if model.phase != .halfApplied {
                    Button(model.action) { model.run() }
                        .accentButton()
                        .keyboardShortcut(.defaultAction)
                        .disabled(model.phase != .asking)
                }
            }
        }
        .padding(20)
        .frame(width: 600)
    }

    private var progress: String? {
        switch model.phase {
        case .asking, .halfApplied: nil
        case .checking: "Checking the \(model.noun)…"
        case .running: "Running…"
        case .stopping: "Stopping…"
        }
    }
}
