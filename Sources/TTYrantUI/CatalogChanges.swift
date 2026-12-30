import DatabaseDriver
import Foundation

/// What of a server's tree may no longer be so after some SQL has run.
struct CatalogChanges: Equatable {
    /// The databases to read again. One the SQL names is in lower case unless
    /// it was quoted, so compare without regard to case.
    var databases: Set<String> = []
    /// A database was made, renamed or dropped.
    var listOfDatabases = false

    var isEmpty: Bool { databases.isEmpty && !listOfDatabases }

    mutating func merge(_ other: CatalogChanges) {
        databases.formUnion(other.databases)
        listOfDatabases = listOfDatabases || other.listOfDatabases
    }

    init() {}

    /// Reads them off the SQL's `CREATE`, `ALTER`, `DROP` and `RENAME`
    /// statements. `database` is where the session was before it ran.
    ///
    /// Where a server's databases have no schemas, a name before a dot can be
    /// another database, and `USE` moves the session. Every such name in the
    /// statement counts, a table's or an alias's too: whoever reads the
    /// databases again skips what is not one. What a function or a procedure
    /// does when it is called cannot be seen here.
    init(sql: String, database: String?, driver: any DatabaseDriver) {
        let dialect = driver.dialect
        var current = database
        for statement in QueryText.statements(in: sql, dialect: dialect) {
            // Where no semicolon is needed, a statement can start at any word. To read the list once too often does no harm.
            if dialect.batchSeparator != nil, zip(statement.words, statement.words.dropFirst()).contains(where: { word, next in
                ["create", "alter", "drop", "restore"].contains(word) && next == "database"
            }) { listOfDatabases = true }
            switch statement.words.first {
            case "use" where !driver.hasSchemas:
                current = QueryText.usedDatabase(statement.sql, dialect: dialect) ?? current
            case "create", "alter", "drop", "rename":
                let object = statement.words.dropFirst().first
                if object == "database" || (object == "schema" && !driver.hasSchemas) {
                    listOfDatabases = true
                    continue
                }
                if let current { databases.insert(current) }
                if !driver.hasSchemas {
                    databases.formUnion(QueryText.qualifiers(in: statement.sql, dialect: dialect))
                }
            default:
                break
            }
        }
    }
}

extension QueryText {
    /// The statements in some SQL, split at the semicolons that are not in a
    /// string, a comment or a quoted name, each with its bare words in lower
    /// case, and as it was written, comments and all. The code of a routine written without quotes is split as well.
    static func statements(in sql: String, dialect: SQLDialect) -> [(sql: String, words: [String], source: String)] {
        let units = Array(sql.utf16)
        var bare = units
        var plain = units
        for token in SQLTokenizer.tokens(in: sql, dialect: dialect)
        where [.string, .comment, .quotedIdentifier].contains(token.kind) {
            for index in token.range.location..<min(NSMaxRange(token.range), units.count) {
                bare[index] = 0x20
                if token.kind == .comment { plain[index] = 0x20 }
            }
        }
        var found: [(sql: String, words: [String], source: String)] = []
        var start = 0
        for end in bare.indices.filter({ bare[$0] == 0x3B }) + [bare.count] {
            let words = String(decoding: bare[start..<end], as: UTF16.self).lowercased()
                .split { !($0 == "_" || $0.isLetter || $0.isNumber) }.map(String.init)
            if !words.isEmpty {
                let text = String(decoding: plain[start..<end], as: UTF16.self)
                let source = String(decoding: units[start..<end], as: UTF16.self)
                found.append(
                    (text.trimmingCharacters(in: .whitespacesAndNewlines), words, source.trimmingCharacters(in: .whitespacesAndNewlines)))
            }
            start = end + 1
        }
        return found
    }

    /// The database a `USE` statement moves to, in lower case unless quoted.
    static func usedDatabase(_ statement: String, dialect: SQLDialect) -> String? {
        let name = statement.dropFirst("use".count).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = name.first else { return nil }
        guard let quote = dialect.identifierQuotes.first(where: { $0.open == first }) else { return name.lowercased() }
        return name.dropFirst().dropLast()
            .replacingOccurrences(of: String(quote.close) + String(quote.close), with: String(quote.close))
    }
}
