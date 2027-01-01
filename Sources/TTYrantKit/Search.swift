import Foundation

/// What the user typed in the search panel.
public struct SearchQuery: Equatable, Sendable {
    /// How Find is to take the text: the find bar's checkboxes.
    public struct Options: Equatable, Sendable {
        public var isCaseSensitive: Bool
        public var isRegex: Bool
        /// Only where a space, ASCII punctuation or nothing is on each side.
        public var isWholeWord: Bool

        public init(isCaseSensitive: Bool = false, isRegex: Bool = false, isWholeWord: Bool = false) {
            self.isCaseSensitive = isCaseSensitive
            self.isRegex = isRegex
            self.isWholeWord = isWholeWord
        }
    }

    public let text: String
    /// Its words in lower case: a result holds every one of them.
    public let words: [String]
    /// The pull request it names by URL, in lower case.
    public let pullRequestURL: String?
    /// The pull request it names by number alone, as `166` or `PR 166`.
    public let pullRequestNumber: Int?
    /// What it may name a ticket by, in lower case: its key, or its URL
    /// without the scheme.
    let ticketName: String
    /// The ticket it names by number alone, as `49` or `issue 49`.
    let ticketNumber: Int?
    private let options: Options
    /// What to look for with options; nil without any, or for a pattern
    /// that is not valid, which is found nowhere.
    private let pattern: NSRegularExpression?

