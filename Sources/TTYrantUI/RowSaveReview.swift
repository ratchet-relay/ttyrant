import DatabaseDriver
import Observation
import SwiftUI

/// The statements that save the rows changed in a result, for the user to
/// read. This is the only way from the grid to the database.
@MainActor
@Observable
final class RowSaveReview {
    enum Phase: Equatable {
        case asking, saving
        /// It was asked to stop, and has not said how that went.
        case stopping
        /// The connection was lost as it was saving.
        case uncertain
    }

    let place: String
    let script: RowScript
    let dialect: SQLDialect?
    /// The tab has a transaction open, which the changes become part of. A
    /// save that fails can end it: the next one is then for good.
    private(set) var isInTransaction: Bool
    private(set) var phase = Phase.asking
    private(set) var failure: String?
    /// The change that could not be saved, by its place in the script's.
    private(set) var failed: Int?

    @ObservationIgnored var perform: () async throws -> SavedRows = { SavedRows(keys: []) }
    @ObservationIgnored var stop: () -> Void = {}
    @ObservationIgnored var onSaved: (SavedRows) -> Void = { _ in }
    @ObservationIgnored var onFailed: (RowSaveError) -> Void = { _ in }
    @ObservationIgnored var onClose: () -> Void = {}

    init(place: String, script: RowScript, isInTransaction: Bool, dialect: SQLDialect?) {
        self.place = place
        self.script = script
        self.dialect = dialect
        self.isInTransaction = isInTransaction
    }

    var title: String {
        let count = script.statements.count
        return "Save \(count.formatted()) \(count == 1 ? "row" : "rows") of “\(script.rows.table.name)”?"
    }

    var note: String {
        isInTransaction
            ? "The tab has a transaction open. The changes are part of it, and are lost unless you commit it."
            : "It runs in one transaction: all of it is done, or none."
    }

    func save() {
        guard phase == .asking else { return }
        phase = .saving
        failure = nil
        failed = nil
        Task {
            do {
                let saved = try await perform()
                onClose()
                onSaved(saved)
            } catch {
                show(error)
            }
        }
    }

    private func show(_ error: any Error) {
        var error = error as? RowSaveError
            ?? RowSaveError(
                error as? DatabaseError
                    ?? DatabaseError(kind: error is CancellationError ? .canceled : .query, message: String(describing: error)))
        // It goes with its connection too.
        if isInTransaction, error.error.kind == .connection { error.endedTransaction = true }
        if error.endedTransaction { isInTransaction = false }
        onFailed(error)
        if error.error.kind == .canceled, !error.mayBeSaved, !error.endedTransaction { return onClose() }
        failure = Self.describe(error)
        failed = error.change
        phase = error.mayBeSaved ? .uncertain : .asking
    }

    static func describe(_ error: RowSaveError) -> String {
        var lines = [ConnectionStore.describe(error.error)]
        if error.endedTransaction { lines.append("The transaction you had open was rolled back, with everything done in it.") }
        if error.mayBeSaved {
            lines.append("The connection was lost while saving, so the changes may be saved or not. Run the query again to see.")
        }
        return lines.joined(separator: "\n")
    }

    /// Closes the sheet. While it saves, asks it to stop and waits to hear
    /// how that went.
    func cancel() {
        switch phase {
        case .asking, .uncertain: onClose()
        case .saving:
            phase = .stopping
            stop()
        case .stopping: break
        }
    }
}

struct RowSaveSheet: View {
    let model: RowSaveReview

    var body: some View {
        Dialog(
            title: model.title, place: model.place, width: .code, outcome: model.failure.map { .failure($0) },
            progress: progress, action: "Save", canAct: model.phase == .asking, canCancel: model.phase != .stopping,
            act: { model.save() }, cancel: { model.cancel() }
        ) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(model.script.statements.enumerated()), id: \.offset) { _, statement in
                        Group {
                            // The one that failed is all in red, to be found among many.
                            if statement.change == model.failed {
                                Text(statement.sql + ";").foregroundStyle(Color.part(.failure))
                            } else {
                                CodeText(sql: statement.sql + ";", dialect: model.dialect)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
                .padding(10)
            }
            .frame(height: 260)
            .background(Color.part(.card), in: RoundedRectangle(cornerRadius: 6))
            DialogNote(model.note)
        }
    }

    private var progress: String? {
        switch model.phase {
        case .asking, .uncertain: nil
        case .saving: "Saving…"
        case .stopping: "Stopping…"
        }
    }
}
