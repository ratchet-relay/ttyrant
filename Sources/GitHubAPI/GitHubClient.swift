import Foundation

/// Asks GitHub's GraphQL API, as the user whose token it is given.
public struct GitHubClient: Sendable {
    private let api: URL
    private let session: URLSession
    private let token: @Sendable () async -> String?
    private let fallback: @Sendable () async -> String?

    /// `token` is asked at each request, as a renewed one ends the one before.
    /// `fallback` gives that of another sign-in, tried when an organization
    /// refuses the first, and only if both are the same user's.
    public init(
        api: URL = URL(string: "https://api.github.com")!, session: URLSession = GitHubClient.session,
        token: @escaping @Sendable () async -> String?, fallback: @escaping @Sendable () async -> String? = { nil }
    ) {
        self.api = api
        self.session = session
        self.token = token
        self.fallback = fallback
    }

    public static let session = URLSession(configuration: configuration)

    /// Keeps nothing on disk: answers have private code and issues in them.
    package static var configuration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 25
        return configuration
    }

    /// The `data` of the answer. Throws a `GitHubError`, or a
    /// `CancellationError`. With `takesPart`, what GitHub did give is taken
    /// when it held back the rest, such as from a search over many repositories.
    public func query<Answer: Decodable>(
        _ query: String, _ variables: [String: String] = [:], numbers: [String: Int] = [:], takesPart: Bool = false,
        as type: Answer.Type = Answer.self
    ) async throws -> Answer {
        let body = try JSONEncoder().encode(Question(query: query, texts: variables, numbers: numbers))
        let (reply, used): (Reply<Answer>, String) = try await ask(body)
        guard let error = reply.error else { return try reply.whole() }
        if case .refused = error, let other = try await second(body, insteadOf: used, as: type) {
            return try other.whole()
        }
        if takesPart, let answer = reply.answer { return answer }
        throw error
    }

    /// What GitHub answered: all that was asked for, a part of it with an error, or only the error.
    private struct Reply<Answer> {
        var answer: Answer?
        var error: GitHubError?

        func whole() throws -> Answer {
            guard error == nil, let answer else { throw error ?? .notUnderstood }
            return answer
        }
    }

    /// The reply, and the token it was given to.
    private func ask<Answer: Decodable>(_ body: Data) async throws -> (Reply<Answer>, String) {
        guard let first = await token() else { throw GitHubError.signedOut }
        let reply: Reply<Answer> = try await send(body, first)
        // It may have been renewed while this was on its way.
        guard reply.error == .signedOut, let second = await token(), second != first else { return (reply, first) }
        return (try await send(body, second), second)
    }

    /// What the other sign-in gets; nil when there is none, when it is not
    /// known to be the same user's, and when it does no better.
    private func second<Answer: Decodable>(
        _ body: Data, insteadOf refused: String, as type: Answer.Type
    ) async throws -> Reply<Answer>? {
        guard let other = await fallback(), other != refused else { return nil }
        async let ours = user(of: refused)
        async let theirs = user(of: other)
        guard let user = try await ours, try await theirs == user else { return nil }
        let reply: Reply<Answer>
        do {
            reply = try await send(body, other)
        } catch is GitHubError {
            return nil
        }
        // With access, that something is not there is an answer.
        return reply.error == nil || reply.error == .notFound ? reply : nil
    }

    /// Whose token it is; nil when that cannot be found out.
    private func user(of token: String) async throws -> String? {
        struct Answer: Decodable {
            struct Viewer: Decodable { var id: String }
            var viewer: Viewer
        }
        let body = try JSONEncoder().encode(Question(query: "{ viewer { id } }", texts: [:], numbers: [:]))
        do {
            let reply: Reply<Answer> = try await send(body, token)
            return reply.answer?.viewer.id
        } catch is GitHubError {
            return nil
        }
    }

    private struct Question: Encodable {
        var query: String
        var texts: [String: String]
        var numbers: [String: Int]

        enum Key: String, CodingKey { case query, variables }

        struct Name: CodingKey {
            var stringValue: String
            var intValue: Int? { nil }
            init(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { nil }
        }

        func encode(to encoder: any Encoder) throws {
            var fields = encoder.container(keyedBy: Key.self)
            try fields.encode(query, forKey: .query)
            var variables = fields.nestedContainer(keyedBy: Name.self, forKey: .variables)
            for (name, text) in texts { try variables.encode(text, forKey: Name(stringValue: name)) }
            for (name, number) in numbers { try variables.encode(number, forKey: Name(stringValue: name)) }
        }
    }

    private struct Problem: Decodable {
        var type: String?
        var message: String?
    }

    private struct Problems: Decodable {
        var errors: [Problem]?
        /// What GitHub says without an answer to the query.
        var message: String?
    }

    private struct Envelope<Answer: Decodable>: Decodable { var data: Answer }

    private func send<Answer: Decodable>(_ body: Data, _ token: String) async throws -> Reply<Answer> {
        var request = URLRequest(url: api.appending(path: "graphql"))
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let (data, response) = try await load(request)

        let app = response.value(forHTTPHeaderField: "X-OAuth-Client-Id")
        let problems = try? JSONDecoder().decode(Problems.self, from: data)
        guard response.statusCode == 200 else {
            return Reply(
                error: Self.error(status: response.statusCode, response, message: problems?.message ?? "", app: app))
        }
        let answer = try? JSONDecoder().decode(Envelope<Answer>.self, from: data).data
        let error = problems?.errors?.first.map { Self.error($0, app: app) }
        return Reply(answer: answer, error: error ?? (answer == nil ? .notUnderstood : nil))
    }

    private static func error(status: Int, _ response: HTTPURLResponse, message: String, app: String?) -> GitHubError {
        switch status {
        case 401: return .signedOut
        case 403, 429:
            if let refusal = GitHubRefusal(message: message, app: app) { return .refused(refusal) }
            let isLimit = status == 429 || response.value(forHTTPHeaderField: "Retry-After") != nil
                || response.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0"
                || message.localizedCaseInsensitiveContains("rate limit")
            return isLimit ? .limited : .other(message)
        case 500...: return .unreachable
        default: return .other(message)
        }
    }

    private static func error(_ problem: Problem, app: String?) -> GitHubError {
        let message = problem.message ?? ""
        if let refusal = GitHubRefusal(message: message, app: app) { return .refused(refusal) }
        switch problem.type {
        case "NOT_FOUND": return .notFound
        case let type? where type.hasPrefix("RATE_LIMIT"): return .limited
        default: return .other(message)
        }
    }

    private func load(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            let (data, response) = try await session.data(for: request)
            guard let response = response as? HTTPURLResponse else { throw GitHubError.unreachable }
            return (data, response)
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw GitHubError.unreachable
        }
    }
}
