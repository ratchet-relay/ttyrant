import Foundation

/// Why Jira did not give what it was asked for.
enum JiraError: Error, Equatable {
    /// The user has not signed in.
    case signedOut
    /// The token is wrong, expired or revoked.
    case refused
    /// The token has scopes, but not all that it takes.
    case missingScopes
    /// There is no Jira Cloud site at this address.
    case noSite(String)
    /// The user is signed in, but may not do this.
    case notAllowed
    /// It is not there, or the user may not see it: Jira does not say which.
    case notFound
    /// Too much was asked in a short time; for how many seconds Jira wants to be left alone, if it said.
    case limited(TimeInterval?)
    /// It could not be reached, or was not well.
    case unreachable
    /// Jira's own words, on something else.
    case other(String)

    static let notUnderstood = JiraError.other("something TTYrant does not understand.")

    /// Whether another try with the same sign-in would end the same.
    var isFinal: Bool {
        switch self {
        case .refused, .missingScopes, .noSite: true
        case .signedOut, .notAllowed, .notFound, .limited, .unreachable, .other: false
        }
    }
}
