import Foundation
import PluginKit

/// What the user signs in with, as set on the Accounts page.
struct JiraSignIn: Hashable, Sendable {
    /// The host of the site alone, such as `example.atlassian.net`.
    var site: String
    var email: String
    var token: String

    /// Nil when something is missing.
    init?(_ settings: JSON) {
        guard let site = settings["site"]?.text.flatMap(Self.host), let email = settings["email"]?.text, !email.isEmpty,
            let token = settings["token"]?.text, !token.isEmpty
        else { return nil }
        self.site = site
        self.email = email
        self.token = token
    }

    /// The host of what was typed or pasted, which may be the address of any of its pages.
    static func host(_ text: String) -> String? {
        let form = /(?:https?:\/\/)?([a-z0-9-]+(?:\.[a-z0-9-]+)+)(?:[\/?#].*)?/
        return text.wholeMatch(of: form.ignoresCase()).map { $0.1.lowercased() }
    }

    /// Whether the address can only be Atlassian's, whoever made a site there.
    var isAtlassians: Bool { site.hasSuffix(".atlassian.net") }

    var authorization: String { "Basic " + Data("\(email):\(token)".utf8).base64EncodedString() }
}
