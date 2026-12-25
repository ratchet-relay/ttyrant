import Accounts
import AppKit
import Observation
import TTYrantKit

/// The accounts the user signs in to, as Settings shows them.
///
/// Nothing is read from the Keychain until it is asked for, so a launch
/// never puts up macOS's prompt.
@MainActor
@Observable
final class AccountStore {
    enum Work: Equatable {
        case signingIn, checking, signingOut
    }

    /// Where a sign-in was begun.
    enum Place { case settings, welcome }

    /// Nil until it was read.
    private(set) var gitHub: GitHubAccount.Standing?
    /// What is under way.
    private(set) var work: Work?
    /// What went wrong last, for the user.
    var problem: String? { failure?.localizedDescription }
    private(set) var failure: AccountError?
    /// The user approved TTYrant in the browser.
    @ObservationIgnored var onSignedIn: (Place) -> Void = { _ in }

    /// `token()` may give another one now.
    @ObservationIgnored var onTokenChanged: () -> Void = {}

    @ObservationIgnored private let account: GitHubAccount
    @ObservationIgnored private let cli: GitHubCLI
    @ObservationIgnored private var isListening = false
    // Only the latest of each is taken: what began before it may end after it.
    @ObservationIgnored private var works = 0
    @ObservationIgnored private var reads = 0

    init(
        account: GitHubAccount = GitHubAccount(vault: KeychainAccountVault(account: "github")) { page in
            await MainActor.run { NSWorkspace.shared.open(page) }
        },
        cli: GitHubCLI = .standard
    ) {
        self.account = account
        self.cli = cli
    }

    var canSignIn: Bool { account.app.canSignIn }
    /// Where GitHub lists the organizations that have not approved TTYrant.
    var reviewPage: URL { account.app.reviewPage }

    /// What to call GitHub with; nil when there is nothing. The GitHub CLI's
    /// is used only by those who are not signed in here: when a sign-in has
    /// expired, another account must not take its place unseen.
    func token() async -> String? {
        await listen()
        do {
            return try await account.token()
        } catch AccountError.signedOut {
            return await Task.detached { [cli] in cli.token() }.value
        } catch {
            return nil
        }
    }

    struct Tokens: Equatable {
        var token: String
        /// The GitHub CLI's, when `token` is not. It may be another user's.
        var fallback: String?
    }

    /// What `token()` gives and, `withFallback`, the GitHub CLI's for an
    /// organization that has approved that and not TTYrant.
    func tokens(withFallback: Bool) async -> Tokens? {
        guard let token = await token() else { return nil }
        guard withFallback else { return Tokens(token: token) }
        // Asked at every call to a plugin, and it starts `gh`.
        if cliToken.map({ $0.readAt + Self.cliTokenLife < .now }) ?? true {
            cliToken = (await Task.detached { [cli] in cli.token() }.value, .now)
        }
        let fallback = cliToken?.token
        return Tokens(token: token, fallback: fallback == token ? nil : fallback)
    }

    private static let cliTokenLife: Duration = .seconds(60)
    @ObservationIgnored private var cliToken: (token: String?, readAt: ContinuousClock.Instant)?

    /// Whose sign-in `token()` gives, in words, for where it is used.
    struct Use: Equatable {
        var text: String
        var isProblem = false
        var needsSignIn = false
    }

    func use(with cli: GitHubCLI.Standing?) -> Use {
        switch gitHub {
        case .signedIn(let login): Use(text: "Signed in as \(login)")
        case .expired(let login):
            Use(text: "The sign-in as \(login) has expired or was revoked.", isProblem: true, needsSignIn: true)
        case .signedOut where cli == .ready: Use(text: "Uses the GitHub CLI's sign-in", needsSignIn: true)
        case .signedOut: Use(text: "Not signed in", needsSignIn: true)
        case nil: Use(text: work == nil ? "Unknown" : "Checking…")
        }
    }

    /// Finds out how the account stands, from GitHub too when there is one.
    func check() async {
        guard work == nil else { return }
        await listen()
        await run(.checking) { _ = try await $0.check() }
    }

    func signIn(from place: Place = .settings) async {
        await listen()
        if await run(.signingIn, { try await $0.signIn() }) { onSignedIn(place) }
    }

    func cancelSignIn() async { await account.cancelSignIn() }

    func signOut() async { await run(.signingOut) { try await $0.signOut() } }

    /// Whether it worked.
    @discardableResult
    private func run(_ work: Work, _ action: (GitHubAccount) async throws -> Void) async -> Bool {
        works += 1
        let mine = works
        self.work = work
        self.failure = nil
        var failure: AccountError?
        do {
            try await action(account)
        } catch {
            failure = error as? AccountError ?? .unreachable
        }
        await read()
        guard mine == works else { return false }
        self.work = nil
        // The user knows.
        if failure != .canceled { self.failure = failure }
        return failure == nil
    }

    private func read() async {
        reads += 1
        let mine = reads
        let standing = try? await account.known()
        if mine == reads { gitHub = standing }
    }

    private func listen() async {
        guard !isListening else { return }
        isListening = true
        await account.onChange { [weak self] in
            Task { @MainActor in
                self?.onTokenChanged()
                await self?.read()
            }
        }
    }
}
