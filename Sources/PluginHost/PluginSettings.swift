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

    /// Items shown together.
    public struct Group: Equatable, Sendable, Identifiable {
        /// Its place among the groups.
        public var id: Int
        /// Nil for the items that are in no group, which come first.
        public var title: String?
        /// What it is for, shown under it.
        public var description: String?
        /// Whether its fields only say how often the plugin asks, and for how
        /// much: a change of one makes no difference to who is signed in or
        /// what is found, so the plugin is asked for neither again.
        public var isPace: Bool
        public var items: [Item]
    }

    /// An account of the plugin's own, which the user signs in to on the
    /// Accounts page. Its fields are settings like the others, kept and handed
    /// over the same way, and the plugin says how it stands as it does for a
    /// status row, by the id `accountStatus`.
    public struct Account: Equatable, Sendable {
        public var name: String
        /// How to sign in, shown under the fields.
        public var description: String?
        /// Where to get what the fields ask for.
        public var link: Link?
        /// What the user types in to sign in. Empty for one with a button.
        public var fields: [SettingField]
        /// Starts a sign-in the plugin does by itself, as in the browser. Pressed as any button is,
        /// and it may take as long.
        public var button: Request?
        /// The secrets of such a sign-in: never drawn, and written only when the plugin asks for it
        /// with `secret/keep`. With any one of them set, the account counts as signed in to: a
        /// plugin may keep a second one that is not always there, such as a token to renew with.
        public var kept: [SettingField] = []
    }

    public struct Link: Equatable, Sendable {
        public var label: String
        public var url: URL
    }

    public static let accountStatus = "account"

    public var account: Account?
    /// All but the account.
    public var groups: [Group]

    public var items: [Item] {
        guard let account else { return groups.flatMap(\.items) }
        return (account.fields + account.kept).map(Item.field) + (account.button.map { [.button($0)] } ?? [])
            + [.status(Request(id: Self.accountStatus, label: account.name))] + groups.flatMap(\.items)
    }

    /// The fields that hold a secret, the kept ones too.
    public var secretFields: [SettingField] { fields.filter { $0.kind == .secret } }

    public var fields: [SettingField] {
        items.compactMap { if case .field(let field) = $0 { field } else { nil } }
    }

    /// The ids of the fields that only set the pace.
    public var paceFields: Set<String> { Set(groups.filter(\.isPace).flatMap(\.items).map(\.id)) }

    /// Whether some of it needs the plugin to answer.
    public var hasStatus: Bool { items.contains { if case .status = $0 { true } else { false } } }
    var asksPlugin: Bool {
        items.contains { if case .field = $0 { false } else { true } }
    }

    /// Whether every field the account insists on has a value it can use.
    public func isSignedIn(_ values: [String: String]) -> Bool {
        guard let account else { return false }
        let hasFields = account.fields.allSatisfy { field in
            let value = values[field.id] ?? ""
            return value.isEmpty ? !field.isRequired : field.refusal(of: value) == nil
        }
        return hasFields && (account.kept.isEmpty || account.kept.contains { values[$0.id]?.isEmpty == false })
    }

    // MARK: Values
    //
    // By field id, as text, whatever the kind. A field left out or empty is not set.

    /// The value a field has, with what stands for one that is not set.
    private func effective(_ id: String, in values: [String: String]) -> String {
        guard let field = fields.first(where: { $0.id == id }) else { return "" }
        let value = values[id].flatMap { $0.isEmpty ? nil : $0 } ?? field.standard
        return switch field.kind {
        case .choice(let choices), .combo(let choices): value.isEmpty ? choices.first?.value ?? "" : value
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

    /// What of a settings file is for the declared fields and of their kind.
    /// It may still break a field's rules, which the form then says. A secret
    /// is never taken from there.
    public func values(from stored: JSON?) -> [String: String] {
        var values: [String: String] = [:]
        for field in fields {
            guard let value = stored?[field.id] else { continue }
            switch (field.kind, value) {
            case (.text, .string(let text)), (.combo, .string(let text)), (.file, .string(let text)):
                values[field.id] = text.trimmingCharacters(in: .whitespacesAndNewlines)
            case (.number, .integer(let number)): values[field.id] = String(number)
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

    /// What the plugin gets: each field that applies and has a value that
    /// keeps to its rules, choices and switches always, and the paths of files
    /// written out.
    public func handed(_ values: [String: String]) -> [String: JSON] {
        var handed: [String: JSON] = [:]
        for case .field(let field) in items where applies(.field(field), in: values) {
            let value = effective(field.id, in: values)
            guard !value.isEmpty, field.refusal(of: value) == nil else { continue }
            handed[field.id] = Self.json(field.kind == .file ? (value as NSString).expandingTildeInPath : value, field)
        }
        return handed
    }

    private static func json(_ value: String, _ field: SettingField) -> JSON? {
        guard !value.isEmpty else { return nil }
        return switch field.kind {
        case .number: Int(value).map(JSON.integer)
        case .toggle: .bool(value == "true")
        case .text, .secret, .file, .choice, .combo: .string(value)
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
    /// The user signs out of an account that has a button. The plugin forgets the sign-in and asks for its
    /// kept secrets to be removed. If it cannot, the app stops it and removes them once it is gone.
    public static let signOut = PluginMethod(role: role, name: "signOut", changes: true)

    /// What the plugin says for a status row.
    public struct Answer: Equatable, Sendable {
        public var text: String
        /// Whether something is wrong that the user should see to.
        public var isProblem: Bool
        /// Whether signing in again is what it takes, for an account's row.
        public var needsSignIn: Bool
        /// Where the user can see to it, such as the page on which an organization approves an app.
        public var link: Link?
        /// False when the plugin says that it cannot sign anybody in with its button, as in a
        /// build that was made without what that takes.
        public var canSignIn: Bool
        /// Whether the plugin says that it has a sign-in to end: also one that the app does
        /// not keep, such as one that has expired or could not be saved.
        public var canSignOut: Bool

        public init(
            text: String, isProblem: Bool = false, needsSignIn: Bool = false, link: Link? = nil, canSignIn: Bool = true,
            canSignOut: Bool = false
        ) {
            self.text = text
            self.isProblem = isProblem
            self.needsSignIn = needsSignIn
            self.link = link
            self.canSignIn = canSignIn
            self.canSignOut = canSignOut
        }
    }

    /// The rows the plugin answered, out of those it declared. A row's link
    /// is held to the rules of a page the plugin has opened: one that breaks
    /// them is left out, and the rest of the row is shown.
    public func answers(_ result: JSON, pages: PluginPages = PluginPages()) -> [String: Answer] {
        var answers: [String: Answer] = [:]
        for case .status(let row) in items {
            guard let given = result[row.id], let text = given["text"]?.text else { continue }
            var link: Link?
            if let label = given["link"]?["label"]?.text, !label.isEmpty, let url = given["link"]?["url"]?.text.flatMap(pages.address) {
                link = Link(label: String(label.prefix(100)), url: url)
            }
            answers[row.id] = Answer(
                text: String(text.prefix(500)), isProblem: given["problem"] == true, needsSignIn: given["signIn"] == true,
                link: link, canSignIn: given["canSignIn"] != false, canSignOut: given["signOut"] == true)
        }
        return answers
    }
}

// MARK: Reading the manifest

extension PluginSettings {
    /// Leaves out an item of a type this build does not know.
    init(_ json: JSON) throws {
        groups = []
        account = try json["account"].map(Self.account)
        if case .array(let entries) = json["fields"] {
            try add(entries)
        } else if json["fields"] != nil || (json["groups"] == nil && account == nil) {
            throw PluginManifest.Problem("Its settings have no list of \"fields\".")
        }
        guard let listed = json["groups"] else { return }
        guard case .array(let listed) = listed else {
            throw PluginManifest.Problem("The \"groups\" of its settings are not a list.")
        }
        for group in listed {
            guard let title = group["title"]?.text, !title.isEmpty else {
                throw PluginManifest.Problem("One of the groups of its settings has no title.")
            }
            guard case .array(let entries) = group["fields"] else {
                throw PluginManifest.Problem("Its group of settings \"\(title)\" has no list of \"fields\".")
            }
            try add(entries, title: title, description: group["description"]?.text, isPace: group["pace"] == true)
        }
    }

    private static func account(_ json: JSON) throws -> Account {
        guard let name = json["name"]?.text, !name.isEmpty else { throw PluginManifest.Problem("Its account has no name.") }
        guard case .array(let entries) = json["fields"], !entries.isEmpty else {
            throw PluginManifest.Problem("Its account \"\(name)\" has no list of \"fields\".")
        }
        var fields: [SettingField] = []
        var kept: [SettingField] = []
        for entry in entries {
            // Never drawn, so it needs no more than an id and a label for the log.
            let isKept = entry["type"]?.text == "kept"
            var entry = entry
            if isKept, case .object(var parts) = entry {
                parts["type"] = "secret"
                entry = .object(parts.filter { ["id", "type", "label"].contains($0.key) })
            }
            // The page draws these as a sign-in form, which has no room for more.
            guard case .field(let field) = try item(entry), [.text, .secret].contains(field.kind), field.condition == nil else {
                throw PluginManifest.Problem("Its account \"\(name)\" may only have plain text, secret and kept fields.")
            }
            guard field.id != accountStatus, !(fields + kept).contains(where: { $0.id == field.id }) else {
                throw PluginManifest.Problem("It has two settings with the id \"\(field.id)\".")
            }
            if isKept { kept.append(field) } else { fields.append(field) }
        }
        var button: Request?
        if let given = json["button"] {
            guard let id = given["id"]?.text, !id.isEmpty, let label = given["label"]?.text, !label.isEmpty else {
                throw PluginManifest.Problem("The button of its account \"\(name)\" needs an id and a label.")
            }
            guard id != accountStatus, !(fields + kept).contains(where: { $0.id == id }) else {
                throw PluginManifest.Problem("It has two settings with the id \"\(id)\".")
            }
            button = Request(id: id, label: label)
        }
        // A kept secret is only ever written by a sign-in the button starts, and such a sign-in has
        // nowhere else to go.
        guard (button != nil) == !kept.isEmpty else {
            throw PluginManifest.Problem("Its account \"\(name)\" needs a button and a kept field, or neither.")
        }
        if button != nil {
            // The button is all the page draws of such an account: a field would have nowhere to be typed.
            guard fields.isEmpty else {
                throw PluginManifest.Problem("Its account \"\(name)\" has a button, and so cannot have fields that are typed in.")
            }
        } else {
            // Signing out takes the secrets away, so without one there would be no signing out.
            guard fields.contains(where: { $0.kind == .secret && $0.isRequired }) else {
                throw PluginManifest.Problem("Its account \"\(name)\" has no secret that is required.")
            }
        }
        var link: Link?
        if let given = json["link"] {
            guard let label = given["label"]?.text, !label.isEmpty, let url = given["url"]?.text.flatMap(URL.init(string:)),
                url.scheme == "https", url.host() != nil
            else { throw PluginManifest.Problem("The link of its account \"\(name)\" needs a label and an https address.") }
            link = Link(label: label, url: url)
        }
        return Account(
            name: name, description: json["description"]?.text, link: link, fields: fields, button: button, kept: kept)
    }

    /// Adds a group. Ids are one of a kind across all of them, and a condition
    /// can name a field of an earlier one.
    private mutating func add(_ entries: [JSON], title: String? = nil, description: String? = nil, isPace: Bool = false) throws {
        groups.append(Group(id: groups.count, title: title, description: description, isPace: isPace, items: []))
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
            groups[groups.count - 1].items.append(item)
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
            let choices: [SettingField.Choice] = try entries.map { entry in
                guard let value = entry["value"]?.text, !value.isEmpty, let label = entry["label"]?.text else {
                    throw wrong("has a choice without a value or a label")
                }
                return .init(value, label, note: entry["note"]?.text)
            }
            kind = json["custom"] == true ? .combo(choices) : .choice(choices)
        case "status": return .status(Request(id: id, label: label, condition: condition))
        case "button": return .button(Request(id: id, label: label, condition: condition))
        default: return nil
        }

        let (least, most) = (json["min"]?.integer ?? 0, json["max"]?.integer ?? .max)
        guard least <= most else { throw wrong("has a min above its max") }
        var step: Int?
        if let given = json["step"] {
            guard let number = given.integer, number > 0 else { throw wrong("has a step that is not a whole number from 1 up") }
            step = number
        }
        var field = SettingField(
            id: id, label: label, kind: kind, placeholder: json["placeholder"]?.text ?? "", range: least...most,
            step: step, rule: try rule(json, wrong), condition: condition, isRequired: json["required"] == true,
            unit: json["unit"]?.text ?? "")
        if let given = json["default"] {
            field.standard = try standard(given, for: field, wrong)
            // An empty field shows what it stands for, and needs nothing typed in.
            field.placeholder = field.standard
            field.isRequired = false
        }
        return .field(field)
    }

    private static func standard(
        _ json: JSON, for field: SettingField, _ wrong: (String) -> PluginManifest.Problem
    ) throws -> String {
        let value: String? =
            switch (field.kind, json) {
            case (.toggle, .bool(let isOn)): String(isOn)
            case (.number, .integer(let number)): String(number)
            case (.text, .string(let text)), (.file, .string(let text)), (.combo, .string(let text)): text
            case (.choice(let choices), .string(let text)) where choices.contains { $0.value == text }: text
            default: nil
            }
        guard let value, !value.isEmpty, field.refusal(of: value) == nil else { throw wrong("has a default it cannot have") }
        return value
    }

    /// A format this build does not know is not checked.
    private static func rule(_ json: JSON, _ wrong: (String) -> PluginManifest.Problem) throws -> SettingField.Rule {
        func length(_ key: String) throws -> Int? {
            guard let given = json[key] else { return nil }
            guard let number = given.integer, number >= 0 else { throw wrong("has a \(key) that is not a whole number from 0 up") }
            return number
        }
        let (least, most) = (try length("minLength") ?? 0, try length("maxLength") ?? .max)
        guard least <= most else { throw wrong("has a minLength above its maxLength") }
        if let pattern = json["pattern"] {
            guard let text = pattern.text, SettingField.Rule.isValid(pattern: text) else {
                throw wrong("has a pattern that is not a valid regular expression")
            }
        }
        return .init(
            pattern: json["pattern"]?.text, message: json["message"]?.text, length: least...most,
            isURL: json["format"]?.text == "url")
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
