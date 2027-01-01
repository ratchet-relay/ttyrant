import DatabaseDriver
import Foundation
import UniformTypeIdentifiers

/// The kinds of file an export writes.
enum ResultExport: String, CaseIterable {
    case csv
    case json
    case excel
    case sql

    var title: String {
        switch self {
        case .csv: "CSV"
        case .json: "JSON"
        case .excel: "Excel"
        case .sql: "SQL INSERT"
        }
    }

    var fileExtension: String {
        switch self {
        case .csv: "csv"
        case .json: "json"
        case .excel: "xlsx"
        case .sql: "sql"
        }
    }

    var contentType: UTType {
        switch self {
        case .csv: .commaSeparatedText
        case .json: .json
        case .excel: UTType(filenameExtension: "xlsx") ?? .data
        case .sql: UTType(filenameExtension: "sql") ?? .plainText
        }
    }

    /// The most rows a sheet holds, under its header row.
    static let excelRowLimit = 1_048_575

    // MARK: Values

    /// One CSV line, RFC 4180: fields quoted when they hold a comma, a
    /// quote or a line break; NULL is an empty field; CRLF after it.
    static func csvLine(_ fields: [String?]) -> String {
        fields.map { value -> String in
            guard let value else { return "" }
            guard value.contains(where: { $0 == "," || $0 == "\"" || $0.isNewline }) else { return value }
            return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }.joined(separator: ",") + "\r\n"
    }

    /// Keys for JSON objects: the column names, a repeated one with `_2`, `_3` after it.
    static func jsonKeys(_ columns: [QueryResult.Column]) -> [String] {
        var seen: [String: Int] = [:]
        return columns.map { column in
            seen[column.name, default: 0] += 1
            let count = seen[column.name]!
            return jsonString(count == 1 ? column.name : "\(column.name)_\(count)")
        }
    }

    /// One row as a JSON object, keys in column order. Numbers, booleans
    /// and JSON documents keep their kind; NULL is null; the rest are strings.
    static func jsonObject(_ row: [String?], keys: [String], columns: [QueryResult.Column]) -> String {
        let fields = row.indices.filter { keys.indices.contains($0) }.map { index in
            "    " + keys[index] + ": " + jsonValue(row[index], type: columns[index].typeName)
        }
        return fields.isEmpty ? "  {}" : "  {\n" + fields.joined(separator: ",\n") + "\n  }"
    }

    private static func jsonValue(_ value: String?, type: String) -> String {
        guard let value else { return "null" }
        switch CatalogIcon.valueKind(type) {
        case .number where isNumber(value): return value
        case .boolean: return boolean(value, type).map { $0 ? "true" : "false" } ?? jsonString(value)
        case .document where !type.lowercased().contains("xml") && isJSON(value): return value
        default: return jsonString(value)
        }
    }

    /// One sheet row, header cells in bold. Numbers and booleans are cells
    /// of their kind, the rest text, cut at the 32,767 characters a cell holds.
    static func xlsxRow(_ row: [String?], columns: [QueryResult.Column], isHeader: Bool = false) -> String {
        var out = "<row>"
        for (index, value) in row.enumerated() {
            guard let value else {
                out += "<c/>"
                continue
            }
            let type = isHeader || !columns.indices.contains(index) ? "" : columns[index].typeName
            switch CatalogIcon.valueKind(type) {
            case .number where isNumber(value):
                out += "<c><v>\(value)</v></c>"
            case .boolean where boolean(value, type) != nil:
                out += "<c t=\"b\"><v>\(boolean(value, type)! ? 1 : 0)</v></c>"
            default:
                let text = xmlText(String(value.prefix(32_767)))
                out += "<c t=\"inlineStr\"\(isHeader ? " s=\"1\"" : "")><is><t xml:space=\"preserve\">\(text)</t></is></c>"
            }
        }
        return out + "</row>"
    }

    static func isNumber(_ text: String) -> Bool {
        text.range(of: #"^-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?$"#, options: .regularExpression) != nil
    }

    private static func boolean(_ text: String, _ type: String) -> Bool? {
        switch text.lowercased() {
        // As SQL Server has them.
        case "1" where type.lowercased() == "bit": true
        case "0" where type.lowercased() == "bit": false
        case "t", "true": true
        case "f", "false": false
        default: nil
        }
    }

    private static func isJSON(_ text: String) -> Bool {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8), options: .fragmentsAllowed)) != nil
    }

    static func jsonString(_ text: String) -> String {
        let data = (try? JSONEncoder().encode(text)) ?? Data("\"\"".utf8)
        return String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\\/", with: "/")
    }

    /// Text for XML: markup escaped, and characters XML cannot hold left out.
    static func xmlText(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.utf8.count)
        for scalar in text.unicodeScalars {
            switch scalar {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "\t", "\n", "\r": out.unicodeScalars.append(scalar)
            default:
                if scalar.value < 0x20 || scalar.value == 0xFFFE || scalar.value == 0xFFFF { continue }
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }
}

