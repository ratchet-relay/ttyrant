/// Something quitting or closing would cut short, for the question asked first.
public enum ActiveWork: Equatable, Sendable {
    /// A Claude session, with the title of its tab.
    case claude(Claude, tab: String?)
    /// A program a shell runs, with the title of its tab.
    case command(String?, tab: String?)
    case query
    /// A query tab with a transaction open and nothing running, with the
    /// tab's title. Closing its connection rolls the transaction back.
    case transaction(tab: String)

    public enum Claude: Equatable, Sendable {
        case working
        /// Stopped in the middle of a turn, on a permission.
        case awaitingPermission
        /// Stopped in the middle of a turn, on a question or a plan.
        case awaitingAnswer
        /// Its turn is over, but work it started goes on.
        case backgroundTasks(Int)
        /// It has not reported to the app, so it may be at work.
        case unknown
    }

    /// What a terminal's foreground program has going. Nil for a Claude
    /// that waits for a prompt: nothing of it is lost.
    public static func terminal(program: String?, isClaude: Bool, agent: Agent?, tab: String?) -> ActiveWork? {
        guard isClaude else { return .command(program, tab: tab) }
        guard let agent else { return .claude(.unknown, tab: tab) }
        switch agent.state {
        case .working: return .claude(.working, tab: tab)
        case .blocked: return .claude(agent.question == nil ? .awaitingPermission : .awaitingAnswer, tab: tab)
        case .idle, .done:
            return agent.tasks.isEmpty ? nil : .claude(.backgroundTasks(agent.tasks.count), tab: tab)
        }
    }

    /// What quitting or closing would lose, in a sentence or two. One thing
    /// is named, more are counted. Nil when there is nothing to ask about.
    /// `uncertain` are tables with changes that may be saved or not.
    public static func warning(
        _ work: [ActiveWork], unappliedDesigns designs: [String] = [], uncertain: [String] = []
    ) -> String? {
        let transactions = work.compactMap { if case .transaction(let tab) = $0 { tab } else { nil } }
        let running = work.filter { if case .transaction = $0 { false } else { true } }
        let sentences = [
            sentence(running), sentence(transactions: transactions), sentence(designs: designs, alone: work.isEmpty),
            sentence(uncertain: uncertain),
        ].compactMap { $0 }
        return sentences.isEmpty ? nil : sentences.joined(separator: " ")
    }

    private static func sentence(_ work: [ActiveWork]) -> String? {
        guard let first = work.first else { return nil }
        if work.count == 1 { return first.sentence }
        var (claudes, commands, queries) = (0, 0, 0)
        for item in work {
            switch item {
            case .claude: claudes += 1
            case .command: commands += 1
            case .query: queries += 1
            case .transaction: break
            }
        }
        if claudes == work.count {
            let allWorking = work.allSatisfy { if case .claude(.working, _) = $0 { true } else { false } }
            return "\(claudes) Claude sessions are \(allWorking ? "working" : "active")."
        }
        if commands == work.count { return "\(commands) commands are running." }
        if queries == work.count { return "\(queries) queries are running." }
        let counts = [
            count(claudes, "Claude session", "Claude sessions"), count(commands, "command", "commands"),
            count(queries, "query", "queries"),
        ].compactMap { $0 }
        return "Still active: \(counts.dropLast().joined(separator: ", ")) and \(counts[counts.count - 1])."
    }

    private static func count(_ number: Int, _ one: String, _ many: String) -> String? {
        number == 0 ? nil : "\(number) \(number == 1 ? one : many)"
    }

    private static func sentence(transactions tabs: [String]) -> String? {
        guard let first = tabs.first else { return nil }
        let open = tabs.count == 1 ? "A transaction is open in “\(first)”." : "\(tabs.count) transactions are open."
        return "\(open) Changes that are not committed will be lost."
    }

    private static func sentence(uncertain tables: [String]) -> String? {
        guard let first = tables.first else { return nil }
        let names = tables.count == 1 ? "“\(first)”" : "\(tables.count) tables"
        return "Changes to \(names) may be saved already. Any that are not will be lost."
    }

    private static func sentence(designs: [String], alone: Bool) -> String? {
        guard let first = designs.first else { return nil }
        if designs.count > 1 { return "Unapplied changes to \(designs.count) tables or functions will be lost." }
        return alone
            ? "Changes to “\(first)” haven't been applied and will be lost."
            : "Unapplied changes to “\(first)” will be lost."
    }

    private var sentence: String {
        switch self {
        case .claude(let claude, let tab):
            let place = Self.place(tab)
            switch claude {
            case .working: return "Claude is working\(place)."
            case .awaitingPermission: return "Claude is waiting for permission\(place)."
            case .awaitingAnswer: return "Claude is waiting for your answer\(place)."
            case .backgroundTasks(1): return "Claude has a background task\(place)."
            case .backgroundTasks(let count): return "Claude has \(count) background tasks\(place)."
            case .unknown: return "Claude is running\(place)."
            }
        case .command(let program, let tab):
            return "\(program ?? "A command") is running\(Self.place(tab))."
        case .query: return "A query is running."
        case .transaction(let tab): return Self.sentence(transactions: [tab]) ?? ""
        }
    }

    private static func place(_ tab: String?) -> String { tab.map { " in “\($0)”" } ?? "" }
}
