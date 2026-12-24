import Foundation
import PluginKit
import SettingFields

/// The settings a plugin declares in its manifest. They are data, so that the
/// app can show them, and check what is set, without starting the plugin.
public struct PluginSettings: Equatable, Sendable {
    /// Something only the running plugin can answer.
    public struct Request: Equatable, Sendable {
        public var id: String
        public var label: String
        public var condition: SettingField.Condition?
    }

    public enum Item: Equatable, Sendable, Identifiable {
        case field(SettingField)
        /// A line of text from the plugin, such as "Signed in as Dana".
        case status(Request)
        /// Something for the plugin to do, such as sign in.
        case button(Request)

        public var id: String {
            switch self {
            case .field(let field): field.id
            case .status(let request), .button(let request): request.id
            }
        }

        public var condition: SettingField.Condition? {
            switch self {
            case .field(let field): field.condition
            case .status(let request), .button(let request): request.condition
            }
        }
    }

    /// The section of the app's settings they go in, such as `ticketing`; nil
    /// for a page of the plugin's own.
    public var section: String?
    public var items: [Item]

    public var fields: [SettingField] {
        items.compactMap { if case .field(let field) = $0 { field } else { nil } }
    }

    /// Whether some of it needs the plugin to answer.
    public var hasStatus: Bool { items.contains { if case .status = $0 { true } else { false } } }
    var asksPlugin: Bool {
        items.contains { if case .field = $0 { false } else { true } }
    }

    // MARK: Values
    //
    // By field id, as text, whatever the kind. A field left out or empty is not set.

    /// The value a field has, with what stands for one that is not set.
    private func effective(_ id: String, in values: [String: String]) -> String {
        guard let field = fields.first(where: { $0.id == id }) else { return "" }
        let value = values[id] ?? ""
        return switch field.kind {
        case .choice(let choices): value.isEmpty ? choices.first?.value ?? "" : value
        case .toggle: value == "true" ? "true" : "false"
        case .text, .number, .secret, .file: value
        }
    }

    /// Whether an item applies, with what the others hold. One that depends
    /// on a field that does not apply does not either.
    public func applies(_ item: Item, in values: [String: String]) -> Bool {
        guard let condition = item.condition else { return true }
        guard condition.values.contains(effective(condition.field, in: values)),
            let other = items.first(where: { $0.id == condition.field })
        else { return false }
        // Ends: a condition only ever names a field above.
        return applies(other, in: values)
    }

    /// What of a settings file is for the declared fields and right for
    /// them. A secret is never taken from there.
    public func values(from stored: JSON?) -> [String: String] {
        var values: [String: String] = [:]
        for field in fields {
            guard let value = stored?[field.id] else { continue }
            switch (field.kind, value) {
            case (.text, .string(let text)), (.file, .string(let text)): values[field.id] = text
            case (.number, .integer(let number)) where field.range.contains(number): values[field.id] = String(number)
            case (.choice(let choices), .string(let text)) where choices.contains { $0.value == text }:
                values[field.id] = text
            case (.toggle, .bool(let isOn)): values[field.id] = String(isOn)
            default: continue
            }
        }
        return values
    }

    /// A value as the settings file has it; nil for one that is not set, and for a secret.
    public func stored(_ value: String, for field: SettingField) -> JSON? {
        field.kind == .secret ? nil : Self.json(value, field)
    }

    /// What the plugin gets: each field that applies and has a value, choices
    /// and switches always, and the paths of files written out.
    public func handed(_ values: [String: String]) -> [String: JSON] {
        var handed: [String: JSON] = [:]
        for case .field(let field) in items where applies(.field(field), in: values) {
            let value = effective(field.id, in: values)
            handed[field.id] = Self.json(field.kind == .file ? (value as NSString).expandingTildeInPath : value, field)
        }
        return handed
    }

    private static func json(_ value: String, _ field: SettingField) -> JSON? {
        guard !value.isEmpty else { return nil }
        return switch field.kind {
        case .number: Int(value).map(JSON.integer)
        case .toggle: .bool(value == "true")
        case .text, .secret, .file, .choice: .string(value)
        }
    }
}

// MARK: Asking the plugin

