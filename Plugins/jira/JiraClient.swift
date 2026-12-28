import Foundation
import PluginKit

/// Asks Jira Cloud's REST API, as the user whose token it is given.
///
/// A token without scopes works at the site's own address, one with scopes
/// only at `api.atlassian.com`. Which kind it is shows by where `/myself`
/// answers, and that place is kept.
actor JiraClient {
    /// Where a sign-in works, and whose it is.
    struct Route: Equatable, Sendable {
        var base: URL
        var hasScopes: Bool
        var user: String
    }

    /// One for the whole plugin, so that each sign-in is checked once.
    static let shared = JiraClient(counter: Jira.counter)

    private let session: URLSession
    private let clock: @Sendable () -> Date
    private var routes: [JiraSignIn: Route] = [:]
    private var refusals: [JiraSignIn: (error: JiraError, at: Date)] = [:]
    private var checks: [JiraSignIn: Task<Route, any Error>] = [:]
    /// Until when Jira wants to be left alone, by the sign-in it said so to.
    private var pauses: [JiraSignIn: Date] = [:]
    private let counter: RequestCounter?

    /// How long a sign-in that was refused is not tried again unasked:
    /// Atlassian locks out who fails too often.
    static let refusalTime: TimeInterval = 10 * 60

    init(
        session: URLSession = JiraClient.session, counter: RequestCounter? = nil,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.counter = counter
        self.session = session
        self.clock = clock
    }

    static let session = URLSession(configuration: configuration)

    /// Keeps nothing on disk, and no cookie: one could still be good when the token no longer is.
    static var configuration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 25
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        return configuration
    }

    // MARK: Asking

    /// The answer to a GET. Throws a `JiraError` or a `CancellationError`.
    func get<Answer: Decodable & Sendable>(
        _ path: [String], _ query: [String: String] = [:], as signIn: JiraSignIn, for purpose: String = JiraClient.tickets,
        _ type: Answer.Type = Answer.self
    ) async throws -> Answer {
        let route = try await route(for: signIn)
        let (data, status) = try await load(Self.url(route.base, path, query), signIn, for: purpose)
        switch status {
        case 200:
            guard let answer = try? JSONDecoder().decode(Answer.self, from: data) else { throw JiraError.notUnderstood }
            return answer
        case 401, 404: throw try await refusal(status, of: signIn)
        default: throw Self.error(status, data)
        }
    }

    /// Asks for a change with a POST, once. False when no answer came, or
    /// none that says what Jira did: the change may have been made. What is
    /// thrown says that it was not.
    func post(_ path: [String], _ body: JSON, as signIn: JiraSignIn) async throws -> Bool {
        let route = try await route(for: signIn)
        let data: Data
        let status: Int
        do {
            (data, status) = try await load(Self.url(route.base, path), signIn, for: Self.tickets, sending: body)
        } catch JiraError.unreachable {
            return false
        }
        switch status {
        case 200..<300: return true
        case 401, 404: throw try await refusal(status, of: signIn)
        case 500...: return false
        default: throw Self.error(status, data)
        }
    }

    /// What a 401 or a 404 means. With a bad token Jira says that nothing is
    /// there, so that is believed only of a good one.
    private func refusal(_ status: Int, of signIn: JiraSignIn) async throws -> JiraError {
        let now = try await check(signIn)
        guard status == 401 else { return .notFound }
        return now.hasScopes ? .missingScopes : .notAllowed
    }

    /// Where the sign-in works, from what is known when it is.
    private func route(for signIn: JiraSignIn) async throws -> Route {
        if let route = routes[signIn] { return route }
        if let refusal = refusals[signIn], clock().timeIntervalSince(refusal.at) < Self.refusalTime { throw refusal.error }
        return try await check(signIn)
    }

    // MARK: Checking the sign-in

    /// Finds out from Jira where the sign-in works now.
    @discardableResult
    func check(_ signIn: JiraSignIn) async throws -> Route {
        // On its own, so that a canceled call does not take it from the others.
        let task = checks[signIn] ?? Task { try await findRoute(signIn) }
        checks[signIn] = task
        let result = await task.result
        if checks[signIn] == task { checks[signIn] = nil }
        switch result {
        case .success(let route):
            routes[signIn] = route
            refusals[signIn] = nil
        case .failure(let error):
            if let error = error as? JiraError, error.isFinal {
                routes[signIn] = nil
                refusals[signIn] = (error, clock())
            }
        }
        try Task.checkCancellation()
        return try result.get()
    }

    private func findRoute(_ signIn: JiraSignIn) async throws -> Route {
        guard let site = URL(string: "https://\(signIn.site)") else { throw JiraError.noSite(signIn.site) }
        // Without the token: it goes to no address that is not known to be a Jira Cloud site.
        let cloud = try await cloudID(at: site)
        guard cloud != nil || signIn.isAtlassians else { throw JiraError.noSite(signIn.site) }

        let (data, status) = try await load(Self.url(Self.api(at: site), ["myself"]), signIn, for: Self.checking)
        if status == 200, let route = try? Self.route(data, Self.api(at: site), hasScopes: false) { return route }
        guard let cloud else {
            switch status {
            case 401: throw JiraError.refused
            case 403, 429, 500...: throw Self.error(status, data)
            // A web page, which Atlassian has at every address without a site.
            default: throw JiraError.noSite(signIn.site)
            }
        }
        guard [200, 401, 403, 404].contains(status) else { throw Self.error(status, data) }

        let base = Self.api(at: URL(string: "https://api.atlassian.com/ex/jira/\(cloud)")!)
        let (answer, second) = try await load(Self.url(base, ["myself"]), signIn, for: Self.checking)
        switch second {
        case 200: return try Self.route(answer, base, hasScopes: true)
        case 401:
            let says = String(decoding: answer.prefix(1000), as: UTF8.self)
            throw says.localizedCaseInsensitiveContains("scope") ? JiraError.missingScopes : .refused
        case 404: throw JiraError.refused
        default: throw Self.error(second, answer)
        }
    }

    /// The site's id, which it tells anyone. Atlassian does not document this
    /// address, so that it does not answer proves nothing.
    private func cloudID(at site: URL) async throws -> String? {
        struct Tenant: Decodable { var cloudId: String }
        let (data, status) = try await load(site.appending(path: "_edge/tenant_info"), nil, for: Self.checking)
        guard status == 200, let id = try? JSONDecoder().decode(Tenant.self, from: data).cloudId,
            UUID(uuidString: id) != nil
        else { return nil }
        return id
    }

    private static func route(_ data: Data, _ base: URL, hasScopes: Bool) throws -> Route {
        struct User: Decodable { var displayName: String? }
        guard let user = try? JSONDecoder().decode(User.self, from: data) else { throw JiraError.notUnderstood }
        return Route(base: base, hasScopes: hasScopes, user: user.displayName ?? "")
    }

    // MARK: Requests

    /// What finding out where a sign-in works counts as.
    static let tickets = "Reading and changing tickets"
    private static let checking = "Verifying the sign-in"

    private static func api(at root: URL) -> URL { root.appending(path: "rest/api/3") }

    private static func url(_ base: URL, _ path: [String], _ query: [String: String] = [:]) -> URL {
        var url = base
        for part in path { url.append(component: part) }
        guard !query.isEmpty else { return url }
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        parts.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        // A plus is left as it is, and servers read it as a space.
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return parts.url!
    }

    private static func error(_ status: Int, _ data: Data) -> JiraError {
        struct Problem: Decodable {
            var errorMessages: [String]?
            var message: String?
            /// By field, which is how Jira refuses a comment or a move.
            var errors: [String: String]?
        }
        switch status {
        case 403: return .notAllowed
        case 429: return .limited(nil)
        case 500...: return .unreachable
        default:
            let problem = try? JSONDecoder().decode(Problem.self, from: data)
            let ofField = problem?.errors?.min { $0.key < $1.key }?.value
            guard let words = problem?.errorMessages?.first ?? problem?.message ?? ofField, !words.isEmpty else {
                return .notUnderstood
            }
            return .other(String(words.prefix(300)))
        }
    }

    private func load(_ url: URL, _ signIn: JiraSignIn?, for purpose: String, sending body: JSON? = nil) async throws -> (Data, Int) {
        if let signIn, let pause = pauses[signIn] {
            let left = pause.timeIntervalSince(clock())
            guard left <= 0 else { throw JiraError.limited(left) }
            pauses[signIn] = nil
        }
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONEncoder().encode(body)
        }
        if let signIn { request.setValue(signIn.authorization, forHTTPHeaderField: "Authorization") }
        // A canceled one is not sent.
        try Task.checkCancellation()
        counter?.count(purpose)
        do {
            let (data, response) = try await session.data(for: request, delegate: StaysPut())
            guard let response = response as? HTTPURLResponse else { throw JiraError.unreachable }
            if response.statusCode == 429, let signIn,
                let seconds = response.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init), seconds > 0
            {
                pauses[signIn] = clock() + seconds
                throw JiraError.limited(seconds)
            }
            return (data, response.statusCode)
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as JiraError {
            throw error
        } catch {
            throw JiraError.unreachable
        }
    }

    /// Follows no redirect, which could take the token to another address.
    private final class StaysPut: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest
        ) async -> URLRequest? { nil }
    }
}