/// How rows are written as INSERT statements.
struct InsertStyle {
    /// The table's name as SQL, quoted and qualified as need be.
    var table: String
    /// The most rows one statement adds.
    var rowsPerStatement = 100
    /// Whether an identity column that refuses values has to take these.
    var overridesIdentity = false
    var driver: any DatabaseDriver
    /// The table's columns that take no value, in lower case; nil when they are not known.
    var refused: Set<String>?
    /// The columns whose values the server has written as SQL already.
    var written: Set<String> = []
    /// The table that gets the rows first, when a script around them has them go on from there.
    var rowsTable: String?
    /// What is before each INSERT after the first.
    var insertGuard = ""

    /// Whether an INSERT gives this one a value. The result knows only of the table it came from, which can be another.
    func writes(_ column: QueryResult.Column) -> Bool {
        refused.map { !$0.contains(column.name.lowercased()) } ?? !column.refusesValues
    }

    /// Where a statement ends whatever its rows: servers refuse one too long.
    static let sizeLimit = 1 << 20
    /// Where a batch ends, for a database that runs a file in those: with all of a large
    /// export in one, SQL Server runs out of memory and loads nothing.
    static let batchRows = 1000

    /// What ends one, on a line of its own; nil for a database without them.
    var batchEnd: String? { driver.dialect.batchSeparator.map { $0.uppercased() + "\n" } }

    func head(_ columns: [QueryResult.Column]) -> String {
        let names = columns.filter(writes).map { driver.dialect.identifier($0.name) }.joined(separator: ", ")
        return "INSERT INTO \(rowsTable ?? table) (\(names))\(overridesIdentity ? " OVERRIDING SYSTEM VALUE" : "") VALUES\n"
    }

    func values(_ row: [String?], columns: [QueryResult.Column]) -> String {
        "(" + zip(row, columns).filter { writes($1) }.map { value, column in
            written.contains(column.name) ? value ?? "NULL" : driver.literal(value, type: column.typeName)
        }.joined(separator: ", ") + ")"
    }
}

/// Writes an export to a file as its rows arrive. The rows go to a hidden
/// file beside the one asked for, which takes its place only once all are
/// written, so a stopped or failed export leaves nothing behind.
final class ExportWriter {
    let format: ResultExport
    let destination: URL
    private(set) var rowsWritten = 0
    private let partial: URL
    private var handle: FileHandle?
    private var columns: [QueryResult.Column]?
    private var keys: [String] = []
    private var crc = CRC32()
    private var size: UInt64 = 0
    /// Needed for `.sql`, and known by the time the first rows come.
    var inserts: InsertStyle?
    /// The rows and the size of the INSERT being written; no rows when none is open.
    private var statement = (rows: 0, size: 0)
    /// The same for the batch, up to the end of the last INSERT.
    private var batch = (rows: 0, size: 0)
    /// What goes after the last INSERT when they give identities.
    private var afterInserts: String?
    private var hasText = false

