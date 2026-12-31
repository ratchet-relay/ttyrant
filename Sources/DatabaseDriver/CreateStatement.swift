extension SQLDialect {
    /// What can quote a name before a body starts. A double quote always can
    /// there: MySQL writes names so for what was made in its ANSI mode.
    private var headerQuotes: [QuotePair] {
        identifierQuotes.contains { $0.open == "\"" } ? identifierQuotes : identifierQuotes + [QuotePair("\"", "\"")]
    }

    /// What a `CREATE` statement of one of these kinds, in upper case, says it
    /// makes: which kind, and where each part of the name is, the schema it
    /// may be written with first.
    private func created(
        by statement: String, kinds: Set<String>
    ) -> (kind: String, names: [(range: Range<String.Index>, isQuoted: Bool)])? {
        var place = statement.startIndex
        let end = statement.endIndex
        func isWord(_ character: Character) -> Bool { character.isLetter || character.isNumber || character == "_" || character == "$" || nameMarks.contains(character) }
        /// Steps over a comment that starts here.
        func skipComment() -> Bool {
            let rest = statement[place...]
            if lineCommentStarts.contains(where: rest.hasPrefix) {
                place = rest.firstIndex(where: \.isNewline) ?? end
                return true
            }
            guard rest.hasPrefix("/*") else { return false }
            var depth = 0
            repeat {
                if statement[place...].hasPrefix("*/") {
                    depth -= 1
                    place = statement.index(place, offsetBy: 2)
                } else if statement[place...].hasPrefix("/*"), depth == 0 || blockCommentsNest {
                    depth += 1
                    place = statement.index(place, offsetBy: 2)
                } else {
                    place = statement.index(after: place)
                }
            } while depth > 0 && place < end
            return true
        }
        func skipSpace() {
            while place < end {
                if statement[place].isWhitespace { place = statement.index(after: place) } else if !skipComment() { return }
            }
        }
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
            guard let quote = headerQuotes.first(where: { $0.open == statement[place] }) else {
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

        // The kind, which comes before anything a body could say.
        var kind: String?
        while place < end {
            if skipComment() { continue }
            guard isWord(statement[place]) else {
                // What `CREATE DEFINER = ...` names is quoted, and is no word here.
                if let quote = headerQuotes.first(where: { $0.open == statement[place] }) {
                    place = statement.index(after: place)
                    while place < end, statement[place] != quote.close { place = statement.index(after: place) }
                }
                if place < end { place = statement.index(after: place) }
                continue
            }
            let word = word()
            if kinds.contains(word) {
                kind = word
                break
            }
        }
        guard let kind else { return nil }
        skipSpace()
        let afterKind = place
        if word() == "IF" {
            skipSpace()
            guard word() == "NOT" else { return nil }
            skipSpace()
            guard word() == "EXISTS" else { return nil }
            skipSpace()
        } else {
            place = afterKind
        }
        guard let first = name() else { return nil }
        var names = [first]
        while true {
            // There can be space around the dot.
            skipSpace()
            guard place < end, statement[place] == "." else { break }
            place = statement.index(after: place)
            skipSpace()
            guard let next = name() else { return nil }
            names.append(next)
        }
        return (kind, names)
    }

    /// A name as the database will have it, from how it is written.
    public func plainName(_ written: String, isQuoted: Bool) -> String {
        guard isQuoted, let quote = headerQuotes.first(where: { $0.open == written.first }) else {
            return foldsBareNames ? written.lowercased() : written
        }
        let close = String(quote.close)
        return String(written.dropFirst().dropLast()).replacingOccurrences(of: close + close, with: close)
    }

    /// Where a `CREATE` statement of one of these kinds, in upper case, has the name of what it makes, and the name's parts as the
    /// database has them; nil where it says none.
    package func nameCreated(by statement: String, kinds: Set<String>) -> (parts: [String], range: Range<String.Index>)? {
        guard let names = created(by: statement, kinds: kinds)?.names, let first = names.first, let last = names.last else { return nil }
        return (
            names.map { plainName(String(statement[$0.range]), isQuoted: $0.isQuoted) },
            first.range.lowerBound..<last.range.upperBound)
    }

    /// The function or procedure a `CREATE` statement makes, its schema only
    /// where it is written; nil where it says none.
    public func routineCreated(by statement: String) -> CatalogObject? {
        guard let (kind, names) = created(by: statement, kinds: ["FUNCTION", "PROCEDURE", "PROC"]), let last = names.last else { return nil }
        let plain = names.dropLast().last.map { plainName(String(statement[$0.range]), isQuoted: $0.isQuoted) }
        return CatalogObject(
            kind: kind == "FUNCTION" ? .function : .procedure, schema: plain,
            name: plainName(String(statement[last.range]), isQuoted: last.isQuoted))
    }

    /// The statement with another name for its function or procedure, and no
    /// schema; nil where it says none yet.
    public func routineStatement(_ statement: String, named name: String) -> String? {
        guard let names = created(by: statement, kinds: ["FUNCTION", "PROCEDURE", "PROC"])?.names, let first = names.first,
            let last = names.last
        else { return nil }
        return statement.replacingCharacters(in: first.range.lowerBound..<last.range.upperBound, with: identifier(name))
    }

    /// The name a `CREATE TRIGGER` statement gives its trigger, as the
    /// database will have it; nil where it says none yet.
    public func triggerName(in statement: String) -> String? {
        guard let (range, isQuoted) = created(by: statement, kinds: ["TRIGGER"])?.names.last else { return nil }
        return plainName(String(statement[range]), isQuoted: isQuoted)
    }

    /// The function a `CREATE TRIGGER` statement has its trigger run, its
    /// schema only where it is written; nil where it says none yet.
    public func functionRun(byTrigger statement: String) -> CatalogObject? {
        // Past `EXECUTE`: a table can have `function` for a name.
        guard let start = created(by: statement, kinds: ["EXECUTE"])?.names.first?.range.lowerBound,
            var function = routineCreated(by: String(statement[start...]))
        else { return nil }
        // `EXECUTE PROCEDURE`, the older way to write it, runs a function too.
        function.kind = .function
        return function
    }

    /// A `CREATE TRIGGER` statement with another name for its trigger. One
    /// that says no name yet is left as it is.
    public func triggerStatement(_ statement: String, named name: String) -> String {
        guard let (range, _) = created(by: statement, kinds: ["TRIGGER"])?.names.last else { return statement }
        return statement.replacingCharacters(in: range, with: identifier(name))
    }
}
