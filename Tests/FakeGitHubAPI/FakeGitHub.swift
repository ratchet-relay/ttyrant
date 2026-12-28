import Foundation
import os

import GitHubAPI

/// Stands in for GitHub's API, at an address of its own for each test.
package final class FakeGitHub: Sendable {
    package struct Reply: Sendable {
        var status: Int
        var headers: [String: String]
        var body: String
        var isOffline: Bool
        /// Never answers.
        var hangs: Bool

        package init(
            status: Int = 200, headers: [String: String] = [:], body: String = "", isOffline: Bool = false, hangs: Bool = false
        ) {
            self.status = status
            self.headers = headers
            self.body = body
            self.isOffline = isOffline
            self.hangs = hangs
        }

        /// What GitHub says of a query with a fragment that nothing in it uses.
        fileprivate init(unusedFragment name: String) {
            self.init(body: #"{"errors":[{"message":"Fragment \#(name) was defined, but not used"}]}"#)
        }
    }

    package struct Request: Sendable {
        package var path: String
        package var token: String?
        package var body: String

        package var variables: [String: String] {
            let fields = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any]
            return (fields?["variables"] as? [String: Any] ?? [:]).mapValues { "\($0)" }
        }

        fileprivate var unusedFragment: String? {
            let fields = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any]
            guard let query = fields?["query"] as? String else { return nil }
            return query.matches(of: /fragment ([A-Za-z]+) on/).map { String($0.1) }.first { !query.contains("...\($0)") }
        }

        /// The variables of each part of a batch, by their names in the part;
        /// none for a query that is not one.
        package var parts: [[String: String]] {
            var parts: [Int: [String: String]] = [:]
            for (name, value) in variables {
                let index = name.reversed().prefix { $0.isNumber }.count
                guard let part = Int(name.suffix(index)) else { continue }
                parts[part, default: [:]][String(name.dropLast(index))] = value
            }
            return parts.sorted { $0.key < $1.key }.map(\.value)
        }
    }

    private static let all = OSAllocatedUnfairLock<[String: FakeGitHub]>(initialState: [:])
    private let host = "github-\(UUID().uuidString.lowercased()).test"
    private let answer: @Sendable (Request) -> Reply
    private let seen = OSAllocatedUnfairLock(initialState: [Request]())

    package init(_ answer: @escaping @Sendable (Request) -> Reply) {
        self.answer = answer
        Self.all.withLock { $0[host] = self }
    }

    package convenience init(_ body: String, status: Int = 200, headers: [String: String] = [:]) {
        self.init { _ in Reply(status: status, headers: headers, body: body) }
    }

    /// Answers questions about pull requests with what `pull` gives, a
    /// `pull(…)`: by number, or by branch, which can have several. It is
    /// asked for each part of a batch, with the part's variables.
    package convenience init(pulls: @escaping @Sendable ([String: String]) -> [String]) {
        self.init { request in
            Self.batch(request) { variables in
                let found = pulls(variables)
                guard let number = variables["number"] else {
                    return "{\"defaultBranchRef\":{\"name\":\"main\"},\"pullRequests\":{\"nodes\":[\(found.joined(separator: ","))]}}"
                }
                let one = found.first { $0.contains("\"number\":\(number),") } ?? found.first
                return "{\"pullRequest\":\(one ?? "null")}"
            }
        }
    }

    /// Answers a batch with a repository for each part, by its variables.
    package static func batch(_ request: Request, errors: String = "", _ repository: ([String: String]) -> String) -> Reply {
        let parts = request.parts.enumerated().map { "\"p\($0.offset)\":\(repository($0.element))" }
        return Reply(body: "{\"data\":{\(parts.joined(separator: ","))}\(errors)}")
    }

    /// A pull request as GitHub gives it. `fields` are JSON, and take the place of the usual ones.
    package static func pull(
        _ number: Int = 7, _ state: String = "OPEN", in repository: String = "o/r", title: String = "T",
        with fields: [String: String] = [:]
    ) -> String {
        let usual = [
            "id": "\"PR_\(number)\"", "number": "\(number)", "title": "\"\(title)\"", "state": "\"\(state)\"",
            "url": "\"https://github.com/\(repository)/pull/\(number)\"", "isDraft": "false", "isCrossRepository": "false",
            "isInMergeQueue": "false",
        ]
        let all = usual.merging(fields) { $1 }
        return "{" + all.sorted { $0.key < $1.key }.map { "\"\($0.key)\":\($0.value)" }.joined(separator: ",") + "}"
    }

    package var requests: [Request] { seen.withLock { $0 } }

    package func client(
        fallback: String? = nil, budget: GitHubBudget? = nil, token: @escaping @Sendable () -> String? = { "token" },
        onRefused: @escaping @Sendable (GitHubRefusal) -> Void = { _ in }, log: (any GitHubRequestLog)? = nil
    ) -> GitHubClient {
        let configuration = GitHubClient.configuration
        configuration.protocolClasses = [Wire.self]
        return GitHubClient(
            api: URL(string: "https://\(host)")!, session: URLSession(configuration: configuration), token: token,
            fallback: { fallback }, budget: budget, onRefused: onRefused, log: log)
    }

    private final class Wire: URLProtocol, @unchecked Sendable {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}

        override func startLoading() {
            guard let url = request.url, let host = url.host(), let gitHub = FakeGitHub.all.withLock({ $0[host] }) else {
                client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
                return
            }
            let asked = Request(
                path: url.path(),
                token: request.value(forHTTPHeaderField: "Authorization")?.replacingOccurrences(of: "Bearer ", with: ""),
                body: String(decoding: request.httpBodyStream.map(Self.all) ?? request.httpBody ?? Data(), as: UTF8.self))
            gitHub.seen.withLock { $0.append(asked) }
            let reply = asked.unusedFragment.map(Reply.init(unusedFragment:)) ?? gitHub.answer(asked)
            if reply.hangs { return }
            guard !reply.isOffline else {
                client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
                return
            }
            let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: nil, headerFields: reply.headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }

        private static func all(of stream: InputStream) -> Data {
            stream.open()
            defer { stream.close() }
            var data = Data()
            var bytes = [UInt8](repeating: 0, count: 4096)
            while case let count = stream.read(&bytes, maxLength: bytes.count), count > 0 { data.append(contentsOf: bytes[..<count]) }
            return data
        }
    }
}
