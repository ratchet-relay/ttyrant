import Foundation

/// One part of what a connection is made of.
public struct ConnectionField: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case text
        /// A port: the only number there is so far.
        case number
        /// A password: never shown, never written to a plain file.
        case secret
        /// The path of a file, which may start with `~`.
        case file
        /// One of these. The first is what an empty field stands for.
        case choice([Choice])
    }

    public struct Choice: Equatable, Sendable {
        /// What `ConnectionSettings.values` holds; empty for the driver's default.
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

    /// The page of the connection dialog a field is on.
    public enum Section: String, CaseIterable, Sendable {
        case details
        case ssh
        case ssl

        /// The key in `ConnectionSettings.values` of the switch that turns the
        /// page on; nil for one that always is. Off, its fields are ignored.
        public var switchID: String? {
            switch self {
            // How to use SSL, or not to, is a field of the page itself.
            case .details, .ssl: nil
            case .ssh: "use-ssh"
            }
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

    /// The key in `ConnectionSettings.values`.
    public var id: String
    public var label: String
    public var kind: Kind
    /// What an empty field stands for, shown in gray.
    public var placeholder: String
    public var section: Section
    /// When it applies; nil is always.
    public var condition: Condition?
    /// Whether the form insists on a value.
    public var isRequired: Bool

    public init(
        id: String, label: String, kind: Kind = .text, placeholder: String = "", section: Section = .details,
        condition: Condition? = nil, isRequired: Bool = false
    ) {
        self.id = id
        self.label = label
        self.kind = kind
        self.placeholder = placeholder
        self.section = section
        self.condition = condition
        self.isRequired = isRequired
    }

    /// What is wrong with the field's value, for the user, or nil. A field
    /// that does not apply, or is on a page turned off, has no problem.
    public func problem(in settings: ConnectionSettings) -> String? {
        guard settings.isOn(section), settings.meets(condition) else { return nil }
        let value = (settings[id] ?? "").trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty else { return isRequired ? "\(label) is required." : nil }
        switch kind {
        case .number:
            return (UInt16(value) ?? 0) > 0 ? nil : "\(label) must be a number from 1 to 65535."
        case .file:
            var isFolder: ObjCBool = false
            let isThere = FileManager.default.fileExists(
                atPath: (value as NSString).expandingTildeInPath, isDirectory: &isFolder)
            return isThere && !isFolder.boolValue ? nil : "There is no file at this path."
        case .text, .secret, .choice:
            return nil
        }
    }

    /// The SSH page, the same for every database reached over a network: a
    /// driver adds these to its own. `DatabaseDriver.open` reads them, not the driver.
    public static let sshTunnel: [ConnectionField] = [
        ConnectionField(id: "ssh-host", label: "Host", section: .ssh, isRequired: true),
        ConnectionField(id: "ssh-port", label: "Port", kind: .number, placeholder: "22", section: .ssh),
        ConnectionField(id: "ssh-user", label: "User", placeholder: NSUserName(), section: .ssh),
        ConnectionField(
            id: "ssh-auth", label: "Authentication",
            kind: .choice([.init("agent", "SSH agent"), .init("key", "Identity file"), .init("password", "Password")]),
            section: .ssh),
        ConnectionField(
            id: "ssh-key", label: "Identity File", kind: .file, placeholder: "such as ~/.ssh/id_ed25519", section: .ssh,
            condition: .init("ssh-auth", in: ["key"]), isRequired: true),
        ConnectionField(
            id: "ssh-passphrase", label: "Passphrase", kind: .secret, placeholder: "none", section: .ssh,
            condition: .init("ssh-auth", in: ["key"])),
        ConnectionField(
            id: "ssh-password", label: "Password", kind: .secret, section: .ssh,
            condition: .init("ssh-auth", in: ["password"]), isRequired: true),
    ]
}

/// The values of a driver's connection fields, by field id. A field left
/// out or empty means the driver's own default, which may come from the
/// user's environment.
public struct ConnectionSettings: Equatable, Sendable {
    public var values: [String: String]
    /// The way to the server when it is through SSH: a driver connects to this
    /// port on 127.0.0.1, still checks certificates against `host`, and keeps
    /// the lease for as long as it is connected.
    public var tunnel: SSHTunnelLease?

    public init(_ values: [String: String] = [:]) {
        self.values = values
    }

    /// Throws when a tunnel is asked for and there is none, for a driver to
    /// call first: going straight to the server is not what the user chose.
    public func requireTunnelIfOn() throws {
        guard isOn(.ssh), tunnel == nil else { return }
        throw DatabaseError(kind: .connection, message: "The SSH tunnel is not open.")
    }

    /// The value, or nil when it is missing or empty.
    public subscript(field: String) -> String? {
        get { values[field].flatMap { $0.isEmpty ? nil : $0 } }
        set { values[field] = newValue }
    }

    /// The path in a file field, with a leading `~` written out: client
    /// libraries do not know it.
    public func path(_ field: String) -> String? {
        self[field].map { ($0 as NSString).expandingTildeInPath }
    }

    /// Whether a page's fields count.
    public func isOn(_ section: ConnectionField.Section) -> Bool {
        section.switchID.map { values[$0] == "true" } ?? true
    }

    public mutating func setOn(_ section: ConnectionField.Section, _ isOn: Bool) {
        guard let id = section.switchID else { return }
        values[id] = isOn ? "true" : nil
    }

    /// Whether a field applies, with what the others say.
    public func meets(_ condition: ConnectionField.Condition?) -> Bool {
        guard let condition else { return true }
        return condition.values.contains(self[condition.field] ?? "")
    }
}
