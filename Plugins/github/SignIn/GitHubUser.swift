import Foundation

/// Who is signed in, which is no secret. The plugin keeps it in its data
/// folder, so that it is known whose sign-in it was when the Keychain does
/// not give that: the GitHub CLI's may then stand in, if it is the same user's.
struct GitHubUser: Codable, Equatable, Sendable {
    static let version = 1

    var version = Self.version
    var login: String
    /// GitHub's number for the user, which stays theirs when the login is
    /// given up and taken by another. Nil until GitHub has said it.
    var id: Int?
    /// GitHub no longer takes the sign-in, and this is who has to sign in again.
    var expired = false
}

/// The file `GitHubUser` is kept in.
struct GitHubUserFile: Sendable {
    static let name = "signed-in.json"

    /// Nil keeps nothing, for a plugin that was given no folder.
    let url: URL?

    init(folder: String) {
        url = folder.isEmpty ? nil : URL(fileURLWithPath: folder).appending(path: Self.name)
    }

    /// Nil when there is none, and for one that cannot be read or is a newer version's.
    func read() -> GitHubUser? {
        guard let url, let data = try? Data(contentsOf: url), let user = try? JSONDecoder().decode(GitHubUser.self, from: data),
            user.version <= GitHubUser.version
        else { return nil }
        return user
    }

    /// Nil removes it, whatever version wrote it: nobody is signed in then.
    /// A newer version's file is never written over.
    func write(_ user: GitHubUser?) {
        guard let url else { return }
        guard let user else {
            try? FileManager.default.removeItem(at: url)
            return
        }
        struct Version: Decodable { var version: Int }
        if let data = try? Data(contentsOf: url), let found = try? JSONDecoder().decode(Version.self, from: data),
            found.version > GitHubUser.version
        {
            return
        }
        guard let data = try? JSONEncoder().encode(user) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}
