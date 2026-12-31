/// A column's type taken apart for a form: `character varying(255)` is
/// `character varying` of length 255. What does not come apart so, such as
/// `enum('a','b')`, is all name.
public struct ColumnTypeParts: Equatable, Sendable {
    public var name: String
    /// The first number in its parentheses: a length, or a precision.
    public var length: Int?
    /// The second, which there is only after a first.
    public var decimals: Int?

    public init(name: String, length: Int? = nil, decimals: Int? = nil) {
        self.name = name
        self.length = length
        self.decimals = decimals
    }

    /// Whether it is as long as can be, as SQL Server's `nvarchar(max)`. That is a part of the name, and a length takes its place.
    public var isMax: Bool { name.lowercased().hasSuffix(Self.max) }
    private static let max = "(max)"

    /// The type as SQL.
    public var type: String {
        guard let length else { return name }
        let name = isMax ? String(name.dropLast(Self.max.count)) : name
        let numbers = "(\(length)" + (decimals.map { ",\($0)" } ?? "") + ")"
        // `bit(5)[]`, `decimal(5) unsigned`, `time(5) with time zone`; otherwise they come last.
        let isMarked = [" unsigned", " zerofill", " time zone"].contains { name.contains($0) }
        let end = name.firstIndex { $0 == "[" || (isMarked && $0 == " ") } ?? name.endIndex
        return name[..<end] + numbers + name[end...]
    }

    /// The first word of the name.
    public var base: String { name.prefix { !"[( ".contains($0) }.lowercased() }
}

extension DriverCapabilities {
    /// Takes a type apart, by the name the database has for it.
    public func parts(of type: String) -> ColumnTypeParts {
        let type = type.trimmed
        var parts = ColumnTypeParts(name: type)
        // Parentheses in quotes are not ours to read.
        guard !type.contains(where: { "\"'`".contains($0) }) else { return parts }
        if let open = type.firstIndex(of: "("), let close = type[open...].firstIndex(of: ")") {
            let numbers = type[type.index(after: open)..<close].split(separator: ",", omittingEmptySubsequences: false)
                .map { Int(String($0).trimmed) }
            guard (1...2).contains(numbers.count), !numbers.contains(nil) else { return parts }
            parts.name = String(type[..<open]).trimmed + type[type.index(after: close)...]
            parts.length = numbers[0]
            parts.decimals = numbers.count > 1 ? numbers[1] : nil
        }
        let array = parts.name.firstIndex(of: "[") ?? parts.name.endIndex
        if let name = typeAliases[parts.name[..<array].lowercased()] { parts.name = name + parts.name[array...] }
        return parts
    }

    /// The names of types that start with what is typed, the most used
    /// first, but before all one that is typed in full.
    public func typeNames(startingWith text: String) -> [String] {
        let text = text.lowercased()
        guard !text.isEmpty else { return [] }
        let names = columnTypes.map { parts(of: $0).name } + otherColumnTypes
        func place(_ alias: String) -> Int { names.firstIndex(of: typeAliases[alias] ?? "") ?? names.count }
        let aliases = typeAliases.keys.sorted { (place($0), $0) < (place($1), $1) }
        var seen: Set<String> = []
        let found = (names + aliases).filter { $0.lowercased().hasPrefix(text) && seen.insert($0).inserted }
        return found.filter { $0.lowercased() == text } + found.filter { $0.lowercased() != text }
    }

    public func takesLength(_ parts: ColumnTypeParts) -> Bool {
        parts.length != nil || typesWithLength.contains { $0.contains(parts.base) }
    }

    public func takesDecimals(_ parts: ColumnTypeParts) -> Bool {
        parts.length != nil && (parts.decimals != nil || typesWithDecimals.contains(parts.base))
    }

    /// The parts with another type's name. The numbers stay where they mean
    /// the same for both. Numbers in what was typed are taken as they are.
    public func parts(_ parts: ColumnTypeParts, renamed text: String) -> ColumnTypeParts {
        var new = self.parts(of: text)
        guard new.length == nil, !new.isMax else { return new }
        let isAlike = new.base == parts.base || typesWithLength.contains { $0.contains(new.base) && $0.contains(parts.base) }
        guard isAlike, let length = parts.length else {
            new.length = neededLengths[new.name.lowercased()]
            return new
        }
        new.length = length
        new.decimals = typesWithDecimals.contains(new.base) || new.base == parts.base ? parts.decimals : nil
        return new
    }
}

extension String {
    fileprivate var trimmed: String {
        String(drop(while: \.isWhitespace).reversed().drop(while: \.isWhitespace).reversed())
    }
}
