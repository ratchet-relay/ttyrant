import Foundation

/// What a plugin has asked of its platform: the content of a `PluginUpdate`
/// with the role `usage`, which any plugin may send. Always whole. The app
/// shows it on the plugin's page in Settings.
public struct PluginUsage: Codable, Equatable, Sendable {
    /// What some of the requests were for.
    public struct Purpose: Codable, Equatable, Sendable {
        public var name: String
        public var count: Int

        public init(name: String, count: Int) {
            self.name = name
            self.count = count
        }
    }

    /// What the platform says is left of what it lets be asked.
    public struct Quota: Codable, Equatable, Sendable {
        public var limit: Int
        public var remaining: Int
        /// When it starts over, in seconds since 1970.
        public var resets: Double
        /// What it counts, such as "points".
        public var unit: String

        public init(limit: Int, remaining: Int, resets: Date, unit: String) {
            self.limit = limit
            self.remaining = remaining
            self.resets = resets.timeIntervalSince1970
            self.unit = unit
        }
    }

    /// A sign-in whose requests count apart from the others'.
    public struct Account: Codable, Equatable, Sendable {
        public var name: String
        /// Its requests in the last hour.
        public var lastHour: Int
        /// Nil when the platform has not said.
        public var quota: Quota?

        public init(name: String, lastHour: Int, quota: Quota? = nil) {
            self.name = name
            self.lastHour = lastHour
            self.quota = quota
        }
    }

    public static let role = "usage"

    /// When the plugin started, in seconds since 1970.
    public var started: Double
    public var sinceStart: Int
    public var lastHour: Int
    /// What those of the last hour were for.
    public var purposes: [Purpose]
    public var accounts: [Account]
    /// Until when the plugin asks for nothing by itself, as the user's own limit is reached.
    public var pausedUntil: Double?

    public init(
        started: Date, sinceStart: Int = 0, lastHour: Int = 0, purposes: [Purpose] = [], accounts: [Account] = [],
        pausedUntil: Date? = nil
    ) {
        self.started = started.timeIntervalSince1970
        self.sinceStart = sinceStart
        self.lastHour = lastHour
        self.purposes = purposes
        self.accounts = accounts
        self.pausedUntil = pausedUntil?.timeIntervalSince1970
    }
}
