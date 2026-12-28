import Foundation

/// Why GitHub did not give what it was asked for.
public enum GitHubError: Error, Equatable, Sendable {
    /// There is no token, or GitHub does not take it.
    case signedOut
    /// It is not there, or the user may not see it: GitHub does not say which.
    case notFound
    case refused(GitHubRefusal)
    /// Too much was asked in a short time.
    case limited
    /// It could not be reached, or was not well.
    case unreachable
    /// GitHub's own words, on something else.
    case other(String)

    static let notUnderstood = GitHubError.other("something TTYrant does not understand.")
}

/// An organization that keeps the app out, though the user may go in.
public struct GitHubRefusal: Codable, Equatable, Sendable {
    public enum Reason: String, Codable, Sendable {
        /// An owner of the organization has to approve the app.
        case approval
        /// The user has to go through the organization's single sign-on.
        case singleSignOn
    }

    public var reason: Reason
    public var organization: String?
    /// The id of the OAuth app the token was made by.
    public var app: String?

    public init(_ reason: Reason, organization: String? = nil, app: String? = nil) {
        self.reason = reason
        self.organization = organization
        self.app = app
    }

    /// The token may be the one `gh` signed in with.
    public var isGitHubCLI: Bool { app == "178c6fc778ccc68e1d6a" }

    /// Where the user can ask an organization to approve the app, or grant it access.
    public var page: URL? {
        guard let app, app.wholeMatch(of: /[A-Za-z0-9.]+/) != nil else { return nil }
        return URL(string: "https://github.com/settings/connections/applications/\(app)")
    }

    /// What the user is told: who keeps which app out, and what to do on `page`.
    public var message: String { words(asking: " You can ask for it there.") }
    /// The same beside a button that leads to `page`, which says that it can be asked for.
    public var need: String { words(asking: "") }

    private func words(asking: String) -> String {
        let app = isGitHubCLI ? "the GitHub CLI" : "TTYrant"
        let reason = isGitHubCLI ? " TTYrant uses its sign-in." : ""
        return switch self.reason {
        case .approval:
            "An owner of \(organization ?? "the organization") has to approve \(app) on GitHub." + asking + reason
        case .singleSignOn: "\(organization ?? "The organization") uses single sign-on. Give \(app) access to it on GitHub." + reason
        }
    }

    /// Named after the owner of what was asked for, where GitHub did not say.
    public func from(_ owner: String?) -> GitHubRefusal {
        GitHubRefusal(reason, organization: organization ?? owner, app: app)
    }

    /// Goes by GitHub's words, as it has no code for either. Nil when it is about something else.
    init?(message: String, app: String?) {
        if message.range(of: "access restrictions", options: .caseInsensitive) != nil {
            reason = .approval
        } else if message.range(of: "SAML", options: .caseInsensitive) != nil {
            reason = .singleSignOn
        } else {
            return nil
        }
        organization = message.firstMatch(of: /`([A-Za-z0-9-]+)`/).map { String($0.1) }
        self.app = app
    }
}
