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

    public var id: String
    public var label: String
    public var kind: Kind
    /// What an empty field stands for, shown in gray.
    public var placeholder: String
    /// What a number may be.
    public var range: ClosedRange<Int>
    /// When it applies; nil is always.
    public var condition: Condition?
    /// Whether the form insists on a value.
    public var isRequired: Bool

    public init(
        id: String, label: String, kind: Kind = .text, placeholder: String = "", range: ClosedRange<Int> = 0...Int.max,
        condition: Condition? = nil, isRequired: Bool = false
    ) {
        self.id = id
        self.label = label
        self.kind = kind
        self.placeholder = placeholder
        self.range = range
        self.condition = condition
        self.isRequired = isRequired
    }

    /// What is wrong with a value, for the user, or nil.
    public func problem(with value: String) -> String? {
        let value = value.trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty else { return isRequired ? "\(label) is required." : nil }
        switch kind {
        case .number:
            guard let number = Int(value), range.contains(number) else {
                return range.upperBound == .max
                    ? "\(label) must be a number from \(range.lowerBound) up."
                    : "\(label) must be a number from \(range.lowerBound) to \(range.upperBound)."
            }
            return nil
        case .file:
            var isFolder: ObjCBool = false
            let isThere = FileManager.default.fileExists(
                atPath: (value as NSString).expandingTildeInPath, isDirectory: &isFolder)
            return isThere && !isFolder.boolValue ? nil : "There is no file at this path."
        case .text, .secret, .choice, .toggle:
            return nil
        }
    }
}
