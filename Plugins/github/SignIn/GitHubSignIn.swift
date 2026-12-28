import Foundation

/// A sign-in as the app keeps it in the Keychain for the plugin.
struct GitHubSignIn: Codable, Equatable, Sendable {
    static let version = 1

    var version = Self.version
    var login: String
    var scopes: [String]
    /// Nil once GitHub no longer takes it; the name is kept, to say who has to sign in again.
    var token: String?
    /// Nil for a token that does not expire.
    var expires: Date?
    /// Good for one renewal, which gives the next.
    var renewal: String?
}

/// The calls a sign-in takes. Knows nothing of where tokens are kept.
struct GitHubSignInCalls: Sendable {
    /// What a request is counted as, by what it is for.
    enum Purpose: String, Sendable {
        case signIn = "Signing in"
        case renewal = "Renewing the sign-in"
        case owner = "Verifying the sign-in"
        case signOut = "Signing out"
    }

    let app: GitHubApp
    let session: URLSession
    /// Hears of each request as it is sent, and whether it goes with the GitHub CLI's sign-in.
    let count: @Sendable (Purpose, _ isOther: Bool) -> Void

    init(
        app: GitHubApp, configuration: URLSessionConfiguration,
        count: @escaping @Sendable (Purpose, _ isOther: Bool) -> Void = { _, _ in }
    ) {
        self.app = app
        self.count = count
        session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }

    /// Nothing of a sign-in is left in a cache or a cookie.
    static var configuration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        return configuration
    }

    /// Tokens and secrets go where they were sent and nowhere else.
    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest
        ) async -> URLRequest? { nil }
    }

    struct Tokens: Equatable, Sendable {
        var token: String
        var scopes: [String]
        /// Seconds from now.
        var life: TimeInterval?
        var renewal: String?
    }

    func tokens(for code: String, returnedTo address: String, verifier: String) async throws -> Tokens {
        try await tokens([("code", code), ("redirect_uri", address), ("code_verifier", verifier)], for: .signIn)
    }

    /// Uses `renewal` up. Throws `.expired` when GitHub does not take it.
    func tokens(renewing renewal: String) async throws -> Tokens {
        try await tokens([("grant_type", "refresh_token"), ("refresh_token", renewal)], for: .renewal)
    }

    private func tokens(_ fields: [(String, String)], for purpose: Purpose) async throws -> Tokens {
        var request = URLRequest(url: app.site.appending(path: "login/oauth/access_token"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(GitHubApp.form([("client_id", app.id), ("client_secret", app.secret)] + fields).utf8)
        let (data, response) = try await send(request, for: purpose)

        struct Answer: Decodable {
            var access_token: String?
            var scope: String?
            var expires_in: Double?
            var refresh_token: String?
            var error: String?
            var error_description: String?
        }
        // GitHub says what went wrong with a status of 200.
        guard let answer = try? JSONDecoder().decode(Answer.self, from: data) else {
            throw response.statusCode == 200 ? AccountError.gitHub("something TTYrant does not understand.") : .unreachable
        }
        if let error = answer.error {
            throw error == "bad_refresh_token" ? AccountError.expired : .gitHub(answer.error_description ?? error)
        }
        guard response.statusCode == 200, let token = answer.access_token, !token.isEmpty else { throw AccountError.unreachable }
        return Tokens(
            token: token, scopes: Self.scopes(answer.scope ?? ""), life: answer.expires_in, renewal: answer.refresh_token)
    }

    /// Whose token it is and what it may do. Throws `.expired` when GitHub does not take it.
    /// `isOther` says that it is the GitHub CLI's. The id is GitHub's number for the user,
    /// which stays theirs when the login does not.
    func owner(of token: String, isOther: Bool = false) async throws -> (login: String, id: Int?, scopes: [String]?) {
        var request = URLRequest(url: app.api.appending(path: "user"))
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await send(request, for: .owner, isOther: isOther)
        if response.statusCode == 401 { throw AccountError.expired }
        struct User: Decodable {
            var login: String
            var id: Int?
        }
        guard response.statusCode == 200, let user = try? JSONDecoder().decode(User.self, from: data) else {
            throw AccountError.unreachable
        }
        return (user.login, user.id, response.value(forHTTPHeaderField: "X-OAuth-Scopes").map(Self.scopes))
    }

    /// Has GitHub forget a token. Not knowing whether it did is no reason to stop.
    func revoke(_ token: String) async {
        var request = URLRequest(url: app.api.appending(path: "applications/\(app.id)/token"))
        request.httpMethod = "DELETE"
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let name = Data("\(app.id):\(app.secret)".utf8).base64EncodedString()
        request.setValue("Basic \(name)", forHTTPHeaderField: "Authorization")
        request.httpBody = try? JSONEncoder().encode(["access_token": token])
        _ = try? await send(request, for: .signOut)
    }

    private func send(
        _ request: URLRequest, for purpose: Purpose, isOther: Bool = false
    ) async throws -> (Data, HTTPURLResponse) {
        count(purpose, isOther)
        do {
            let (data, response) = try await session.data(for: request)
            guard let response = response as? HTTPURLResponse else { throw AccountError.unreachable }
            return (data, response)
        } catch is CancellationError {
            throw AccountError.canceled
        } catch let error as URLError where error.code == .cancelled {
            throw AccountError.canceled
        } catch {
            throw AccountError.unreachable
        }
    }

    private static func scopes(_ text: String) -> [String] {
        text.split { $0 == "," || $0 == " " }.map(String.init)
    }
}
