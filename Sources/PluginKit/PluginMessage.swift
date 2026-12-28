import Foundation

/// The version of the plugin API. It goes up only for a change that breaks
/// plugins; a new method or capability does not raise it.
public enum PluginAPI {
    public static let version = 1
    /// The versions this build can talk to.
    public static let supported = 1...1
}

/// One JSON-RPC 2.0 message. Each is a line of its own.
///
/// The app asks and the plugin answers, in any order. A plugin can ask the
/// app too, with ids of its own, which never mix with the app's:
/// - `secret/keep`, with a `field` and its `value`, to have a secret of its own kept; without a value it is
///   removed. Only a `kept` field of the account in its own manifest: a secret the user types in is the
///   user's alone to write. Answered once it is written, or with why it was not. Saves are applied in the
///   order the app received them, and the plugin is not sent its settings for one: once it has had a
///   field kept, that field is no longer `unreadable`
/// - `page/open`, with a `url`, to have a page opened in the browser: `https`, on a host its manifest lists
///   under `pages`, and only once while a button of its own that the user pressed is being handled.
///   Answered with whether it `opened`
///
/// Some messages have no answer. From the plugin:
/// - `stream`, with part of a result
/// - `update`, with news of a `role` it has: see `PluginUpdate`. A plugin with `tickets` has to send these
///   for the tickets the context says are on screen, as the app does not read them again: see `TicketUpdate`.
///   The role `usage` needs no place in the manifest: see `PluginUsage`
/// - `refused`, when an `account` was kept out of something, with the `refusal`
/// - `accounts`, to be told of its accounts as they are now: a token may have run out
///
/// And from the app:
/// - `cancel`
/// - `settings`, with all of the plugin's `settings` when one was changed, and the secret fields that are
///   `unreadable`: the Keychain did not let the app read them, which is not the same as there being none
/// - `accounts`, with all of its accounts when a token was renewed or the user signed in or out, and when the plugin asks
/// - `event`, when something happened that its manifest lists: see `PluginEvent`
/// - `context`, to those that list events or provide `pulls` or `tickets`, after the greeting and when it changed: see `PluginContext`
///
/// A canceled call is still answered, with
/// `canceledCode` unless it was done by then. The end of its input tells a
/// plugin to stop. It gets no answers after that, but what it asks to have
/// kept is still kept until its process is gone, unless the app is quitting.
public struct PluginMessage: Codable, Equatable, Sendable {
    public struct Failure: Codable, Equatable, Sendable {
        public var code: Int
        public var message: String

        public init(code: Int, message: String) {
            self.code = code
            self.message = message
        }
    }

    public static let initialize = "initialize"
    public static let cancel = "cancel"
    public static let stream = "stream"
    public static let settings = "settings"
    public static let accounts = "accounts"
    public static let refused = "refused"
    public static let event = "event"
    public static let context = "context"
    public static let update = "update"
    public static let keepSecret = "secret/keep"
    public static let openPage = "page/open"

    public static let methodNotFoundCode = -32601
    public static let internalErrorCode = -32603
    public static let canceledCode = -32800
    public static let invalidParamsCode = -32602
    /// The app does not do what was asked: not for this plugin, or not now.
    public static let notAllowedCode = -32001
    /// The app tried and could not, as when the Keychain refuses a write.
    public static let failedCode = -32002

    public var jsonrpc = "2.0"
    public var id: Int?
    public var method: String?
    public var params: JSON?
    public var result: JSON?
    public var error: Failure?

    public static func request(_ id: Int, _ method: String, _ params: JSON) -> PluginMessage {
        PluginMessage(id: id, method: method, params: params)
    }

    public static func notification(_ method: String, _ params: JSON) -> PluginMessage {
        PluginMessage(method: method, params: params)
    }

    public static func answer(_ id: Int, _ result: JSON) -> PluginMessage {
        PluginMessage(id: id, result: result)
    }

    public static func failure(_ id: Int, _ error: Failure) -> PluginMessage {
        PluginMessage(id: id, error: error)
    }

    /// Nil when the line is not a message.
    public init?(line: Data) {
        guard let message = try? JSONDecoder().decode(PluginMessage.self, from: line), message.jsonrpc == "2.0" else {
            return nil
        }
        self = message
    }

    private init(id: Int? = nil, method: String? = nil, params: JSON? = nil, result: JSON? = nil, error: Failure? = nil) {
        self.id = id
        self.method = method
        self.params = params
        self.result = result
        self.error = error
    }

    /// The message as a line. JSON escapes the line breaks in its strings,
    /// so the only one is at the end.
    public func line() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        return try encoder.encode(self) + Data("\n".utf8)
    }
}

/// What the app says first.
public struct PluginGreeting: Codable, Equatable, Sendable {
    public var api: Int
    /// The app's version.
    public var app: String
    /// Where the plugin may keep files of its own.
    public var dataFolder: String
    /// What the user set, by the ids in the plugin's manifest. A setting that
    /// is empty, or does not apply, is left out.
    public var settings: [String: JSON]
    /// The accounts of the app's that the plugin's manifest asks for, by
    /// name, each with its `token`. One the user is not signed in to is left
    /// out. There can be a `fallbackToken` too, of another sign-in on this
    /// Mac, for when the first is refused. It may be another user's: a plugin
    /// must find out that it is not before it uses it.
    public var accounts: [String: JSON]
    /// The secret fields the Keychain did not let the app read, which are
    /// left out of `settings` like those that are not set. Nil when there are none.
    public var unreadable: [String]?

    public init(
        api: Int, app: String, dataFolder: String, settings: PluginSettingValues = .init(), accounts: [String: JSON] = [:]
    ) {
        self.api = api
        self.app = app
        self.dataFolder = dataFolder
        self.settings = settings.values
        self.accounts = accounts
        unreadable = settings.unreadable.isEmpty ? nil : settings.unreadable
    }
}

/// What a plugin is given of its settings, in the greeting and in each `settings` message.
public struct PluginSettingValues: Codable, Equatable, Sendable {
    /// What the user set, by the ids in the plugin's manifest.
    public var values: [String: JSON]
    /// The secret fields that could not be read, by their ids, in order.
    public var unreadable: [String]

    public init(_ values: [String: JSON] = [:], unreadable: [String] = []) {
        self.values = values
        self.unreadable = unreadable.sorted()
    }

    private enum CodingKeys: String, CodingKey {
        case values = "settings"
        case unreadable
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        values = try container.decodeIfPresent([String: JSON].self, forKey: .values) ?? [:]
        unreadable = try container.decodeIfPresent([String].self, forKey: .unreadable) ?? []
    }
}

/// What the plugin answers to the greeting.
public struct PluginIntroduction: Codable, Equatable, Sendable {
    public var api: Int
    public var id: String
    public var version: String

    public init(api: Int, id: String, version: String) {
        self.api = api
        self.id = id
        self.version = version
    }
}
