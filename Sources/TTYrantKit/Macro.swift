import Foundation

/// A command or a query the user saved, to run with values asked for each time.
public struct Macro: MacroText, Codable, Equatable, Identifiable, Sendable {
    public enum Kind: CaseIterable, Sendable { case command, query }

    public var id: String
    public var name: String
    /// Not used by one that has a query.
    public var command: MacroCommand
    public var query: MacroQuery?

    /// What choosing the macro does when there is nothing to fill in.
    public enum Start: String, Codable, CaseIterable, Sendable {
        /// Shows the dialog.
        case ask
        case run
        /// Leaves the command or the query in its tab, for the user to run.
        case fill
    }
    public var start: Start

    public var kind: Kind { query == nil ? .command : .query }

    /// Whether running it has nothing to ask for.
    public var asksNothing: Bool { arguments.isEmpty }

    /// What to do without the dialog; nil to show it.
    public var direct: Start? { asksNothing && start != .ask ? start : nil }

    /// The script or the query.
    public var text: String {
        get { query?.text ?? command.text }
        set { if query == nil { command.text = newValue } else { query?.text = newValue } }
    }

    public var arguments: [MacroArgument] {
        get { query?.arguments ?? command.arguments }
        set { if query == nil { command.arguments = newValue } else { query?.arguments = newValue } }
    }

    /// Its first line that says something, for lists.
    public var summary: String {
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return lines.first { !$0.hasPrefix("#") && !$0.hasPrefix("--") } ?? lines.first ?? ""
    }

    public init(
        id: String = UUID().uuidString, name: String = "", command: MacroCommand = MacroCommand(), query: MacroQuery? = nil,
        start: Start = .ask
    ) {
        self.start = start
        self.id = id
        self.name = name
        self.command = command
        self.query = query
    }

    private enum CodingKeys: CodingKey { case id, name, command, query, start }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        query = try values.decodeIfPresent(MacroQuery.self, forKey: .query)
        command = query == nil ? try values.decode(MacroCommand.self, forKey: .command) : MacroCommand()
        // One this version does not know is asked about.
        start = (try? values.decodeIfPresent(Start.self, forKey: .start)) ?? .ask
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id)
        try values.encode(name, forKey: .name)
        if start != .ask { try values.encode(start, forKey: .start) }
        if let query { try values.encode(query, forKey: .query) } else { try values.encode(command, forKey: .command) }
    }
}

extension Macro {
    /// Why it cannot be saved, leaving its arguments aside, or nil.
    public var problem: String? {
        if name.trimmingCharacters(in: .whitespaces).isEmpty { return "Give the macro a name." }
        if let query, query.connection.isEmpty { return "Choose the connection to run the query on." }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return kind == .query ? "Write the query." : "Write the script." }
        return nil
    }

    public var canBeSaved: Bool {
        problem == nil && unknownVariables.isEmpty
            && arguments.allSatisfy {
                $0.nameProblem == nil && $0.variableProblem(among: arguments) == nil && (query != nil || command.problem($0) == nil)
            }
    }

    /// In a value, they are not what anyone means to enter.
    static func hasControlCharacters(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0.properties.generalCategory == .control }
    }
}