    init(format: ResultExport, to destination: URL, inserts: InsertStyle? = nil) throws {
        self.format = format
        self.inserts = inserts
        self.destination = destination
        partial = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString.prefix(8)).partial")
        guard FileManager.default.createFile(atPath: partial.path, contents: nil) else {
            throw CocoaError(.fileWriteNoPermission, userInfo: [NSFilePathErrorKey: destination.path])
        }
        handle = try FileHandle(forWritingTo: partial)
    }

    deinit { discard() }

    /// Writes SQL of its own between the rows' statements, for `.sql`.
    func write(script: String) throws {
        guard !script.isEmpty else { return }
        try endInserts()
        try append((hasText ? "\n" : "") + script)
        hasText = true
    }

    private func endInserts() throws {
        guard statement.rows > 0 else { return }
        statement = (0, 0)
        try append(";\n" + (afterInserts.map { "\n" + $0 + "\n" } ?? ""))
        afterInserts = nil
    }

    private func insert(_ row: [String?], columns: [QueryResult.Column], style: InsertStyle) -> String {
        let values = style.values(row, columns: columns)
        var text = ""
        if statement.rows > 0 {
            let isFull = statement.rows >= style.rowsPerStatement
                || statement.size + values.utf8.count > InsertStyle.sizeLimit
            text = isFull ? ";\n" : ",\n"
            if isFull {
                batch = (batch.rows + statement.rows, batch.size + statement.size)
                statement = (0, 0)
                if let end = style.batchEnd, batch.rows >= InsertStyle.batchRows || batch.size >= InsertStyle.sizeLimit {
                    text += end
                    batch = (0, 0)
                }
                text += style.insertGuard
            }
        }
        let identities = rowsWritten == 0 && style.rowsTable == nil ? columns.filter { $0.isIdentity && style.writes($0) }.map(\.name) : []
        if !identities.isEmpty, let around = style.driver.givingIdentities(to: style.table, columns: identities) {
            text += (hasText ? "\n" : "") + around.before + "\n"
            hasText = true
            afterInserts = around.after
        }
        if statement.rows == 0 { text += (hasText ? "\n" : "") + style.head(columns) }
        hasText = true
        statement.rows += 1
        statement.size += values.utf8.count
        return text + values
    }

    /// Writes rows, and the header before the first of them.
    func write(columns: [QueryResult.Column], rows: [[String?]]) throws {
        var text = ""
        if self.columns == nil {
            self.columns = columns
            keys = ResultExport.jsonKeys(columns)
            switch format {
            case .csv: text = ResultExport.csvLine(columns.map(\.name))
            case .json: text = "["
            case .excel: text = XLSX.sheetStart + ResultExport.xlsxRow(columns.map(\.name), columns: columns, isHeader: true)
            case .sql:
                guard let inserts else { throw ExportFailure(message: "There is no table to write INSERT statements for.") }
                let columns = columns.filter(inserts.writes)
                guard !columns.isEmpty else { throw ExportFailure(message: "The query has no column an INSERT can give a value.") }
                var seen: Set<String> = []
                if let twice = columns.first(where: { !seen.insert($0.name.lowercased()).inserted }) {
                    throw ExportFailure(
                        message: "More than one column is named “\(twice.name)”, and an INSERT names each once. Give them names of their own in the query.")
                }
            }
        }
        if format == .excel, rowsWritten + rows.count > ResultExport.excelRowLimit {
            throw ExportFailure(
                message: "An Excel sheet holds at most \(ResultExport.excelRowLimit.formatted()) rows. Set a row limit, or export as CSV.")
        }
        for row in rows {
            switch format {
            case .csv: text += ResultExport.csvLine(row)
            case .json: text += (rowsWritten == 0 ? "\n" : ",\n") + ResultExport.jsonObject(row, keys: keys, columns: columns)
            case .excel: text += ResultExport.xlsxRow(row, columns: columns)
            case .sql: if let inserts { text += insert(row, columns: columns, style: inserts) }
            }
            rowsWritten += 1
        }
        try append(text)
    }

    /// Ends the file and puts it where it was asked for, replacing what was there.
    func finish() throws {
        if columns == nil, format != .sql { try write(columns: [], rows: []) }
        switch format {
        case .csv: break
        case .sql: try endInserts()
        case .json: try append(rowsWritten == 0 ? "]\n" : "\n]\n")
        case .excel: try append(XLSX.sheetEnd)
        }
        try handle?.close()
        handle = nil
        if format == .excel {
            let package = partial.appendingPathExtension("zip")
            try XLSX.package(sheet: partial, crc: crc.value, size: size, to: package)
            try FileManager.default.removeItem(at: partial)
            try FileManager.default.moveItem(at: package, to: partial)
        }
        if FileManager.default.fileExists(atPath: destination.path) {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: partial)
        } else {
            try FileManager.default.moveItem(at: partial, to: destination)
        }
    }

    /// Leaves nothing behind: for a stopped or failed export.
    func discard() {
        try? handle?.close()
        handle = nil
        try? FileManager.default.removeItem(at: partial)
        try? FileManager.default.removeItem(at: partial.appendingPathExtension("zip"))
    }

    private func append(_ text: String) throws {
        guard let handle, !text.isEmpty else { return }
        let data = Data(text.utf8)
        if format == .excel {
            crc.update(data)
            size += UInt64(data.count)
        }
        try handle.write(contentsOf: data)
    }
}