    /// `pullURLs` finds the URLs of pull requests in a text.
    public init(_ text: String, pullURLs: (String) -> [String] = { _ in [] }) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        self.text = trimmed
        let lowered = trimmed.lowercased()
        // Often copied without its scheme.
        let url = pullURLs(lowered).first ?? pullURLs("https://" + lowered).first
        pullRequestURL = url
        pullRequestNumber = lowered.wholeMatch(of: /(?:(?:pr|pull|pull request)\s*)?#?([0-9]+)/).flatMap { Int($0.output.1) }
        ticketName = Self.withoutScheme(lowered)
        ticketNumber = lowered.wholeMatch(of: /(?:(?:issue|ticket)\s*)?#?([0-9]+)/).flatMap { Int($0.output.1) }
        // What follows the number in a URL, such as `/files`, is not searched for.
        words = url.map { [$0] } ?? lowered.split(whereSeparator: \.isWhitespace).map(String.init)
        options = Options()
        pattern = nil
    }

    /// What Find looks for in one text: the words as typed, as one.
    public init(phrase: String, options: Options = Options()) {
        text = phrase
        words = phrase.isEmpty ? [] : [phrase.lowercased()]
        pullRequestURL = nil
        pullRequestNumber = nil
        ticketName = ""
        ticketNumber = nil
        self.options = options
        pattern = options == Options() ? nil : try? NSRegularExpression(
            pattern: options.isRegex ? phrase : NSRegularExpression.escapedPattern(for: phrase),
            options: options.isCaseSensitive ? [.anchorsMatchLines] : [.anchorsMatchLines, .caseInsensitive])
    }

    public var isEmpty: Bool { words.isEmpty }

    private static func withoutScheme(_ url: String) -> String {
        url.replacing(/^https?:\/\/(www\.)?/, with: "")
    }

    /// Whether it names a ticket: by its key, its URL, which can go on after
    /// the ticket's own, or the number at the end of its key.
    func names(_ ticket: AgentTicket) -> Bool {
        let key = ticket.key.lowercased()
        if ticketName == key { return true }
        if let ticketNumber, let digits = key.firstMatch(of: /[0-9]+$/), Int(digits.output) == ticketNumber { return true }
        let url = Self.withoutScheme(ticket.url.lowercased())
        guard !url.isEmpty, ticketName.hasPrefix(url) else { return false }
        return ticketName.dropFirst(url.count).first.map { "/?#".contains($0) } ?? true
    }

    /// Whether a text holds every word. Looks no longer than until a time:
    /// a regular expression can take forever.
    public func isIn(_ text: String, until end: Date = Date(timeIntervalSinceNow: 0.2)) -> Bool {
        if options != Options() { return !optionRanges(in: text, until: end, first: true).isEmpty }
        return !isEmpty && words.allSatisfy { range(of: $0, in: text) != nil }
    }

    /// Where a text holds a word, whatever the case. A URL is not found in
    /// the URL of a pull request whose number only begins the same.
    func range(of word: String, in text: String) -> Range<String.Index>? {
        if options != Options() {
            return optionRanges(in: text, until: Date(timeIntervalSinceNow: 0.2), first: true).first
        }
        var start = text.startIndex
        while let found = text.range(of: word, options: .caseInsensitive, range: start..<text.endIndex) {
            guard pullRequestURL != nil, found.upperBound < text.endIndex, text[found.upperBound].isNumber else { return found }
            start = found.upperBound
        }
        return nil
    }

    /// How well names answer the query: nil unless each word is in one of
    /// them. The first is the title, which says how close the match is.
    public func score(names: [String]) -> SearchScore? {
        guard !isEmpty, words.allSatisfy({ word in names.contains { range(of: word, in: $0) != nil } }) else { return nil }
        let title = (names.first ?? "").lowercased()
        let whole = text.lowercased()
        let closeness =
            title == whole ? 3 : title.hasPrefix(whole) ? 2 : words.allSatisfy { title.contains($0) } ? 1 : 0
        return SearchScore(.name, closeness: closeness)
    }

    /// Where a line of a terminal answers the query, in characters: nil
    /// unless it holds every word. The words as they were typed if they are
    /// there, else the first of them.
    public func match(line: String) -> Range<Int>? {
        guard !isEmpty else { return nil }
        var first: Range<String.Index>?
        for word in words {
            guard let found = range(of: word, in: line) else { return nil }
            first = first ?? found
        }
        let whole = words.count > 1 ? range(of: text, in: line) : nil
        guard let found = whole ?? first else { return nil }
        let start = line.distance(from: line.startIndex, to: found.lowerBound)
        return start..<start + line.distance(from: found.lowerBound, to: found.upperBound)
    }

    /// Every place a text holds one of the words, to mark them.
    public func ranges(in text: String) -> [Range<String.Index>] {
        if options != Options() { return optionRanges(in: text, until: Date(timeIntervalSinceNow: 0.2)) }
        return words.flatMap { word in
            var found: [Range<String.Index>] = []
            var start = text.startIndex
            while let next = text.range(of: word, options: .caseInsensitive, range: start..<text.endIndex) {
                found.append(next)
                start = next.upperBound
            }
            return found
        }
    }

    /// Where a text has what is looked for with options, as a terminal's
    /// find bar takes them.
    private func optionRanges(in text: String, until end: Date, first: Bool = false) -> [Range<String.Index>] {
        guard let pattern, Date() < end else { return [] }
        var found: [Range<String.Index>] = []
        // Called with no match now and then, to be able to stop a long one.
        pattern.enumerateMatches(in: text, options: .reportProgress, range: NSRange(text.startIndex..., in: text)) { match, _, stop in
            guard let match else {
                if Date() >= end { stop.pointee = true }
                return
            }
            guard match.range.length > 0, let range = Range(match.range, in: text),
                !options.isWholeWord || Self.isWholeWord(range, in: text)
            else { return }
            found.append(range)
            if first { stop.pointee = true }
        }
        return found
    }

    /// The terminal's rule: nothing, a space or ASCII punctuation on each side.
    private static func isWholeWord(_ range: Range<String.Index>, in text: String) -> Bool {
        let scalars = text.unicodeScalars
        func isEdge(_ scalar: Unicode.Scalar) -> Bool {
            scalar.properties.isWhitespace || " ~!@#$%^&*()+`-=[]{}|\\;:\"',./<>?".unicodeScalars.contains(scalar)
        }
        return (range.lowerBound == scalars.startIndex || isEdge(scalars[scalars.index(before: range.lowerBound)]))
            && (range.upperBound == scalars.endIndex || isEdge(scalars[range.upperBound]))
    }

    /// Which of some texts to go to: the first with every word, else the
    /// first with one of them.
    public func best(of texts: [String]) -> Int? {
        guard !isEmpty else { return nil }
        return texts.firstIndex { text in words.allSatisfy { range(of: $0, in: text) != nil } }
            ?? texts.firstIndex { text in words.contains { range(of: $0, in: text) != nil } }
    }

    /// What to show of a line for a match in it, begun shortly before it.
    public static func excerpt(of line: String, around match: Range<Int>) -> String {
        let from = match.lowerBound > 60 ? match.lowerBound - 30 : 0
        let text = line.dropFirst(from).prefix(200).trimmingCharacters(in: .whitespaces)
        return from == 0 ? text : "…" + text
    }

    /// How well something in a database answers the query: nil unless its own
    /// name holds a word, as `places`, what it is in from the inside out,
    /// would find all there is in them. A query with a dot is matched
    /// against the name with the innermost before it, as SQL writes it.
    public func score(object name: String, in places: [String]) -> SearchScore? {
        let title = text.contains(".") ? (places.prefix(1) + [name]).joined(separator: ".") : name
        guard words.contains(where: { range(of: $0, in: title) != nil }) else { return nil }
        return score(names: [title] + places)
    }
}

/// How well a result answers a query. The kind of match counts first.
public struct SearchScore: Comparable, Sendable {
    public enum Rank: Int, Comparable, Sendable {
        /// Found in a terminal's output.
        case output
        /// Found in prompts, messages or changed files.
        case text
        /// Found in a name or a title.
        case name
        /// The very pull request or ticket asked for.
        case pullRequest

