import Foundation

/// TTYrant as GitHub knows it: the OAuth app users approve.
public struct GitHubApp: Equatable, Sendable {
    /// What the user lets TTYrant reach.
    public enum Reach: String, Codable, CaseIterable, Sendable {
        /// GitHub has no scope that only reads private repositories: this one can write too.
        case allRepositories = "repo"
        case publicRepositories = "public_repo"
    }

    /// Shown in the browser's address bar at every sign-in, so no secret.
    public var id: String
    /// GitHub wants one from a desktop app too, where it cannot be kept
    /// secret. PKCE is what protects a sign-in. Kept out of the source, and
    /// empty in a build that was not given it.
    public var secret: String
    /// Where users sign in, and where tokens come from.
    public var site: URL
    public var api: URL

    public init(
        id: String, secret: String, site: URL = URL(string: "https://github.com")!,
        api: URL = URL(string: "https://api.github.com")!
    ) {
        self.id = id
        self.secret = secret
        self.site = site
        self.api = api
    }

    public static let secretKey = "TTYrantGitHubClientSecret"

    /// A release has the secret in its Info.plist, from `Tools/release.sh`.
    /// A debug build takes it from the environment.
    public static let standard: GitHubApp = {
        var secret = Bundle.main.object(forInfoDictionaryKey: secretKey) as? String ?? ""
        #if DEBUG
        if secret.isEmpty { secret = ProcessInfo.processInfo.environment["TTYRANT_GITHUB_CLIENT_SECRET"] ?? "" }
        #endif
        return GitHubApp(id: "Ov23liP5wV0RipVlfsd1", secret: secret)
    }()

    /// Whether this build can sign anybody in.
    public var canSignIn: Bool { !secret.isEmpty }

    /// Where the user sees, and can end, what TTYrant may do.
    public var reviewPage: URL { site.appending(path: "settings/connections/applications/\(id)") }

    /// The page on which the user approves TTYrant.
    func approvalPage(for reach: Reach, returningTo address: String, state: String, challenge: String) -> URL {
        var parts = URLComponents(url: site.appending(path: "login/oauth/authorize"), resolvingAgainstBaseURL: false)!
        parts.percentEncodedQuery = Self.form([
            ("client_id", id),
            ("redirect_uri", address),
            // `offline_access` asks for a token that expires, with one to renew it by.
            ("scope", "\(reach.rawValue) offline_access"),
            ("state", state),
            ("code_challenge", challenge),
            ("code_challenge_method", "S256"),
            ("prompt", "select_account"),
        ])
        return parts.url!
    }

    static func form(_ fields: [(String, String)]) -> String {
        var plain = CharacterSet(charactersIn: "a"..."z")
        plain.insert(charactersIn: "A"..."Z")
        plain.insert(charactersIn: "0"..."9")
        plain.insert(charactersIn: "-._~")
        return fields.map { name, value in
            "\(name)=\(value.addingPercentEncoding(withAllowedCharacters: plain) ?? "")"
        }.joined(separator: "&")
    }
}
