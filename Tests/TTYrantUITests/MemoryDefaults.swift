import Foundation

/// Defaults that are gone with the test. A named suite is not: after
/// `removePersistentDomain` an empty property list stays in ~/Library/Preferences,
/// one for every run of the test.
///
/// The typed calls, such as `bool(forKey:)` and `set(_:forKey:)` of a number, end in these three.
final class MemoryDefaults: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Any] = [:]

    override func object(forKey key: String) -> Any? {
        lock.withLock { values[key] }
    }

    override func set(_ value: Any?, forKey key: String) {
        lock.withLock { values[key] = value }
    }

    override func removeObject(forKey key: String) {
        lock.withLock { values[key] = nil }
    }
}
