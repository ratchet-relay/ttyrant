/// Where an error points, moved between a statement and the script it is sent
/// in. All of these count code points from 1, as `DatabaseError.position`.
extension TableScript {
    /// The statement that a position in `sql` is in, and where in it. One
    /// right after its end is where something was missing: so is one in what
    /// ends it, and one at the end of all that is sent.
    public func statement(at position: Int) -> (index: Int, position: Int)? {
        var start = opening.map { ($0 + ";\n").unicodeScalars.count } ?? 0
        for (index, statement) in statements.enumerated() {
            let count = statement.unicodeScalars.count
            let next = start + count + ";\n".unicodeScalars.count
            let isLast = index == statements.count - 1 && opening == nil
            if position > start, position <= (isLast ? next + 1 : next) { return (index, min(position - start, count + 1)) }
            start = next
        }
        return nil
    }

    /// Where in `sql` a position in one of its statements is.
    public func position(_ position: Int, inStatement index: Int) -> Int {
        let before = (opening.map { [$0] } ?? []) + statements[..<index]
        return before.reduce(position) { $0 + $1.unicodeScalars.count + ";\n".unicodeScalars.count }
    }
}

extension DatabaseError {
    /// The error of a statement that was sent in place of `statement` and
    /// differs from it in one place, pointing into `statement`.
    package func moved(from sent: String, to statement: String) -> DatabaseError {
        guard let position else { return self }
        let (old, new) = (Array(sent.unicodeScalars), Array(statement.unicodeScalars))
        let most = min(old.count, new.count)
        var (start, end) = (0, 0)
        while start < most, old[start] == new[start] { start += 1 }
        while end < most - start, old[old.count - 1 - end] == new[new.count - 1 - end] { end += 1 }
        var error = self
        if position > old.count - end {
            error.position = position + new.count - old.count
        } else if position > start {
            error.position = start + 1
        }
        return error
    }
}