        public static func < (a: Rank, b: Rank) -> Bool { a.rawValue < b.rawValue }
    }

    public var rank: Rank
    public var closeness: Int

    public init(_ rank: Rank, closeness: Int = 0) {
        self.rank = rank
        self.closeness = closeness
    }

    public static func < (a: SearchScore, b: SearchScore) -> Bool {
        (a.rank, a.closeness) < (b.rank, b.closeness)
    }
}

/// A Claude session as the search sees it, running in a pane or past.
public struct SessionRecord: Equatable, Sendable {
    public struct Pull: Equatable, Sendable {
        public var url: String
        public var title: String?
        /// Whether the session opened it, or only worked on its branch; nil
        /// when that is not known.
        public var opened: Bool?
        /// Whether it is only that of the branch the session is on, which it
        /// has not been seen to change.
        var isBranchOnly = false
        /// Whether a running session is at work on it now: not only one from
        /// before a `/clear`.
        var isCurrent = false

        public init(url: String, title: String?, opened: Bool? = nil) {
            self.url = url
            self.title = title
            self.opened = opened
        }

        public var number: Int? { PullRequest.number(of: url) }
        /// The repository's name, from the URL's `owner/name/pull/number`.
        var repository: String? {
            let parts = url.split(separator: "/")
            return parts.count >= 4 ? String(parts[parts.count - 3]) : nil
        }
        private var name: String { "PR \(number.map(String.init) ?? url)" }
        /// What a query is matched against: not the words the app adds.
        var searched: String { [name, title].compactMap { $0 }.joined(separator: " · ") }
        /// What the session has to do with it, its repository and its title.
        public var line: String {
            let role = switch opened {
            case true?: "Opened \(name)"
            case false?: isBranchOnly ? "On the branch of \(name)" : "Worked on \(name)"
            case nil: name
            }
            return role + (repository.map { " in \($0)" } ?? "") + (title.map { " · \($0)" } ?? "")
        }
        /// The session that opened it comes first, one that only is on its branch last.
        var closeness: Int {
            (isBranchOnly ? 0 : opened.map { $0 ? 3 : 1 } ?? 2) + (isCurrent ? SessionRecord.currentCloseness : 0)
        }
    }

    /// Something said or done in the session.
    public enum Text: Equatable, Sendable {
        case prompt(String)
        case message(String)
        case file(String)

        var value: String {
            switch self {
            case .prompt(let value), .message(let value), .file(let value): value
            }
        }
    }

    public struct Match: Equatable, Sendable {
        public var score: SearchScore
        /// What matched, when it is not the title.
        public var detail: String?
        /// The turn it was asked, said or changed in (`Agent.Turn.id`).
        public var turn: Int?

        public init(score: SearchScore, detail: String? = nil, turn: Int? = nil) {
            self.score = score
            self.detail = detail
            self.turn = turn
        }
    }

    /// Added to the closeness of what a running session is at work on: it
    /// comes before every past one, also the one that opened the pull
    /// request. The work went on in it, as after a `/clear`.
    private static let currentCloseness = 4