struct ExportFailure: LocalizedError {
    var message: String
    var errorDescription: String? { message }
}

/// The least an .xlsx file needs: one sheet, a bold style for its header,
/// in a zip whose entries are stored, not compressed.
enum XLSX {
    static let sheetStart = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">\
        <sheetViews><sheetView workbookViewId="0"><pane ySplit="1" topLeftCell="A2" activePane="bottomLeft" state="frozen"/>\
        </sheetView></sheetViews><sheetData>
        """
    static let sheetEnd = "</sheetData></worksheet>"

    private static let parts: [(String, String)] = [
        ("[Content_Types].xml", """
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">\
            <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>\
            <Default Extension="xml" ContentType="application/xml"/>\
            <Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>\
            <Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>\
            <Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>\
            </Types>
            """),
        ("_rels/.rels", """
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">\
            <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>\
            </Relationships>
            """),
        ("xl/workbook.xml", """
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" \
            xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">\
            <sheets><sheet name="Results" sheetId="1" r:id="rId1"/></sheets></workbook>
            """),
        ("xl/_rels/workbook.xml.rels", """
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">\
            <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>\
            <Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>\
            </Relationships>
            """),
        ("xl/styles.xml", """
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">\
            <fonts count="2"><font><sz val="11"/><name val="Calibri"/></font><font><b/><sz val="11"/><name val="Calibri"/></font></fonts>\
            <fills count="2"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill></fills>\
            <borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders>\
            <cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>\
            <cellXfs count="2"><xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/>\
            <xf numFmtId="0" fontId="1" fillId="0" borderId="0" xfId="0" applyFont="1"/></cellXfs>\
            <cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles>\
            </styleSheet>
            """),
    ]

    /// Zips the parts and the sheet, whose CRC and size were counted as it was written.
    static func package(sheet: URL, crc sheetCRC: UInt32, size sheetSize: UInt64, to url: URL) throws {
        guard sheetSize < UInt64(UInt32.max) else {
            throw ExportFailure(message: "The sheet is over 4 GB, more than this Excel writer can pack. Export as CSV.")
        }
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw CocoaError(.fileWriteNoPermission, userInfo: [NSFilePathErrorKey: url.path])
        }
        let out = try FileHandle(forWritingTo: url)
        defer { try? out.close() }
        var central = Data()
        var offset: UInt32 = 0
        var count: UInt16 = 0

        func entry(_ name: String, crc: UInt32, size: UInt32, body: () throws -> Void) throws {
            let nameData = Data(name.utf8)
            var local = Data()
            local.append(le32: 0x0403_4B50)
            local.append(entryFields(crc: crc, size: size, nameLength: nameData.count))
            local.append(le16: 0)  // extra field length
            local.append(nameData)
            try out.write(contentsOf: local)
            try body()

            central.append(le32: 0x0201_4B50)
            central.append(le16: 20)  // made by
            central.append(entryFields(crc: crc, size: size, nameLength: nameData.count))
            central.append(le16: 0)  // extra
            central.append(le16: 0)  // comment
            central.append(le16: 0)  // disk
            central.append(le16: 0)  // internal attributes
            central.append(le32: 0)  // external attributes
            central.append(le32: offset)
            central.append(nameData)
            offset += UInt32(local.count) + size
            count += 1
        }

        for (name, text) in parts {
            let data = Data(text.utf8)
            var crc = CRC32()
            crc.update(data)
            try entry(name, crc: crc.value, size: UInt32(data.count)) { try out.write(contentsOf: data) }
        }
        try entry("xl/worksheets/sheet1.xml", crc: sheetCRC, size: UInt32(sheetSize)) {
            let input = try FileHandle(forReadingFrom: sheet)
            defer { try? input.close() }
            while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty { try out.write(contentsOf: chunk) }
        }
        guard UInt64(offset) + UInt64(central.count) < UInt64(UInt32.max) else {
            throw ExportFailure(message: "The workbook is over 4 GB, more than this Excel writer can pack. Export as CSV.")
        }
        var end = Data()
        end.append(le32: 0x0605_4B50)
        end.append(le16: 0)
        end.append(le16: 0)
        end.append(le16: count)
        end.append(le16: count)
        end.append(le32: UInt32(central.count))
        end.append(le32: offset)
        end.append(le16: 0)
        try out.write(contentsOf: central + end)
    }

    /// From "version needed" to the name's length: the same in the local and central headers.
    private static func entryFields(crc: UInt32, size: UInt32, nameLength: Int) -> Data {
        var data = Data()
        data.append(le16: 20)  // version needed
        data.append(le16: 0x0800)  // names in UTF-8
        data.append(le16: 0)  // stored
        data.append(le16: 0)  // time
        data.append(le16: 0x21)  // 1980-01-01
        data.append(le32: crc)
        data.append(le32: size)
        data.append(le32: size)
        data.append(le16: UInt16(nameLength))
        return data
    }
}

/// The zip checksum, fed in pieces.
struct CRC32 {
    private static let table: [UInt32] = (0..<256).map { index in
        var value = UInt32(index)
        for _ in 0..<8 { value = value & 1 == 1 ? 0xEDB8_8320 ^ (value >> 1) : value >> 1 }
        return value
    }
    private var state: UInt32 = 0xFFFF_FFFF

    var value: UInt32 { state ^ 0xFFFF_FFFF }

    mutating func update(_ data: Data) {
        var state = self.state
        data.withUnsafeBytes { bytes in
            for byte in bytes { state = Self.table[Int((state ^ UInt32(byte)) & 0xFF)] ^ (state >> 8) }
        }
        self.state = state
    }
}

extension Data {
    fileprivate mutating func append(le16 value: UInt16) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }

    fileprivate mutating func append(le32 value: UInt32) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}

extension QueryText {
    /// JSON laid out two spaces to a level, keys left in their order. Text
    /// that is not JSON comes back as it was.
    static func prettyJSON(_ text: String) -> String {
        guard (try? JSONSerialization.jsonObject(with: Data(text.utf8), options: .fragmentsAllowed)) != nil else {
            return text
        }
        var out = ""
        var depth = 0
        var inString = false
        var escaped = false
        var pendingOpen = false
        func newline() { out += "\n" + String(repeating: "  ", count: depth) }
        for character in text {
            if inString {
                out.append(character)
                if escaped { escaped = false } else if character == "\\" { escaped = true } else if character == "\"" { inString = false }
                continue
            }
            if character.isWhitespace { continue }
            if pendingOpen {
                pendingOpen = false
                if character == "}" || character == "]" {
                    depth -= 1
                    out.append(character)
                    continue
                }
                newline()
            }
            switch character {
            case "{", "[":
                out.append(character)
                depth += 1
                pendingOpen = true
            case "}", "]":
                depth -= 1
                newline()
                out.append(character)
            case ",":
                out.append(character)
                newline()
            case ":":
                out += ": "
            case "\"":
                inString = true
                out.append(character)
            default:
                out.append(character)
            }
        }
        return out
    }
}
