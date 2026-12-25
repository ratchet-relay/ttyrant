import Dispatch

/// The secrets read so far, kept in memory until the app quits, so macOS asks
/// about each one once at most. The store behind it may put up a prompt and
/// wait for the answer, so it is never called on the main thread.
@MainActor
final class SecretCache {
    private let store: SecretStore
    /// By account. A nil value is a secret known not to be there; one whose
    /// read was refused is missing, and is read again when next needed.
    private var known: [String: String?] = [:]
    private var reads: [String: (number: Int, task: Task<String?, any Error>)] = [:]
    private var lastRead = 0
    /// One at a time, so there is never more than one prompt.
    private let reading = DispatchQueue(label: "com.ttyrant.secrets.read", qos: .userInitiated)
    /// Apart from the reads, so a save does not wait for a prompt.
    private let writing = DispatchQueue(label: "com.ttyrant.secrets.write", qos: .userInitiated)

    init(_ store: SecretStore) {
        self.store = store
    }

    /// Nil when there is none; throws when it could not be read.
    func secret(_ account: String) async throws -> String? {
        if let value = known[account] { return value }
        if let read = reads[account] { return try await read.task.value }
        lastRead += 1
        let number = lastRead
        let task = Task { [store, reading] in
            let result: Result<String?, any Error> = await withCheckedContinuation { done in
                reading.async { done.resume(returning: Result { try store.secret(account) }) }
            }
            // Saved or removed since: what was read is out of date.
            guard reads[account]?.number == number else { return try await secret(account) }
            reads[account] = nil
            let value = try result.get()
            known.updateValue(value, forKey: account)
            return value
        }
        reads[account] = (number, task)
        return try await task.value
    }

    /// Nil or empty removes it. False when it is known to be that already;
    /// it is written all the same, which makes the entry this app's own.
    @discardableResult
    func set(_ value: String?, for account: String) -> Bool {
        let value = value.flatMap { $0.isEmpty ? nil : $0 }
        let isNew = known[account] != .some(value)
        known.updateValue(value, forKey: account)
        reads[account] = nil
        writing.async { [store] in try? store.setSecret(value, for: account) }
        return isNew
    }

    /// As `set`, but waits for it to be written, and throws when it was not.
    func write(_ value: String?, for account: String) async throws -> Bool {
        let value = value.flatMap { $0.isEmpty ? nil : $0 }
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
            writing.async { [store] in done.resume(with: Result { try store.setSecret(value, for: account) }) }
        }
        let isNew = known[account] != .some(value)
        known.updateValue(value, forKey: account)
        reads[account] = nil
        return isNew
    }

    /// Forgets what is in memory, not what is stored.
    func forget(where isGone: (String) -> Bool) {
        known = known.filter { !isGone($0.key) }
        reads = reads.filter { !isGone($0.key) }
    }

    /// Waits for what was set to be written, but not for long: the app may
    /// be quitting, and must not hang on a prompt.
    func flush() {
        let isWritten = DispatchSemaphore(value: 0)
        writing.async { isWritten.signal() }
        _ = isWritten.wait(timeout: .now() + 2)
    }
}
