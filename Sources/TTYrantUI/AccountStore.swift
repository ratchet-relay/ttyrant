import Accounts
import AppKit
import Observation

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

    /// For whatever calls GitHub.
    @ObservationIgnored let account: GitHubAccount
    @ObservationIgnored private var isListening = false
    // Only the latest of each is taken: what began before it may end after it.
    @ObservationIgnored private var works = 0
    @ObservationIgnored private var reads = 0

    init(
        account: GitHubAccount = GitHubAccount(vault: KeychainAccountVault(account: "github")) { page in
            await MainActor.run { NSWorkspace.shared.open(page) }
        }
    ) {
        self.account = account
    }

    var canSignIn: Bool { account.app.canSignIn }
    /// Where GitHub lists the organizations that have not approved TTYrant.
    var reviewPage: URL { account.app.reviewPage }

    /// Finds out how the account stands, from GitHub too when there is one.
    func check() async {
        guard work == nil else { return }
        await listen()
        await run(.checking) { _ = try await $0.check() }
    }

    func signIn(_ reach: GitHubApp.Reach, from place: Place = .settings) async {
        await listen()
        if await run(.signingIn, { try await $0.signIn(reach) }) { onSignedIn(place) }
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
        await account.onChange { [weak self] in Task { @MainActor in await self?.read() } }
    }
}
