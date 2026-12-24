import Foundation
import os

@testable import Accounts

/// Stands in for GitHub, at an address of its own for each test. The browser's
/// way back goes over a real connection.
final class FakeGitHub: Sendable {
    struct Request: Sendable {
        var method: String
        var path: String
        var headers: [String: String]
        var body: String

        /// A field of a form.
        subscript(_ name: String) -> String? {
            URLComponents(string: "?\(body)")?.queryItems?.first { $0.name == name }?.value
        }
    }

    struct Reply: Sendable {
        var status = 200
        var headers: [String: String] = [:]
        var body = ""
        var isOffline = false
        var delay: TimeInterval = 0

        static let offline = Reply(isOffline: true)
        static func json(_ body: String, status: Int = 200, delay: TimeInterval = 0) -> Reply {
            Reply(status: status, body: body, delay: delay)
        }

        static func tokens(_ number: Int, life: Int? = 28800, scope: String = "repo", delay: TimeInterval = 0) -> Reply {
            let expiry = life.map { ",\"expires_in\":\($0),\"refresh_token\":\"renewal\(number)\"" } ?? ""
            return .json("{\"access_token\":\"token\(number)\",\"scope\":\"\(scope)\"\(expiry)}", delay: delay)
        }
    }

    private struct State {
        var requests: [Request] = []
        var answer: @Sendable (Request) -> Reply
    }

    private static let all = OSAllocatedUnfairLock<[String: FakeGitHub]>(initialState: [:])
    private let host = "github-\(UUID().uuidString.lowercased()).test"
    private let state: OSAllocatedUnfairLock<State>

    /// Unless told otherwise: every code gives `token1`, and every token is octocat's.
    init(_ answer: @escaping @Sendable (Request) -> Reply = { $0.path == "/user" ? FakeGitHub.octocat : .tokens(1) }) {
        state = OSAllocatedUnfairLock(initialState: State(answer: answer))
        Self.all.withLock { $0[host] = self }
    }

    static let octocat = Reply(headers: ["X-OAuth-Scopes": "repo"], body: "{\"login\":\"octocat\"}")

    var app: GitHubApp {
        GitHubApp(id: "id", secret: "s&cret", site: URL(string: "https://\(host)")!, api: URL(string: "https://\(host)")!)
    }

    var requests: [Request] { state.withLock { $0.requests } }
    func requests(to path: String) -> [Request] { requests.filter { $0.path == path } }
    func answer(_ answer: @escaping @Sendable (Request) -> Reply) { state.withLock { $0.answer = answer } }

    static var configuration: URLSessionConfiguration {
        let configuration = GitHubSignInCalls.configuration
        configuration.protocolClasses = [Wire.self]
        return configuration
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
                method: request.httpMethod ?? "", path: url.path(), headers: request.allHTTPHeaderFields ?? [:],
                body: String(decoding: request.httpBodyStream.map(Self.all) ?? request.httpBody ?? Data(), as: UTF8.self))
            let answer = gitHub.state.withLock { state in
                state.requests.append(asked)
                return state.answer
            }
            let reply = answer(asked)
            if reply.delay > 0 { Thread.sleep(forTimeInterval: reply.delay) }
            guard !reply.isOffline else {
                client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
                return
            }
            let response = HTTPURLResponse(
                url: url, statusCode: reply.status, httpVersion: nil, headerFields: reply.headers)!
            if let place = reply.headers["Location"].flatMap(URL.init) {
                var next = request
                next.url = place
                client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: response)
            }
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

/// A Keychain that can be made to refuse.
final class FakeVault: AccountVault {
    struct Refused: Error {}
    private struct State {
        var data: Data?
        var reads = 0
        var refusesReads = false
        var refusesWrites = false
    }
    private let state: OSAllocatedUnfairLock<State>

    init(_ signIn: GitHubSignIn? = nil) {
        state = OSAllocatedUnfairLock(initialState: State(data: signIn.map { try! JSONEncoder().encode($0) }))
    }

    var reads: Int { state.withLock { $0.reads } }
    var data: Data? { state.withLock { $0.data } }
    var signIn: GitHubSignIn? { data.flatMap { try? JSONDecoder().decode(GitHubSignIn.self, from: $0) } }
    func refuse(reads: Bool = false, writes: Bool = false) {
        state.withLock { ($0.refusesReads, $0.refusesWrites) = (reads, writes) }
    }
    func put(_ data: Data) { state.withLock { $0.data = data } }

    func read() throws -> Data? {
        try state.withLock {
            $0.reads += 1
            if $0.refusesReads { throw Refused() }
            return $0.data
        }
    }

    func write(_ data: Data?) throws {
        try state.withLock {
            if $0.refusesWrites { throw Refused() }
            $0.data = data
        }
    }
}
