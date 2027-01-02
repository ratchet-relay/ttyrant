/// What ends a statement in a file for the `mysql` client to load. `SQLScript.pieces` reads it back.
enum MySQLDelimiter {
    /// The statement with what ends it. One the client would end too early, at a semicolon of its own, or too late,
    /// as a comment hides what ends it, gets another delimiter on a line of its own. Always `;;`, as `mysqldump` has
    /// it: code has none outside of strings and comments, where the client does not look.
    static func ended(_ statement: String) -> String {
        guard statement.contains(where: { ";#".contains($0) }) || statement.contains("--") else { return statement + ";\n" }
        return "DELIMITER ;;\n\(statement)\n;;\nDELIMITER ;\n"
    }
}
