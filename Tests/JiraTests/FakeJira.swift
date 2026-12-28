import Foundation
import os
import PluginKit

@testable import jira

/// Stands in for a Jira Cloud site and `api.atlassian.com`, by a client of its own for each test.
final class FakeJira: Sendable {
    struct Reply: Sendable {
        var status = 200
        var body = "{}"
        var location: String?
        var retryAfter: String?
        var isOffline = false
    }

    struct Request: Sendable, Equatable {
        var host: String
        var path: String
        var query: [String: String]
        var authorization: String?
        var method = "GET"
        /// What was sent with a POST.
        var body = ""
    }

    /// What `/myself` takes: a token without scopes at the site, one with them at the API's address, or none.
    enum Token: Sendable { case plain, scoped, bad }

    static let cloud = "11111111-2222-4333-8444-555555555555"

    private static let all = OSAllocatedUnfairLock<[String: FakeJira]>(initialState: [:])
    private let id = UUID().uuidString
    private let state: OSAllocatedUnfairLock<(token: Token, seen: [Request])>
    private let answer: @Sendable (Request) -> Reply?

    /// `answer` comes before what a site answers by itself.
    init(_ token: Token = .plain, _ answer: @escaping @Sendable (Request) -> Reply? = { _ in nil }) {
        state = OSAllocatedUnfairLock(initialState: (token, []))
        self.answer = answer
        Self.all.withLock { $0[id] = self }
    }

    var requests: [Request] { state.withLock { $0.seen } }
    func use(_ token: Token) { state.withLock { $0.token = token } }

    func client(counter: RequestCounter? = nil, clock: @escaping @Sendable () -> Date = { Date() }) -> JiraClient {
        let configuration = JiraClient.configuration
        configuration.protocolClasses = [Wire.self]
        configuration.httpAdditionalHeaders = ["X-Fake": id]
        return JiraClient(session: URLSession(configuration: configuration), counter: counter, clock: clock)
    }

    private func reply(to request: Request) -> Reply {
        let token = state.withLock { state in
            state.seen.append(request)
            return state.token
        }
        if let reply = answer(request) { return reply }
        if request.path == "/_edge/tenant_info" { return Reply(body: #"{"cloudId":"\#(Self.cloud)"}"#) }
        let isAPI = request.host == "api.atlassian.com"
        let isGood = token == (isAPI ? .scoped : .plain)
        if request.path.hasSuffix("/myself") {
            return isGood
                ? Reply(body: #"{"displayName":"Dana Smith"}"#)
                : Reply(status: 401, body: isAPI ? #"{"code":401,"message":"Unauthorized"}"# : "Client must be authenticated")
        }
        return Reply(status: 404, body: #"{"errorMessages":["Issue does not exist or you do not have permission to see it."]}"#)
    }

    private final class Wire: URLProtocol, @unchecked Sendable {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}

        /// A request on its way has its body as a stream.
        private static func body(of request: URLRequest) -> String {
            if let data = request.httpBody { return String(decoding: data, as: UTF8.self) }
            guard let stream = request.httpBodyStream else { return "" }
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                data.append(buffer, count: count)
            }
            return String(decoding: data, as: UTF8.self)
        }

        override func startLoading() {
            guard let url = request.url, let host = url.host(), let id = request.value(forHTTPHeaderField: "X-Fake"),
                let jira = FakeJira.all.withLock({ $0[id] })
            else {
                client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
                return
            }
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let reply = jira.reply(
                to: Request(
                    host: host, path: url.path(), query: Dictionary(items.map { ($0.name, $0.value ?? "") }) { $1 },
                    authorization: request.value(forHTTPHeaderField: "Authorization"), method: request.httpMethod ?? "GET",
                    body: Self.body(of: request)))
            guard !reply.isOffline else {
                client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
                return
            }
            var headers: [String: String] = [:]
            (headers["Location"], headers["Retry-After"]) = (reply.location, reply.retryAfter)
            let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: nil, headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }
}
