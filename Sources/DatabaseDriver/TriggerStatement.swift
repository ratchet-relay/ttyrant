extension SQLDialect {
    /// Where a `CREATE TRIGGER` statement says the trigger's name, without
    /// the schema it may be written with, and whether it is quoted there.
    private func triggerName(of statement: String) -> (range: Range<String.Index>, isQuoted: Bool)? {
        var place = statement.startIndex
        let end = statement.endIndex
        func isWord(_ character: Character) -> Bool { character.isLetter || character.isNumber || character == "_" || character == "$" }
        func skipSpace() { while place < end, statement[place].isWhitespace { place = statement.index(after: place) } }
        /// The word that starts here, in upper case, once stepped over.
        func word() -> String {
            let start = place
            while place < end, isWord(statement[place]) { place = statement.index(after: place) }
            return statement[start..<place].uppercased()
        }
        /// A name, quoted or not.
        func name() -> (range: Range<String.Index>, isQuoted: Bool)? {
            let start = place
            guard place < end else { return nil }
            guard let quote = identifierQuotes.first(where: { $0.open == statement[place] }) else {
                return word().isEmpty ? nil : (start..<place, false)
            }
            place = statement.index(after: place)
            while place < end {
                let next = statement.index(after: place)
                if statement[place] == quote.close {
                    // Written twice, it is one of the name's own.
                    guard next < end, statement[next] == quote.close else {
                        place = next
                        return (start..<place, true)
                    }
                    place = statement.index(after: next)
                } else {
                    place = next
                }
            }
            return nil
        }

        // The word TRIGGER, which comes before anything a body could say.
        while place < end {
            guard isWord(statement[place]) else {
                // What `CREATE DEFINER = ...` names is quoted, and is no word here.
                if let quote = identifierQuotes.first(where: { $0.open == statement[place] }) {
                    place = statement.index(after: place)
                    while place < end, statement[place] != quote.close { place = statement.index(after: place) }
                }
                if place < end { place = statement.index(after: place) }
                continue
            }
            if word() == "TRIGGER" { break }
        }
        skipSpace()
        let afterTrigger = place
        if word() == "IF" {
            skipSpace()
            guard word() == "NOT" else { return nil }
            skipSpace()
            guard word() == "EXISTS" else { return nil }
            skipSpace()
        } else {
            place = afterTrigger
        }
        guard var found = name() else { return nil }
        while place < end, statement[place] == "." {
            place = statement.index(after: place)
            guard let next = name() else { return nil }
            found = next
        }
        return found
    }

    /// The name a `CREATE TRIGGER` statement gives its trigger, as the
    /// database will have it; nil where it says none yet.
    public func triggerName(in statement: String) -> String? {
        guard let (range, isQuoted) = triggerName(of: statement) else { return nil }
        let written = String(statement[range])
        guard isQuoted, let quote = identifierQuotes.first(where: { $0.open == written.first }) else {
            return foldsBareNames ? written.lowercased() : written
        }
        let close = String(quote.close)
        return String(written.dropFirst().dropLast()).replacingOccurrences(of: close + close, with: close)
    }

    /// A `CREATE TRIGGER` statement with another name for its trigger. One
    /// that says no name yet is left as it is.
    public func triggerStatement(_ statement: String, named name: String) -> String {
        guard let (range, _) = triggerName(of: statement) else { return statement }
        return statement.replacingCharacters(in: range, with: identifier(name))
    }
}
