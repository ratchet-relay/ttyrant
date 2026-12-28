import Foundation

/// Why an account cannot be used, in words for the user. Never has a token in it.
enum AccountError: Error, Equatable, Sendable, LocalizedError {
    /// This build was made without what GitHub asks of the app.
    case notInThisBuild
    case cannotListen
    case browserDidNotOpen
    case canceled
    /// Nobody approved or refused in the browser in time.
    case timedOut
    case refused
    case signedOut
    /// GitHub takes neither the token nor the one to renew it by.
    case expired
    /// GitHub could not be reached, or was not well. Nothing is known of the sign-in.
    case unreachable
    /// The Keychain did not give the sign-in.
    case unreadable
    /// The Keychain did not let go of the sign-in.
    case notRemoved
    /// GitHub's own words, on something else.
    case gitHub(String)

    var errorDescription: String? {
        switch self {
        case .notInThisBuild: "This build of TTYrant cannot sign in to GitHub."
        case .cannotListen: "TTYrant could not prepare for the browser's answer."
        case .browserDidNotOpen: "The browser could not be opened."
        case .canceled: "The sign-in was canceled."
        case .timedOut: "The sign-in was not finished in the browser in time."
        case .refused: "TTYrant was not approved on GitHub."
        case .signedOut: "TTYrant is not signed in to GitHub."
        case .expired: "The GitHub sign-in has expired or was revoked. Sign in again."
        case .unreachable: "GitHub could not be reached."
        case .unreadable: "The GitHub sign-in could not be read from the Keychain."
        case .notRemoved: "The GitHub sign-in could not be removed from the Keychain."
        case .gitHub(let words): "GitHub answered: \(words)"
        }
    }
}
