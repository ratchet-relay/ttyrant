import AppKit
import DatabaseDriver
import Observation
import SwiftUI

/// Exporting a query's rows to a file, in steps: the query, its limits,
/// where the file goes, a last look, then the export itself. The query
/// runs again on a connection of its own, its rows fetched 500 at a time.
@MainActor
@Observable
final class ExportWizardModel {
    enum Step: Int, CaseIterable {
        case query, limits, destination, confirm, progress

        var title: String {
            switch self {
            case .query: "Query"
            case .limits: "Limits"
            case .destination: "File"
            case .confirm: "Confirm"
            case .progress: "Export"
            }
        }
    }

    enum Outcome: Equatable {
        case finished(URL)
        case stopped
        case failed(String)
    }

    static let batchSize = 500
    private static let formatKey = "ResultExportFormat"
    private static let folderKey = "ResultExportFolder"

    let query: ExportQuery
    /// What the query runs on, in a line.
    let source: String
    private let connect: () async throws -> any DatabaseConnection

    var step = Step.query
    var keepsLimit = true
    var limitText = ""
    var format: ResultExport {
        didSet { UserDefaults.standard.set(format.rawValue, forKey: Self.formatKey) }
    }
    var fileName: String
    var folder: URL {
        didSet { UserDefaults.standard.set(folder.path, forKey: Self.folderKey) }
    }

    private(set) var rowsWritten = 0
    private(set) var isRunning = false
    private(set) var outcome: Outcome?
    private(set) var elapsed: Duration = .zero
    private var task: Task<Void, Never>?
    private var writer: ExportWriter?

    var onClose: (() -> Void)?

    init(query: ExportQuery, source: String, name: String, connect: @escaping () async throws -> any DatabaseConnection) {
        self.query = query
        self.source = source
        self.connect = connect
        format = ResultExport(rawValue: UserDefaults.standard.string(forKey: Self.formatKey) ?? "") ?? .csv
        let saved = UserDefaults.standard.string(forKey: Self.folderKey).map { URL(fileURLWithPath: $0, isDirectory: true) }
        folder = saved.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
            ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        let unsafe = CharacterSet(charactersIn: "/:\\")
        fileName = name.components(separatedBy: unsafe).joined(separator: "-").trimmingCharacters(in: .whitespaces)
        if fileName.isEmpty { fileName = "Results" }
    }

    // MARK: What will run

    var hasLimitClause: Bool { query.limitClause != nil }
    /// The query's own LIMIT and OFFSET stay.
    var usesQueryLimit: Bool { hasLimitClause && keepsLimit }
    var sql: String { usesQueryLimit ? query.sql : query.withoutLimit }

    /// The row limit typed in: nil for blank, which means every row.
    var limit: Int? {
        guard !usesQueryLimit else { return nil }
        return Int(limitText.trimmingCharacters(in: .whitespaces))
    }

    var limitIsValid: Bool {
        let text = limitText.trimmingCharacters(in: .whitespaces)
        return usesQueryLimit || text.isEmpty || (Int(text).map { $0 > 0 } ?? false)
    }

    var destination: URL {
        let name = fileName.trimmingCharacters(in: .whitespaces)
        let bare = (name as NSString).pathExtension.lowercased() == format.fileExtension ? (name as NSString).deletingPathExtension : name
        return folder.appendingPathComponent(bare).appendingPathExtension(format.fileExtension)
    }

    var replacesFile: Bool { FileManager.default.fileExists(atPath: destination.path) }

    var limitSummary: String {
        if usesQueryLimit, let clause = query.limitClause { return "As the query says: \(clause)" }
        let without = hasLimitClause ? "The query's \(query.limitClause!) removed; " : ""
        let rows = limit.map { "at most \($0.formatted()) rows" } ?? "every row"
        return without.isEmpty ? rows.prefix(1).uppercased() + rows.dropFirst() : without + rows
    }

    // MARK: Moving between steps

    var canGoNext: Bool {
        switch step {
        case .query: !query.hasSeveralStatements && !query.sql.isEmpty
        case .limits: limitIsValid
        case .destination: !fileName.trimmingCharacters(in: .whitespaces).isEmpty
        case .confirm: true
        case .progress: false
        }
    }

