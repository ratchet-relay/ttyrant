import Foundation

/// One value the user sets in a form the app draws: a part of a database
/// connection, or a setting of a plugin.
public struct SettingField: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case text
        /// A whole number in the field's `range`.
        case number
        /// A password: never shown, never written to a plain file.
        case secret
        /// The path of a file, which may start with `~`.
        case file
        /// One of these. The first is what an empty field stands for.
        case choice([Choice])
        /// One of these, or something else that is typed in. The first is what
        /// an empty field stands for.
        case combo([Choice])
        /// On or off: "true", or anything else.
        case toggle
    }

    public struct Choice: Equatable, Sendable {
        public var value: String
        public var label: String
        /// What choosing it means, shown under the field.
        public var note: String?

        public init(_ value: String, _ label: String, note: String? = nil) {
            self.value = value
            self.label = label
            self.note = note
        }
    }

    /// Another field, and the values it can have for this one to apply.
    public struct Condition: Equatable, Sendable {
        public var field: String
        public var values: [String]
        /// Whether the form leaves the field out when it does not apply,
        /// rather than showing it dimmed.
        public var hides: Bool

        public init(_ field: String, in values: [String], hides: Bool = true) {
            self.field = field
            self.values = values
            self.hides = hides
        }
    }

    /// What a text, a secret or something typed into a combo has to be like.
    public struct Rule: Equatable, Sendable {
        /// A regular expression that the whole value has to match.
        public var pattern: String?
        /// What to say when it does not match.
        public var message: String?
        public var length: ClosedRange<Int>
        /// Whether it has to be the address of a web page.
        public var isURL: Bool

        public init(
            pattern: String? = nil, message: String? = nil, length: ClosedRange<Int> = 0...Int.max, isURL: Bool = false
        ) {
            self.pattern = pattern
            self.message = message
            self.length = length
            self.isURL = isURL
        }

        public static func isValid(pattern: String) -> Bool { (try? Regex(pattern)) != nil }

        func problem(with value: String, label: String) -> String? {
            if value.count < length.lowerBound { return "\(label) must have at least \(Self.characters(length.lowerBound))." }
            if value.count > length.upperBound { return "\(label) must have at most \(Self.characters(length.upperBound))." }
            if isURL {
                let url = URL(string: value, encodingInvalidCharacters: false)
                guard let url, ["http", "https"].contains(url.scheme?.lowercased()), url.host()?.isEmpty == false else {
                    return "\(label) must be a web address, such as https://example.com."
                }
            }
            if let pattern, (try? Regex(pattern).wholeMatch(in: value)) == nil {
                return message ?? "\(label) is not in the right form."
            }
            return nil
        }

        private static func characters(_ count: Int) -> String { count == 1 ? "1 character" : "\(count) characters" }
    }

    public var id: String
    public var label: String
    public var kind: Kind
    /// What an empty field stands for, shown in gray.
    public var placeholder: String
    /// The value of a field that is not set; empty for none.
    public var standard: String
    /// What a number counts, such as "seconds", shown after it.
    public var unit: String
    /// What a number may be.
    public var range: ClosedRange<Int>
    /// How far the arrows beside a number take it; nil is no arrows.
    public var step: Int?
    public var rule: Rule
    /// When it applies; nil is always.
    public var condition: Condition?
    /// Whether the form insists on a value.
    public var isRequired: Bool

    public init(
        id: String, label: String, kind: Kind = .text, placeholder: String = "", standard: String = "", range: ClosedRange<Int> = 0...Int.max,
        step: Int? = nil, rule: Rule = Rule(), condition: Condition? = nil, isRequired: Bool = false, unit: String = ""
    ) {
        self.unit = unit
        self.id = id
        self.label = label
        self.kind = kind
        self.placeholder = placeholder
        self.standard = standard
        self.range = range
        self.step = step
        self.rule = rule
        self.condition = condition
        self.isRequired = isRequired
    }

    /// What is wrong with a value, for the user, or nil.
    public func problem(with value: String) -> String? {
        let text = value.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else {
            if case .combo = kind { return nil }
            return isRequired ? "\(label) is required." : nil
        }
        if let refusal = refusal(of: kind == .secret ? value : text) { return refusal }
        guard kind == .file else { return nil }
        var isFolder: ObjCBool = false
        let isThere = FileManager.default.fileExists(
            atPath: (text as NSString).expandingTildeInPath, isDirectory: &isFolder)
        return isThere && !isFolder.boolValue ? nil : "There is no file at this path."
    }

    /// Why a value that is set can never be right, whatever is on this Mac.
    /// A file that is missing may still turn up.
    public func refusal(of value: String) -> String? {
        switch kind {
        case .number:
            guard let number = Int(value), range.contains(number) else {
                return range.upperBound == .max
                    ? "\(label) must be a number from \(range.lowerBound) up."
                    : "\(label) must be a number from \(range.lowerBound) to \(range.upperBound)."
            }
            return nil
        case .text, .secret:
            return rule.problem(with: value, label: label)
        case .combo(let choices):
            return choices.contains { $0.value == value } ? nil : rule.problem(with: value, label: label)
        case .file, .choice, .toggle:
            return nil
        }
    }
}