    public var title: String
    /// The turn whose prompt the title is, for a session with no name of its own.
    private var titleTurn: Int?
    /// The turn each pull request was opened in, by URL, where that is known.
    private var pullTurns: [String: Int] = [:]
    public var branches: [String]
    /// The folder it works in.
    public var directory: String?
    public var pulls: [Pull]
    /// Those it works on and those only mentioned in it.
    public var tickets: [AgentTicket] = []
    /// Those a running session works on now, as `Pull.isCurrent`.
    private var currentTickets: Set<AgentTicket.ID> = []
    /// The newest first.
    public private(set) var texts: [Text]
    /// The turn each of `texts` is from.
    private var textTurns: [Int]

    public init(title: String, branches: [String] = [], directory: String? = nil, pulls: [Pull] = [], turns: [Agent.Turn] = []) {
        self.title = title
        self.branches = branches
        self.directory = directory
        self.pulls = pulls
        var texts: [Text] = []
        var textTurns: [Int] = []
        var files = Set<String>()
        for turn in turns.reversed() {
            if !turn.prompt.isEmpty { texts.append(.prompt(turn.prompt)) }
            if let message = turn.message, !message.isEmpty { texts.append(.message(message)) }
            for file in turn.parts.flatMap({ $0.files ?? [] }) where files.insert(file.path).inserted {
                texts.append(.file(file.path))
            }
            textTurns += Array(repeating: turn.id, count: texts.count - textTurns.count)
            for url in turn.openedPullRequests ?? [] { pullTurns[url] = turn.id }
        }
        self.texts = texts
        self.textTurns = textTurns
    }

    /// The names besides the title: what is searched, and what is shown for it.
    private var otherNames: [(searched: String, shown: String, turn: Int?)] {
        let folder = directory.map { ($0 as NSString).lastPathComponent }
        return pulls.map { ($0.searched, $0.line, pullTurns[$0.url]) }
            + tickets.map { ("\($0.key) · \($0.title)", Self.line($0), nil) }
            + (branches + [folder].compactMap { $0 }).map { ($0, $0, nil) }
    }

    /// What the session has to do with a ticket, and its title.
    private static func line(_ ticket: AgentTicket) -> String {
        "\(ticket.isLinked ? "Works on" : "Mentions") \(ticket.key) · \(ticket.title)"
    }

    /// Whether the session opened a pull request: nil when it did not, false
    /// when that is likely but was not seen.
    public func opener(of url: String) -> Bool? {
        guard let pull = pulls.first(where: { $0.url.lowercased() == url.lowercased() }), pull.opened != false else { return nil }
        return pull.opened == true
    }

    /// Whether the session works on the ticket with a key, and did not only have it mentioned.
    public func works(onTicket key: String) -> Bool {
        tickets.contains { $0.isLinked && $0.key.lowercased() == key.lowercased() }
    }

    /// Looks at its pull requests, tickets and names only, which is quick.
    public func matchNames(_ query: SearchQuery) -> Match? {
        let asked = pulls.filter {
            if let url = query.pullRequestURL { return $0.url.lowercased() == url }
            return query.pullRequestNumber != nil && $0.number == query.pullRequestNumber
        }
        // The same number in two repositories: the one it opened, else the latest.
        if let pull = asked.reversed().max(by: { $0.closeness < $1.closeness }) {
            return Match(score: SearchScore(.pullRequest, closeness: pull.closeness), detail: pull.line, turn: pullTurns[pull.url])
        }
        // One it works on says more than one that was only mentioned.
        let named = tickets.filter(query.names)
        let current = named.last { currentTickets.contains($0.id) }
        if let ticket = current ?? named.last(where: \.isLinked) ?? named.last {
            // As close as a pull request it opened: a number can name either.
            let closeness = ticket.isLinked ? 3 + (current != nil ? Self.currentCloseness : 0) : 0
            return Match(score: SearchScore(.pullRequest, closeness: closeness), detail: Self.line(ticket))
        }
        guard let score = query.score(names: [title] + otherNames.map(\.searched)) else { return nil }
        // What is not in the title is in another name: the one with most of it.
        let missing = query.words.filter { query.range(of: $0, in: title) == nil }
        func count(_ name: String) -> Int { missing.count { query.range(of: $0, in: name) != nil } }
        let other = missing.isEmpty ? nil : otherNames.max { count($0.searched) < count($1.searched) }
        // A title that is a prompt was asked: a word in it is in that turn.
        return Match(
            score: score, detail: other?.shown, turn: other?.turn ?? (missing.count < query.words.count ? titleTurn : nil))
    }