    var canGoBack: Bool { step != .query && !isRunning }
    var canClose: Bool { !isRunning }

    func next() {
        guard canGoNext, let following = Step(rawValue: step.rawValue + 1) else { return }
        step = following
        if step == .progress { start() }
    }

    func previous() {
        guard canGoBack, let before = Step(rawValue: step.rawValue - 1) else { return }
        step = before
        outcome = nil
    }

    func close() {
        guard canClose else { return }
        onClose?()
    }

    /// The save panel, to pick the folder and the name together.
    func chooseFile(for window: NSWindow?) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [format.contentType]
        panel.directoryURL = folder
        panel.nameFieldStringValue = destination.lastPathComponent
        panel.canCreateDirectories = true
        let picked: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            folder = url.deletingLastPathComponent()
            fileName = url.deletingPathExtension().lastPathComponent
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: picked) } else { picked(panel.runModal()) }
    }

    // MARK: The export

    private func start() {
        rowsWritten = 0
        outcome = nil
        elapsed = .zero
        isRunning = true
        let sql = sql, limit = limit, format = format, destination = destination
        task = Task { [weak self] in
            let clock = ContinuousClock()
            let began = clock.now
            var connection: (any DatabaseConnection)?
            let outcome: Outcome
            do {
                guard let self else { return }
                writer = try ExportWriter(format: format, to: destination)
                let opened = try await self.connect()
                connection = opened
                try await opened.fetch(sql, batchSize: Self.batchSize, limit: limit) { [weak self] columns, rows in
                    try await MainActor.run {
                        guard let self, let writer = self.writer else { throw CancellationError() }
                        try writer.write(columns: columns, rows: rows)
                        self.rowsWritten = writer.rowsWritten
                        self.elapsed = clock.now - began
                    }
                    return true
                }
                try Task.checkCancellation()
                try writer?.finish()
                outcome = .finished(destination)
            } catch is CancellationError {
                outcome = .stopped
            } catch let error as DatabaseError where error.kind == .canceled {
                outcome = .stopped
            } catch let error as DatabaseError {
                outcome = .failed(error.message)
            } catch {
                outcome = .failed(error.localizedDescription)
            }
            await connection?.close()
            guard let self else { return }
            if outcome != .finished(destination) { writer?.discard() }
            writer = nil
            elapsed = clock.now - began
            self.outcome = outcome
            isRunning = false
            task = nil
        }
    }

    func stop() {
        task?.cancel()
    }

    func showInFinder() {
        guard case .finished(let url) = outcome else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}

struct ExportWizard: View {
    @Bindable var model: ExportWizardModel

