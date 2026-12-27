import Foundation

extension SQLScript {
    /// Whether `location`, in UTF-16 units, is in a routine's code: the body
    /// of a function, a procedure, a trigger, an event or a `DO` block. There
    /// a `BEGIN` opens a block; anywhere else it starts a transaction.
    ///
    /// Only the text before the place counts, so the answer is the same at
    /// the start and at the end of a `BEGIN`.
    package static func isRoutineCode(at location: Int, in sql: String, dialect: SQLDialect) -> Bool {
        let units = Array(sql.utf16)
        let before = Array(units[..<min(max(location, 0), units.count)])
        // Code in a dollar-quoted string, which is a string to `statements`.
        if SQLTokenizer.endsInBody(before, dialect: dialect) { return true }
        // Code without quotes: the statement a word written here would be in
        // makes a routine. After the first semicolon in such a routine's
        // code, all the rest of the text is that statement.
        let withWord = String(decoding: before, as: UTF16.self) + " x"
        return statements(in: withWord, dialect: dialect).last.map { makesRoutine($0.words) } ?? false
    }
}