    /// Looks through what was asked, said and changed: slower, so not for
    /// the main thread. A word in a name counts as found.
    public func matchTexts(_ query: SearchQuery) -> Match? {
        guard !query.isEmpty else { return nil }
        let names = [title] + otherNames.map(\.searched)
        var missing = Set(query.words.filter { word in !names.contains { query.range(of: word, in: $0) != nil } })
        // Each word is in a name already: `matchNames` finds it.
        guard !missing.isEmpty else { return nil }
        let wanted = missing
        var first: (detail: String, turn: Int)?
        for (text, turn) in zip(texts, textTurns) {
            if Task.isCancelled { return nil }
            let found = wanted.filter { query.range(of: $0, in: text.value) != nil }
            guard !found.isEmpty else { continue }
            if found == wanted {
                return Match(score: SearchScore(.text, closeness: 1), detail: Self.detail(text, query, found), turn: turn)
            }
            first = first ?? (Self.detail(text, query, found), turn)
            missing.subtract(found)
        }
        return missing.isEmpty ? Match(score: SearchScore(.text), detail: first?.detail, turn: first?.turn) : nil
    }

    private static func detail(_ text: Text, _ query: SearchQuery, _ words: Set<String>) -> String {
        let word = query.words.first(where: words.contains) ?? ""
        switch text {
        case .file(let path): return "Changed \(path)"
        case .prompt(let value): return excerpt(value, query, word)
        case .message(let value): return "Claude: " + excerpt(value, query, word)
        }
    }

    /// The line a word is on, begun shortly before the word.
    private static func excerpt(_ text: String, _ query: SearchQuery, _ word: String) -> String {
        guard let found = query.range(of: word, in: text) else { return String(text.prefix(200)) }
        let start = text[..<found.lowerBound].lastIndex(where: \.isNewline).map(text.index(after:)) ?? text.startIndex
        let end = text[found.upperBound...].firstIndex(where: \.isNewline) ?? text.endIndex
        let from = text.index(found.lowerBound, offsetBy: -30, limitedBy: start) ?? start
        let line = text[from..<end].prefix(200).trimmingCharacters(in: .whitespaces)
        return from == start ? line : "…" + line
    }
}

extension SessionRecord {
    /// A past session, from its saved turns.
    public init(_ saved: TurnArchive) {
        let asked = saved.turns.first { !$0.prompt.isEmpty }
        let root = saved.turns.last { !$0.parts.isEmpty }?.parts.last?.root
        self.init(
            title: saved.name ?? asked.map { String($0.prompt.prefix { !$0.isNewline }) } ?? "Claude",
            branches: saved.branches ?? [], directory: root,
            pulls: (saved.pullRequests ?? []).filter { saved.removedPullRequests?.contains($0) != true }.map {
                Pull(url: $0, title: saved.pullRequestTitles?[$0], opened: saved.openedPullRequests?[$0])
            },
            turns: saved.turns)
        tickets = (saved.tickets ?? []).filter { !$0.isRemoved }
        if saved.name == nil { titleTurn = asked?.id }
    }

