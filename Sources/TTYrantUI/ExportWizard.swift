import AppKit
import DatabaseDriver
import Observation
import SwiftUI

/// Exporting a query's rows to a file, in steps: the query, its limits,
/// where the file goes, a last look, then the export itself. The query
/// runs again on a connection of its own, its rows fetched 500 at a time.
/// A table with its structure has no query to look at or limit.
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

    /// A table exported from the Connections panel.
    struct Table {
        var object: CatalogObject
        /// Whether the statements that make it are written too.
        var includesStructure = false
    }

    static let batchSize = 500
    static let rowsPerStatementRange = 1...10_000
    private static let formatKey = "ResultExportFormat"
    private static let folderKey = "ResultExportFolder"
    private static let rowsPerStatementKey = "ResultExportRowsPerStatement"

    let query: ExportQuery
    /// What the query runs on, in a line.
    let source: String
    let title: String
    let driver: any DatabaseDriver
    /// Nil for the rows of a query or a view.
    let table: Table?
    let steps: [Step]
    private let connect: () async throws -> any DatabaseConnection

    var step: Step
    var keepsLimit = true
    var limitText = ""
    var format: ResultExport {
        didSet { UserDefaults.standard.set(format.rawValue, forKey: Self.formatKey) }
    }
    /// The table the INSERT statements name, as SQL.
    var insertTable: String
    var rowsPerStatementText: String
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
    /// What the file ends in, once the rows are written.
    private var afterRows = ""

    var onClose: (() -> Void)?

    init(
        query: ExportQuery, source: String, name: String, title: String = "Export Results", driver: any DatabaseDriver,
        table: Table? = nil, insertTable: String, connect: @escaping () async throws -> any DatabaseConnection
    ) {
        self.query = query
        self.source = source
        self.title = title
        self.driver = driver
        self.table = table
        self.insertTable = insertTable
        self.connect = connect
        let includesStructure = table?.includesStructure ?? false
        steps = includesStructure ? [.destination, .confirm, .progress] : Step.allCases
        step = steps[0]
        format = includesStructure
            ? .sql : ResultExport(rawValue: UserDefaults.standard.string(forKey: Self.formatKey) ?? "") ?? .csv
        let rows = UserDefaults.standard.integer(forKey: Self.rowsPerStatementKey)
        maxRows = driver.insertSession(copyingTable: table != nil).maxRows ?? Self.rowsPerStatementRange.upperBound
        rowsPerStatementText = String(rows == 0 ? 100 : min(Self.clamped(rows), maxRows))
        let saved = UserDefaults.standard.string(forKey: Self.folderKey).map { URL(fileURLWithPath: $0, isDirectory: true) }
        folder = saved.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
            ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        fileName = name
    }

    // MARK: What will run

    var includesStructure: Bool { table?.includesStructure ?? false }

    private static func clamped(_ rows: Int) -> Int {
        min(max(rows, rowsPerStatementRange.lowerBound), rowsPerStatementRange.upperBound)
    }

    /// The most this database takes in one statement.
    private let maxRows: Int

    /// What was typed, brought into the range; 100 for what is no number.
    var rowsPerStatement: Int { min(Self.clamped(Int(rowsPerStatementText.trimmingCharacters(in: .whitespaces)) ?? 100), maxRows) }

    func settleRowsPerStatement() {
        rowsPerStatementText = String(rowsPerStatement)
        // At this database's own limit, what was chosen for the others stays.
        guard rowsPerStatement < maxRows || UserDefaults.standard.integer(forKey: Self.rowsPerStatementKey) < maxRows else { return }
        UserDefaults.standard.set(rowsPerStatement, forKey: Self.rowsPerStatementKey)
    }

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
        case .destination:
            !fileName.trimmingCharacters(in: .whitespaces).isEmpty
                && (format != .sql || !insertTable.trimmingCharacters(in: .whitespaces).isEmpty)
        case .confirm: true
        case .progress: false
        }
    }

    var canGoBack: Bool { step != steps[0] && !isRunning }
    var canClose: Bool { !isRunning }

    func next() {
        guard canGoNext, let index = steps.firstIndex(of: step), index + 1 < steps.count else { return }
        if step == .destination, format == .sql { settleRowsPerStatement() }
        step = steps[index + 1]
        if step == .progress { start() }
    }

    func previous() {
        guard canGoBack, let index = steps.firstIndex(of: step), index > 0 else { return }
        step = steps[index - 1]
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
                let sql = format == .sql ? try await self.beginScript(on: opened) ?? sql : sql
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
                if format == .sql { try await self.endScript(on: opened) }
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

    /// Writes what comes before the INSERT statements and sets up what
    /// writes those. Returns the query for a table's rows: every column that
    /// can be given a value, by name, as `*` leaves out hidden ones.
    private func beginScript(on connection: any DatabaseConnection) async throws -> String? {
        let session = driver.insertSession(copyingTable: table != nil)
        for statement in session.reading { _ = try await connection.run(statement, rowLimit: 1) }
        var style = InsertStyle(
            table: insertTable.trimmingCharacters(in: .whitespacesAndNewlines), rowsPerStatement: rowsPerStatement,
            driver: driver)
        var rows: String?
        var around = TableScriptAroundRows(before: "")
        if let table {
            around = try await table.includesStructure
                ? connection.ddlAroundRows(of: table.object) : connection.scriptAroundRows(of: table.object, into: style.table)
            (style.insertGuard, style.rowsTable) = (around.insertGuard, around.rowsTable)
            let name = QueryText.qualified(table.object.name, schema: table.object.schema, in: driver.dialect)
            let refused = try await connection.columnsRefusingValues(in: name) ?? []
            let columns = try await connection.describe(table.object).columns.filter {
                if case .expression? = $0.generation { false } else { !refused.contains($0.name) && !around.omitted.contains($0.name) }
            }
            guard !columns.isEmpty else {
                throw ExportFailure(message: "“\(table.object.name)” has no column an INSERT can give a value.")
            }
            style.overridesIdentity = columns.contains { $0.generation == .identity(always: true) }
            let selected = columns.map { column in
                let name = driver.dialect.identifier(column.name)
                if let value = driver.writtenValue(of: name, type: column.type) {
                    style.written.insert(column.name)
                    return "\(value) AS \(name)"
                }
                let value = driver.wholeValue(of: name, type: column.type)
                return value == name ? name : "\(value) AS \(name)"
            }
            rows = "SELECT \(selected.joined(separator: ", ")) FROM \(name)\(around.hint)"
        }
        // A table's own query, above, has left them out already.
        if table == nil { style.refused = try await connection.columnsRefusingValues(in: style.table).map { Set($0.map { $0.lowercased() }) } }
        writer?.inserts = style
        try writer?.write(script: session.opening)
        try writer?.write(script: around.before)
        afterRows = around.after
        return rows
    }

    private func endScript(on connection: any DatabaseConnection) async throws {
        try writer?.write(script: driver.insertSession(copyingTable: table != nil).closing)
        try writer?.write(script: afterRows)
        guard let table, table.includesStructure else { return }
        try writer?.write(script: try await connection.counters(of: table.object))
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
    @Environment(\.fillAccent) private var accent

    @MainActor
    static func window(_ model: ExportWizardModel) -> NSWindow {
        let window = NSWindow(contentViewController: NSHostingController(rootView: ExportWizard(model: model).themedDialog()))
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
            Text(model.title).font(.headline).lineLimit(1).truncationMode(.middle)
            Spacer()
            ForEach(Array(model.steps.enumerated()), id: \.element) { index, step in
                Text("\(index + 1). \(step.title)")
                    .fixedSize()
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
                CodeText(sql: model.query.sql, dialect: model.driver.dialect)
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            .background(Color.part(.card))
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(nsColor: .separatorColor)))
            Text("On \(model.source).").font(.caption).foregroundStyle(.secondary)
            if model.query.hasSeveralStatements {
                Label("This holds more than one statement, and an export runs one query. Select that query in the editor, run it, and export again.",
                      icon: .warning)
                    .foregroundStyle(Color.part(.warning))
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
                .accentFill()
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
                Text("The limit is a whole number above zero.").foregroundStyle(Color.part(.failure))
            }
        }
    }

    private var destinationStep: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 12) {
            if !model.includesStructure {
                GridRow {
                    Text("Format")
                    Picker("", selection: $model.format) {
                        ForEach(ResultExport.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .accentFill()
                    .labelsHidden()
                    .frame(width: 340)
                    .gridCellAnchor(.leading)
                }
            }
            GridRow {
                Text("Name").gridColumnAlignment(.trailing)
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
            if model.format == .sql {
                if !model.includesStructure {
                    GridRow {
                        Text("Insert into")
                        TextField("Table", text: $model.insertTable)
                            .font(.system(.body, design: .monospaced))
                            .autocorrectionDisabled()
                    }
                }
                GridRow {
                    Text("Rows per statement")
                    HStack {
                        TextField("100", text: $model.rowsPerStatementText)
                            .frame(width: 80)
                            .onSubmit { model.settleRowsPerStatement() }
                        Text("1 to 10,000. Fewer where the rows are large.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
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
                Text(model.includesStructure ? "Table" : "Query").gridColumnAlignment(.trailing).foregroundStyle(.secondary)
                CodeText(sql: model.includesStructure ? model.insertTable : model.sql, dialect: model.driver.dialect)
                    .font(.system(.body, design: .monospaced)).lineLimit(4).truncationMode(.tail)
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
                Text(formatSummary)
            }
            GridRow {
                Text("File").foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.destination.path(percentEncoded: false)).textSelection(.enabled)
                    if model.replacesFile {
                        Label("A file of that name is there now; the export replaces it.", icon: .warning)
                            .foregroundStyle(Color.part(.warning))
                    }
                }
            }
            GridRow {
                Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                Text(note)
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var formatSummary: String {
        guard model.format == .sql else { return model.format.title }
        let rows = model.rowsPerStatement
        let inserts = "INSERT statements of \(rows == 1 ? "one row" : "up to \(rows.formatted()) rows")"
        return model.includesStructure ? "The table's DDL, and \(inserts)" : inserts
    }

    private var note: String {
        if model.table == nil, model.title == "Export Results" {
            return "The query runs in a read-only transaction on a new connection, so it does not see this tab's temporary tables or SET values."
        }
        let reading = "The rows are read in a read-only transaction on a new connection."
        guard model.table != nil, model.format == .sql else { return reading }
        return reading + " Computed columns are left out of the INSERT statements: the database fills them in."
    }

    private var progressStep: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let limit = model.limit, model.isRunning || model.outcome == nil {
                ProgressView(value: Double(min(model.rowsWritten, limit)), total: Double(limit)).accentFill()
            } else if model.isRunning {
                ProgressView().progressViewStyle(.linear).accentFill()
            } else {
                ProgressView(value: 1).tint(model.outcome == .finished(model.destination) ? accent : .secondary)
            }
            Text("\(model.rowsWritten.formatted()) rows written · \(time(model.elapsed))")
                .monospacedDigit()
            switch model.outcome {
            case .finished(let url):
                Label("Exported to \(url.path(percentEncoded: false))", icon: .checkmarkCircleFilled)
                    .foregroundStyle(Color.part(.success))
                    .textSelection(.enabled)
            case .stopped:
                Label("Stopped. Nothing was written.", icon: .stop).foregroundStyle(.secondary)
            case .failed(let message):
                Label(message, icon: .error)
                    .foregroundStyle(Color.part(.failure))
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
                        .accentButton()
                        .keyboardShortcut(.defaultAction)
                }
            case .confirm:
                Button("Start Export") { model.next() }
                    .accentButton()
                    .keyboardShortcut(.defaultAction)
            default:
                Button("Next") { model.next() }
                    .accentButton()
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