    @MainActor
    static func window(_ model: ExportWizardModel) -> NSWindow {
        let window = NSWindow(contentViewController: NSHostingController(rootView: ExportWizard(model: model)))
        window.styleMask = [.titled]
        return window
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            Divider()
            Group {
                switch model.step {
                case .query: queryStep
                case .limits: limitsStep
                case .destination: destinationStep
                case .confirm: confirmStep
                case .progress: progressStep
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            Divider()
            buttons
        }
        .padding(20)
        .frame(width: 600, height: 440)
    }

    private var header: some View {
        HStack(spacing: 6) {
            Text("Export Results").font(.headline)
            Spacer()
            ForEach(ExportWizardModel.Step.allCases, id: \.self) { step in
                Text("\(step.rawValue + 1). \(step.title)")
                    .font(.caption)
                    .foregroundStyle(step == model.step ? .primary : .secondary)
                    .fontWeight(step == model.step ? .semibold : .regular)
            }
        }
    }

    private var queryStep: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("The export runs this query again, on a connection of its own, and writes every row it returns.")
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                Text(model.query.sql)
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            .background(Color(nsColor: .textBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(nsColor: .separatorColor)))
            Text("On \(model.source).").font(.caption).foregroundStyle(.secondary)
            if model.query.hasSeveralStatements {
                Label("This holds more than one statement, and an export runs one query. Select that query in the editor, run it, and export again.",
                      systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var limitsStep: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let clause = model.query.limitClause {
                Text("The query ends in **\(clause)**.")
                Picker("", selection: $model.keepsLimit) {
                    Text("Keep it: export only those rows").tag(true)
                    Text("Remove it, and export:").tag(false)
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
            } else {
                Text("The query has no LIMIT or OFFSET.")
            }
            HStack {
                Text("Row limit")
                TextField("All rows", text: $model.limitText)
                    .frame(width: 140)
                    .disabled(model.usesQueryLimit)
                Text("Leave blank for every row.").foregroundStyle(.secondary)
            }
            .padding(.leading, model.hasLimitClause ? 20 : 0)
            if !model.limitIsValid {
                Text("The limit is a whole number above zero.").foregroundStyle(.red)
            }
        }
    }

    private var destinationStep: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 12) {
            GridRow {
                Text("Format").gridColumnAlignment(.trailing)
                Picker("", selection: $model.format) {
                    ForEach(ResultExport.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 240)
                .gridCellAnchor(.leading)
            }
            GridRow {
                Text("Name")
                HStack(spacing: 4) {
                    TextField("", text: $model.fileName)
                    Text(".\(model.format.fileExtension)").foregroundStyle(.secondary)
                }
            }
            GridRow {
                Text("Folder")
                HStack {
                    Text(model.folder.path(percentEncoded: false))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button("Choose…") { model.chooseFile(for: NSApp.keyWindow) }
                }
            }
            if model.format == .excel {
                GridRow {
                    Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                    Text("A sheet holds at most \(ResultExport.excelRowLimit.formatted()) rows; past that the export stops.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var confirmStep: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 10) {
            GridRow {
                Text("Query").gridColumnAlignment(.trailing).foregroundStyle(.secondary)
                Text(model.sql).font(.system(.body, design: .monospaced)).lineLimit(4).truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            GridRow {
                Text("On").foregroundStyle(.secondary)
                Text(model.source)
            }
            GridRow {
                Text("Rows").foregroundStyle(.secondary)
                Text(model.limitSummary)
            }
            GridRow {
                Text("Format").foregroundStyle(.secondary)
                Text(model.format.title)
            }
            GridRow {
                Text("File").foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.destination.path(percentEncoded: false)).textSelection(.enabled)
                    if model.replacesFile {
                        Label("A file of that name is there now; the export replaces it.", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                }
            }
            GridRow {
                Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                Text("The query runs in a read-only transaction on a new connection, so it does not see this tab's temporary tables or SET values.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var progressStep: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let limit = model.limit, model.isRunning || model.outcome == nil {
                ProgressView(value: Double(min(model.rowsWritten, limit)), total: Double(limit))
            } else if model.isRunning {
                ProgressView().progressViewStyle(.linear)
            } else {
                ProgressView(value: 1).tint(model.outcome == .finished(model.destination) ? .accentColor : .secondary)
            }
            Text("\(model.rowsWritten.formatted()) rows written · \(time(model.elapsed))")
                .monospacedDigit()
            switch model.outcome {
            case .finished(let url):
                Label("Exported to \(url.path(percentEncoded: false))", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .textSelection(.enabled)
            case .stopped:
                Label("Stopped. Nothing was written.", systemImage: "stop.circle.fill").foregroundStyle(.secondary)
            case .failed(let message):
                Label(message, systemImage: "xmark.octagon.fill")
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            case nil:
                Text("Fetching \(ExportWizardModel.batchSize) rows at a time…").foregroundStyle(.secondary)
            }
        }
    }

    private var buttons: some View {
        HStack {
            Button("Close") { model.close() }
                .keyboardShortcut(.cancelAction)
                .disabled(!model.canClose)
            Spacer()
            Button("Previous") { model.previous() }
                .disabled(!model.canGoBack)
            switch model.step {
            case .progress:
                if model.isRunning {
                    Button("Stop") { model.stop() }
                } else if case .finished = model.outcome {
                    Button("Show in Finder") { model.showInFinder() }
                        .keyboardShortcut(.defaultAction)
                }
            case .confirm:
                Button("Start Export") { model.next() }
                    .keyboardShortcut(.defaultAction)
            default:
                Button("Next") { model.next() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.canGoNext)
            }
        }
    }

    private func time(_ duration: Duration) -> String {
        let seconds = Int(duration.components.seconds)
        return seconds < 60 ? "\(seconds) s" : "\(seconds / 60) min \(seconds % 60) s"
    }
}