    /// A pane's agent: its session, and those before a `/clear` it still
    /// holds. `branchPull` is the URL of its branch's pull request.
    public init(_ agent: Agent, branch: String? = nil, branchPull: String? = nil, titles: [String: String] = [:]) {
        // The current session's come last, where a match is looked for first.
        let sessions = agent.heldSessions.filter { $0 != agent.sessionID }.sorted() + [agent.sessionID ?? ""]
        var pulls: [Pull] = []
        for session in sessions {
            let details = agent.sessionDetails[session]
            for url in agent.sessionPullRequests[session] ?? [] where details?.removedPullRequests.contains(url) != true {
                let pull = Pull(
                    url: url, title: titles[url] ?? details?.pullRequestTitles[url], opened: details?.openedPullRequests[url])
                // Two of its sessions had it: what counts is that one opened it.
                if let index = pulls.firstIndex(where: { $0.url == url }) {
                    if pull.closeness > pulls[index].closeness { pulls[index] = pull }
                } else {
                    pulls.append(pull)
                }
            }
        }
        // One the user has removed stays away after a `/clear` too.
        let removed = agent.sessionDetails.values.reduce(into: Set<String>()) { $0.formUnion($1.removedPullRequests) }
        let branchPull = branchPull.flatMap { removed.contains($0) ? nil : $0 }
        if let url = branchPull, !pulls.contains(where: { $0.url == url }) {
            var pull = Pull(url: url, title: titles[url], opened: false)
            pull.isBranchOnly = true
            pulls.append(pull)
        }
        let listed = agent.listedPullRequests
        for index in pulls.indices {
            pulls[index].isCurrent = pulls[index].url == branchPull || listed.contains(pulls[index].url)
        }
        var branches = [branch].compactMap { $0 }
        for name in sessions.reversed().flatMap({ agent.sessionDetails[$0]?.branches ?? [] }) where !branches.contains(name) {
            branches.append(name)
        }
        self.init(title: agent.title, branches: branches, directory: agent.directory, pulls: pulls, turns: agent.turns)
        let held = agent.sessionTickets[agent.sessionID ?? ""]?.all ?? []
        currentTickets = Set(held.filter { $0.isLinked && !$0.isRemoved }.map(\.id))
        for ticket in sessions.flatMap({ agent.sessionTickets[$0]?.all ?? [] }) where !ticket.isRemoved {
            if let index = tickets.firstIndex(where: { $0.id == ticket.id }) {
                if ticket.isLinked { tickets[index] = ticket }
            } else {
                tickets.append(ticket)
            }
        }
    }
}

extension Agent {
    /// What was asked, said and changed in the turns it still has, those
    /// before a `/clear` too, with no names, so that a word in one is still
    /// looked for in the turns.
    public var turnTexts: SessionRecord { SessionRecord(title: "", turns: turns) }
}

extension AgentRoster {
    /// The panes of the agents that opened a pull request, those seen to do
    /// so before the likely ones.
    public func panes(thatOpened url: String) -> [String] {
        let openers = agents.compactMap { agent in
            SessionRecord(agent).opener(of: url).map { (pane: agent.paneID, isSure: $0) }
        }
        return (openers.filter(\.isSure) + openers.filter { !$0.isSure }).map(\.pane)
    }

    /// The panes of the agents that work on the ticket with a key: those whose
    /// session does now, then those that did before a `/clear`.
    public func panes(onTicket key: String) -> [String] {
        let holders = agents.filter { SessionRecord($0).works(onTicket: key) }
        let current = holders.filter { agent in agent.tickets.contains { $0.key.lowercased() == key.lowercased() } }
        return (current + holders.filter { agent in !current.contains { $0.paneID == agent.paneID } }).map(\.paneID)
    }

    /// The panes that hold a session: those on it now, then those that were
    /// before a `/clear`.
    public func panes(ofSession id: String) -> [String] {
        let id = id.lowercased()
        let current = agents.filter { $0.sessionID?.lowercased() == id }
        let earlier = agents.filter { agent in
            agent.sessionID?.lowercased() != id && agent.heldSessions.contains { $0.lowercased() == id }
        }
        return (current + earlier).map(\.paneID)
    }
}

/// Where a session's transcript says Claude was started: a session is
/// resumed from there.
public enum TranscriptStart {
    /// How much of the start of a transcript is read.
    static let headLength = 1 << 20

    public static func directory(transcript path: String) -> String? {
        guard let file = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? file.close() }
        guard let head = try? file.read(upToCount: headLength) else { return nil }
        // Claude files a transcript under its folder's path, with a dash for
        // each character that is not a letter or digit. The session may have
        // moved about since, so the folder that fits is the one.
        let project = ((path as NSString).deletingLastPathComponent as NSString).lastPathComponent
        var first: String?
        for line in head.split(separator: UInt8(ascii: "\n")) {
            guard line.range(of: Data("\"cwd\"".utf8)) != nil,
                let record = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                let directory = record["cwd"] as? String, !directory.isEmpty
            else { continue }
            if directory.replacing(/[^A-Za-z0-9]/, with: "-") == project { return directory }
            first = first ?? directory
        }
        return first
    }
}
