import Foundation
import PluginKit

/// Finds the URLs of pull requests in a text, by the patterns in the plugins'
/// manifests. That takes no plugin that runs, and none is told of it.
public struct PullURLs: Sendable {
    private let expressions: [NSRegularExpression]

    /// Each pattern is of a whole URL. One that is not valid finds nothing.
    public init(_ patterns: [String] = []) {
        expressions = patterns.compactMap { try? NSRegularExpression(pattern: $0) }
    }

    /// In order, each once. Only for short texts, such as a link: it is quick
    /// enough for the main thread, and a pattern that is not is left out.
    public func find(in text: String) -> [String] {
        var hits: [NSRange] = []
        for expression in expressions {
            var own: [NSRange] = []
            let finished = TicketMatcher.search(expression, in: text, until: TicketMatcher.threadTime() + .milliseconds(50)) {
                if $0.range.length > 0 { own.append($0.range) }
                return own.count < TicketMatcher.mostMatches
            }
            if finished { hits += own }
        }
        var found: [String] = []
        for hit in hits.sorted(by: { $0.location < $1.location }) {
            let url = (text as NSString).substring(with: hit)
            if !found.contains(url) { found.append(url) }
        }
        return found
    }

    /// The patterns in a manifest: a list of objects, each with its `match`.
    static func read(_ json: JSON?) throws -> [String] {
        guard let json else { return [] }
        guard case .array(let entries) = json else {
            throw PluginManifest.Problem("The \"patterns\" of its pull requests are not a list.")
        }
        return try entries.map { entry in
            guard let pattern = entry["match"]?.text, !pattern.isEmpty else {
                throw PluginManifest.Problem("One of its pull request patterns has no \"match\".")
            }
            guard (try? NSRegularExpression(pattern: pattern)) != nil else {
                throw PluginManifest.Problem("Its pull request pattern \"\(pattern)\" is not a valid regular expression.")
            }
            return pattern
        }
    }
}
