import AppKit
import DatabaseDriver
import Observation
import SwiftUI
import TTYrantKit

/// Runs one maintenance statement on a table and keeps what the server says.
@MainActor
@Observable
final class TableMaintenanceModel {
    enum Phase: Equatable {
        case connecting
        /// The database has the statement.
        case running
        /// It was asked to stop, and has not said how that went.
        case stopping
        case succeeded
        /// Done, but the server warned: it may have skipped the table, or a part of it.
        case warned
        /// The server skipped the table, as the user may not do this to it.
        case denied
        case failed
    }

    let maintenance: TableMaintenance
    let table: CatalogObject
    /// Where the table is, such as `In app.public on Production`.
    let place: String
    let sql: String
    let dialect: SQLDialect
    private(set) var phase = Phase.connecting
    private(set) var messages: [ServerMessage] = []
    private(set) var failure: String?
    /// When the statement was sent, and when it was over.
    private(set) var started: Date?
    private(set) var ended: Date?
    private(set) var elapsed: Duration?

    /// Runs the statement, calling back right before it is sent and with each message.
    @ObservationIgnored var perform:
        (_ willSend: @escaping @MainActor () -> Void, _ onMessage: @escaping @MainActor (ServerMessage) -> Void) async throws -> Void = { _, _ in }
    @ObservationIgnored var onClose: () -> Void = {}
    @ObservationIgnored private var task: Task<Void, Never>?

    init(maintenance: TableMaintenance, table: CatalogObject, place: String, dialect: SQLDialect) {
        self.maintenance = maintenance
        self.table = table
        self.place = place
        self.dialect = dialect
        sql = maintenance.sql(QueryText.qualified(table.name, schema: table.schema, in: dialect))
    }

    var title: String {
        let what = maintenance.object == "Table" ? "" : "\(maintenance.object) of "
        return "\(maintenance.name) \(what)“\(table.name)”" + (maintenance.variant.map { " (\($0))" } ?? "")
    }
    var isOver: Bool { [.succeeded, .warned, .denied, .failed].contains(phase) }
    /// The statement and all the server said to it.
    var coloredReport: AttributedString {
        CodeText.colored(report, SQLSyntax(dialect: dialect).read(sql), ChromeColors.shared.code)
    }
    var report: String {
        ([sql] + messages.map(\.text) + [failure].compactMap { $0 }).joined(separator: "\n\n")
    }

    func run() {
        guard task == nil else { return }
        task = Task {
            var sent: ContinuousClock.Instant?
            do {
                try await perform {
                    self.phase = .running
                    self.started = Date()
                    sent = .now
                } _: {
                    self.messages.append($0)
                }
                finish(since: sent)
                phase = Self.outcome(of: messages)
            } catch {
                // Canceled while connecting: the sheet is gone already.
                guard phase != .connecting || !Task.isCancelled else { return }
                if phase == .stopping, (error as? DatabaseError)?.kind == .canceled { return onClose() }
                finish(since: sent)
                failure = ConnectionStore.describe(error)
                phase = .failed
            }
        }
    }

    /// How a statement that did not throw went.
    private static func outcome(of messages: [ServerMessage]) -> Phase {
        let levels = messages.map(\.level)
        if levels.contains(.error) { return .failed }
        // Only denials: nothing was done. With others, a part was, such as some of a table's partitions.
        if !levels.isEmpty, levels.allSatisfy({ $0 == .denied }) { return .denied }
        return levels.contains { $0 == .warning || $0 == .denied } ? .warned : .succeeded
    }

    private func finish(since sent: ContinuousClock.Instant?) {
        guard let sent else { return }
        ended = Date()
        elapsed = sent.duration(to: .now)
    }

    /// Closes the sheet. While the database has the statement, asks it to
    /// stop and waits: one that was done already shows its result.
    func cancel() {
        task?.cancel()
        switch phase {
        case .connecting, .succeeded, .warned, .denied, .failed: onClose()
        case .running: phase = .stopping
        case .stopping: break
        }
    }
}

struct TableMaintenanceSheet: View {
    let model: TableMaintenanceModel

    @MainActor
    static func window(_ model: TableMaintenanceModel) -> NSWindow {
        let window = NSWindow(contentViewController: NSHostingController(rootView: TableMaintenanceSheet(model: model).themedDialog()))
        window.styleMask = [.titled]
        return window
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(model.title)
                    .font(.headline)
                Text(model.place)
                    .foregroundStyle(.secondary)
            }

            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 4) {
                line("Status:") { status }
                line("Start Time:") { Text(Self.time(model.started)) }
                line("End Time:") { Text(Self.time(model.ended)) }
                line("Elapsed Time:") { Text(model.elapsed.map(Self.seconds) ?? "–") }
            }

            ScrollView {
                Text(model.coloredReport)
                    .foregroundStyle(Color.part(.text))
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
            .frame(height: 300)
            .background(Color.part(.card))
            .border(Color(nsColor: .separatorColor))

            HStack {
                Spacer()
                if model.isOver {
                    Button("Close") { model.cancel() }
                        .accentButton()
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button("Cancel") { model.cancel() }
                        .keyboardShortcut(.cancelAction)
                        .disabled(model.phase == .stopping)
                }
            }
        }
        .padding(20)
        .frame(width: 680)
        // Escape closes it too once it is over, when Return has the button.
        .onExitCommand { model.cancel() }
    }

    private func line(_ label: String, @ViewBuilder value: () -> some View) -> some View {
        GridRow {
            Text(label)
                .foregroundStyle(.secondary)
                .gridColumnAlignment(.trailing)
            value()
        }
    }

    @ViewBuilder private var status: some View {
        switch model.phase {
        case .connecting: progress("Connecting…")
        case .running: progress("Running…")
        case .stopping: progress("Stopping…")
        case .succeeded: Label("Succeeded", icon: .checkmarkCircleFilled).foregroundStyle(Color.part(.success))
        case .warned: Label("Finished with warnings", icon: .warning).foregroundStyle(Color.part(.warning))
        case .denied: Label("Not permitted: the table was skipped", icon: .error).foregroundStyle(Color.part(.failure))
        case .failed: Label("Failed", icon: .error).foregroundStyle(Color.part(.failure))
        }
    }

    private func progress(_ text: String) -> some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.small)
            Text(text)
        }
    }

    private static func time(_ date: Date?) -> String {
        date?.formatted(date: .abbreviated, time: .standard) ?? "–"
    }

    /// To the millisecond, as `0.069s`.
    static func seconds(_ elapsed: Duration) -> String {
        (elapsed / .seconds(1)).formatted(.number.precision(.fractionLength(3))) + "s"
    }
}
