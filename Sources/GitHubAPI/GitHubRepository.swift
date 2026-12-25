import Foundation

/// A repository on github.com.
public struct GitHubRepository: Equatable, Sendable {
    public var owner: String
    public var name: String

    public init(owner: String, name: String) {
        self.owner = owner
        self.name = name
    }

    /// Nil when the remote is not on github.com.
    public init?(remote: String) {
        let form = /(?:[a-z+]+:\/\/)?(?:[^@\/]+@)?(?:www\.|ssh\.)?github\.com(?::[0-9]+\/|[:\/])\/?([a-z0-9-]+)\/([a-z0-9._-]+?)(?:\.git)?\/?/
        guard let match = remote.trimmingCharacters(in: .whitespacesAndNewlines).wholeMatch(of: form.ignoresCase()) else {
            return nil
        }
        self.init(owner: String(match.1), name: String(match.2))
    }
}
