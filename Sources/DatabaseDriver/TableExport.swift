import Foundation

/// What goes around the INSERT statements of an export, so that the rows
/// come back as they were whatever the session that loads them is set to.
public struct InsertSession: Equatable, Sendable {
    /// Run on the connection that reads the rows, before it does.
    public var reading: [String]
    /// Written before the first statement of the file and after the last
    /// INSERT, each ended with a semicolon; empty when nothing is needed.
    public var opening: String
    public var closing: String
    /// The most rows the server takes in one INSERT; nil for no such limit.
    public var maxRows: Int?

    public init(reading: [String] = [], opening: String = "", closing: String = "", maxRows: Int? = nil) {
        self.maxRows = maxRows
        self.reading = reading
        self.opening = opening
        self.closing = closing
    }
}

/// A table's DDL in two, for its rows to go between: what would change the
/// rows, or refuse them for the order they come in, is made after them.
public struct TableScriptAroundRows: Equatable, Sendable {
    public var before: String
    public var after: String
    /// The table the INSERT statements put the rows in, where `after` has them go on to the one they are for.
    public var rowsTable: String?
    /// What is before each later INSERT of rows, for a client that goes on after an error.
    public var insertGuard = ""
    /// Columns the rows are written without, as others have their values too.
    public var omitted: Set<String>
    /// What has to be written after the table's name to read its rows.
    public var hint: String

    public init(before: String, after: String = "", omitted: Set<String> = [], hint: String = "") {
        self.before = before
        self.after = after
        self.omitted = omitted
        self.hint = hint
    }
}

extension DatabaseDriver {
    public func insertSession(copyingTable: Bool) -> InsertSession { InsertSession() }
    public func givingIdentities(to table: String, columns: [String]) -> (before: String, after: String)? { nil }
    public func literal(_ value: String?, type: String) -> String { Self.standardLiteral(value) }
    public func wholeValue(of column: String, type: String) -> String { column }
    public func writtenValue(of column: String, type: String) -> String? { nil }

    /// A string as standard SQL has it.
    public static func standardLiteral(_ value: String?) -> String {
        value.map { "'" + $0.escaping(["'": "''"]) + "'" } ?? "NULL"
    }
}

extension DatabaseConnection {
    public func ddlAroundRows(of table: CatalogObject) async throws -> TableScriptAroundRows {
        TableScriptAroundRows(before: try await ddl(for: table))
    }
    public func scriptAroundRows(of table: CatalogObject, into target: String) async throws -> TableScriptAroundRows {
        TableScriptAroundRows(before: "")
    }
    public func counters(of table: CatalogObject) async throws -> String { "" }
}

/// Whether a number as a database prints it can stand in SQL without quotes:
/// not `NaN` or `Infinity`, nor `-0`, which would lose its sign.
public func isPlainNumber(_ text: String) -> Bool {
    !text.isEmpty && !text.hasPrefix("-0")
        && text.utf8.allSatisfy { (0x30...0x39).contains($0) || "+-.eE".utf8.contains($0) }
}

extension String {
    /// Each of these ASCII characters replaced, byte by byte: a quote with an
    /// accent combined onto it is one `Character`, and not equal to a quote.
    public func escaping(_ replacements: [Unicode.Scalar: String]) -> String {
        let table = Dictionary(uniqueKeysWithValues: replacements.map { (UInt8(ascii: $0.key), Array($0.value.utf8)) })
        guard utf8.contains(where: { table[$0] != nil }) else { return self }
        var out: [UInt8] = []
        out.reserveCapacity(utf8.count + 16)
        for byte in utf8 {
            if let replacement = table[byte] { out += replacement } else { out.append(byte) }
        }
        return String(decoding: out, as: UTF8.self)
    }
}
