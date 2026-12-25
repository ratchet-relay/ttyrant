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
    }

    package struct Request: Sendable {
        package var path: String
        package var token: String?
        package var body: String

        package var variables: [String: String] {
            let fields = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any]
            return (fields?["variables"] as? [String: Any] ?? [:]).mapValues { "\($0)" }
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
    /// `pull(…)`: by number, or by branch, which can have several.
    package convenience init(pulls: @escaping @Sendable (Request) -> [String]) {
        self.init { request in
            let found = pulls(request)
            let answer =
                request.variables["number"] == nil
                ? "\"defaultBranchRef\":{\"name\":\"main\"},\"pullRequests\":{\"nodes\":[\(found.joined(separator: ","))]}"
                : "\"pullRequest\":\(found.first ?? "null")"
            return Reply(body: "{\"data\":{\"repository\":{\(answer)}}}")
        }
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
        fallback: String? = nil, token: @escaping @Sendable () -> String? = { "token" }
    ) -> GitHubClient {
        let configuration = GitHubClient.configuration
        configuration.protocolClasses = [Wire.self]
        return GitHubClient(
            api: URL(string: "https://\(host)")!, session: URLSession(configuration: configuration), token: token,
            fallback: { fallback })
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
            let reply = gitHub.answer(asked)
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
