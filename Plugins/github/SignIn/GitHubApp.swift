import Foundation

/// TTYrant as GitHub knows it: the OAuth app users approve.
struct GitHubApp: Equatable, Sendable {
    /// Reads private repositories. GitHub has no scope that does only that: this one can write too.
    static let scope = "repo"

    /// Shown in the browser's address bar at every sign-in, so no secret.
    var id: String
    /// GitHub wants one from a desktop app too, where it cannot be kept
    /// secret. PKCE is what protects a sign-in. Kept out of the source, and
    /// empty in a build that was not given it.
    var secret: String
    /// Where users sign in, and where tokens come from.
    var site: URL
    var api: URL

    init(
        id: String, secret: String, site: URL = URL(string: "https://github.com")!,
        api: URL = URL(string: "https://api.github.com")!
    ) {
        self.id = id
        self.secret = secret
        self.site = site
        self.api = api
    }

    /// The secret is in a file in the plugin's folder, which is where the app starts it. A build
    /// without that file cannot sign anybody in.
    static let standard = GitHubApp(
        id: "Ov23liP5wV0RipVlfsd1",
        secret: ClientFile.secret(in: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)))

    /// Whether this build can sign anybody in.
    var canSignIn: Bool { !secret.isEmpty }

    /// Where the user sees, and can end, what TTYrant may do.
    var reviewPage: URL { site.appending(path: "settings/connections/applications/\(id)") }

    /// The page on which the user approves TTYrant.
    func approvalPage(returningTo address: String, state: String, challenge: String) -> URL {
        var parts = URLComponents(url: site.appending(path: "login/oauth/authorize"), resolvingAgainstBaseURL: false)!
        parts.percentEncodedQuery = Self.form([
            ("client_id", id),
            ("redirect_uri", address),
            // `offline_access` asks for a token that expires, with one to renew it by.
            ("scope", "\(Self.scope) offline_access"),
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
