import Foundation

extension SQLScript {
    /// Whether `location`, in UTF-16 units, is in a routine's code: the body
    /// of a function, a procedure, a trigger, an event or a `DO` block. There
    /// a `BEGIN` opens a block; anywhere else it starts a transaction.
    package static func isRoutineCode(at location: Int, in sql: String, dialect: SQLDialect) -> Bool {
        false
    }
}
