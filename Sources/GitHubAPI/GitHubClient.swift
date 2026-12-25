import Foundation

/// Asks GitHub's GraphQL API, as the user whose token it is given.
public struct GitHubClient: Sendable {
    private let api: URL
    private let session: URLSession
    private let token: @Sendable () -> String?

    /// `token` is asked at each request, as a renewed one ends the one before.
    public init(
        api: URL = URL(string: "https://api.github.com")!, session: URLSession = GitHubClient.session,
        token: @escaping @Sendable () -> String?
    ) {
        self.api = api
        self.session = session
        self.token = token
    }

    public static let session = URLSession(configuration: configuration)

    /// Keeps nothing on disk: answers have private code and issues in them.
    static var configuration: URLSessionConfiguration {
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
        guard let first = token() else { throw GitHubError.signedOut }
        let body = try JSONEncoder().encode(Question(query: query, texts: variables, numbers: numbers))
        do {
            return try await send(body, first, takesPart)
        } catch GitHubError.signedOut {
            // It may have been renewed while this was on its way.
            guard let second = token(), second != first else { throw GitHubError.signedOut }
            return try await send(body, second, takesPart)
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

    private func send<Answer: Decodable>(_ body: Data, _ token: String, _ takesPart: Bool) async throws -> Answer {
        var request = URLRequest(url: api.appending(path: "graphql"))
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let (data, response) = try await load(request)

        let app = response.value(forHTTPHeaderField: "X-OAuth-Client-Id")
        let problems = try? JSONDecoder().decode(Problems.self, from: data)
        guard response.statusCode == 200 else {
            throw Self.error(status: response.statusCode, response, message: problems?.message ?? "", app: app)
        }
        let answer = try? JSONDecoder().decode(Envelope<Answer>.self, from: data).data
        if let first = problems?.errors?.first {
            if takesPart, let answer { return answer }
            throw Self.error(first, app: app)
        }
        guard let answer else { throw GitHubError.other("GitHub answered something TTYrant does not understand.") }
        return answer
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