extension PluginSettings {
    /// Every plugin with a status row or a button has this role, without declaring it.
    static let role = "settings"

    /// What each status row says, by its id.
    public static let status = PluginMethod(role: role, name: "status")
    /// A button was pressed. Signing in can take the user a while.
    public static let press = PluginMethod(role: role, name: "press", timeLimit: 10 * 60, changes: true)

    /// What the plugin says for a status row.
    public struct Answer: Equatable, Sendable {
        public var text: String
        /// Whether something is wrong that the user should see to.
        public var isProblem: Bool

        public init(text: String, isProblem: Bool = false) {
            self.text = text
            self.isProblem = isProblem
        }
    }

    /// The rows the plugin answered, out of those it declared.
    public func answers(_ result: JSON) -> [String: Answer] {
        var answers: [String: Answer] = [:]
        for case .status(let row) in items {
            guard let text = result[row.id]?["text"]?.text else { continue }
            answers[row.id] = Answer(text: String(text.prefix(500)), isProblem: result[row.id]?["problem"] == true)
        }
        return answers
    }
}

// MARK: Reading the manifest

extension PluginSettings {
    /// Leaves out an item of a type this build does not know.
    init(_ json: JSON) throws {
        section = json["section"]?.text
        items = []
        guard case .array(let entries) = json["fields"] else {
            throw PluginManifest.Problem("Its settings have no list of \"fields\".")
        }
        for entry in entries {
            guard let item = try Self.item(entry) else { continue }
            guard !items.contains(where: { $0.id == item.id }) else {
                throw PluginManifest.Problem("It has two settings with the id \"\(item.id)\".")
            }
            if let condition = item.condition {
                guard let other = fields.first(where: { $0.id == condition.field }), other.kind != .secret else {
                    throw PluginManifest.Problem(
                        "Its setting \"\(item.id)\" depends on \"\(condition.field)\", which is not a setting above it.")
                }
            }
            items.append(item)
        }
    }

    private static func item(_ json: JSON) throws -> Item? {
        guard let id = json["id"]?.text, !id.isEmpty else { throw PluginManifest.Problem("One of its settings has no id.") }
        func wrong(_ what: String) -> PluginManifest.Problem { .init("Its setting \"\(id)\" \(what).") }
        guard let type = json["type"]?.text else { throw wrong("has no type") }
        guard let label = json["label"]?.text, !label.isEmpty else { throw wrong("has no label") }

        var condition: SettingField.Condition?
        if let when = json["when"] {
            guard let field = when["field"]?.text, case .array(let values) = when["is"] else {
                throw wrong("does not say what it depends on")
            }
            condition = .init(field, in: values.compactMap(text), hides: when["otherwise"]?.text != "dim")
        }

        let kind: SettingField.Kind
        switch type {
        case "text": kind = .text
        case "number": kind = .number
        case "secret": kind = .secret
        case "file": kind = .file
        case "switch": kind = .toggle
        case "choice":
            guard case .array(let entries) = json["choices"], !entries.isEmpty else { throw wrong("has no choices") }
            kind = .choice(
                try entries.map { entry in
                    guard let value = entry["value"]?.text, !value.isEmpty, let label = entry["label"]?.text else {
                        throw wrong("has a choice without a value or a label")
                    }
                    return .init(value, label, note: entry["note"]?.text)
                })
        case "status": return .status(Request(id: id, label: label, condition: condition))
        case "button": return .button(Request(id: id, label: label, condition: condition))
        default: return nil
        }

        let (least, most) = (json["min"]?.integer ?? 0, json["max"]?.integer ?? .max)
        guard least <= most else { throw wrong("has a min above its max") }
        return .field(
            SettingField(
                id: id, label: label, kind: kind, placeholder: json["placeholder"]?.text ?? "", range: least...most,
                condition: condition, isRequired: json["required"] == true))
    }

    /// A value in a condition: a switch's may be written as true or false.
    private static func text(_ json: JSON) -> String? {
        switch json {
        case .string(let text): text
        case .bool(let isOn): String(isOn)
        case .integer(let number): String(number)
        case .null, .number, .array, .object: nil
        }
    }
}
