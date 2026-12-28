import Foundation
import GitHubAPI
import os
import PluginKit

/// The app as the place the sign-in is kept, by the kept field of the account in the manifest.
struct AppVault: AccountVault {
    static let field = "signIn"

    let app: PluginServer.App

    func read() throws -> Data? {
        guard !app.unreadable.contains(Self.field) else { throw AccountError.unreadable }
        return app.settings[Self.field]?.text.map { Data($0.utf8) }
    }

    func write(_ data: Data?) -> Task<Void, any Error> { app.keeping(data.map(Self.text), for: Self.field) }

    func send(_ data: Data?) { app.keepUnanswered(data.map(Self.text), for: Self.field) }

    private static func text(_ data: Data) -> String { String(decoding: data, as: UTF8.self) }
}

/// Which sign-in GitHub is asked with: the plugin's own, or the GitHub CLI's
/// where that may stand in.
///
/// | The plugin's sign-in | Fallback on | Fallback off |
/// |---|---|---|
/// | None | `gh` | `gh` |
/// | Works, an organization keeps TTYrant out | `gh`, if the same user's | Not used |
/// | Cannot be read, or cannot be renewed by this build | `gh`, if the same user's | Not used |
/// | Expired or revoked | Not used | Not used |
///
/// Another user's must never take the place of a sign-in unseen: comments
/// and changes would be made under that name.
actor GitHubAccess {
    /// The button of the account in the manifest.
    static let button = "connect"
    /// How long an organization that kept TTYrant out is told of after it last did.
    static let memory: TimeInterval = 10 * 60

    /// Why there is no token, in words for where pull requests and tickets would be.
    struct Lack: Equatable, Sendable {
        var message: String
        /// What puts it right when run in a terminal, if anything does.
        var command: String?

        static let signedOut = Lack(message: "You are not signed in to GitHub.")
    }

    /// As it was when a token was last asked for, for those who report trouble.
    private nonisolated let lastLack = OSAllocatedUnfairLock<Lack?>(initialState: nil)
    nonisolated var lack: Lack? { lastLack.withLock { $0 } }

    nonisolated let account: GitHubAccount
    private let cli: GitHubCLI
    private let now: @Sendable () -> Date
    private var fallsBack: Bool
    /// Whose the GitHub CLI's token is, asked once for each token.
    private var cliOwner: (token: String, owner: (login: String, id: Int))?
    /// The token of the GitHub CLI's that GitHub no longer takes, until `gh` has another.
    private var refusedCLIToken: String?
    /// The GitHub CLI's token, when that was what was last given to ask with.
    private var givenCLIToken: String?
    private var refusals: [(refusal: GitHubRefusal, at: Date)] = []

    /// `fallsBack` is given here and not set afterward: the first token may be asked for at once.
    init(
        account: GitHubAccount, cli: GitHubCLI = .standard, fallsBack: Bool = true, now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.account = account
        self.fallsBack = fallsBack
        self.cli = cli
        self.now = now
    }

    /// Whether the GitHub CLI's sign-in may stand in for one of the plugin's that is there.
    /// Returns whether that is another answer than before.
    @discardableResult
    func set(fallsBack: Bool) -> Bool {
        defer { self.fallsBack = fallsBack }
        return fallsBack != self.fallsBack
    }

    // MARK: Tokens

    /// What to ask GitHub with; nil when there is nothing, and `lack` then says why.
    func token() async -> String? {
        let (token, lack) = await tokenOrLack()
        lastLack.withLock { $0 = lack }
        return token
    }

    /// For when GitHub did not take the token it was asked with: another, if
    /// there is one. Of the GitHub CLI's, GitHub is asked whether it is still
    /// good, and one that is not is not given again.
    func tokenAfterRefusal() async -> String? {
        if let given = givenCLIToken { _ = await owner(of: given, again: true) }
        return await token()
    }

    private func tokenOrLack() async -> (String?, Lack?) {
        givenCLIToken = nil
        do {
            return (try await account.token(), nil)
        } catch AccountError.signedOut {
            guard let token = await cliToken() else { return (nil, signedOutLack) }
            guard token != refusedCLIToken else { return (nil, refusedCLILack) }
            givenCLIToken = token
            return (token, nil)
        } catch AccountError.unreadable {
            return await standingIn(for: .unreadable)
        } catch AccountError.notInThisBuild {
            return await standingIn(for: .notInThisBuild)
        } catch AccountError.expired {
            let login = await account.knownUser?.login
            return (nil, Lack(message: "\(Self.expired(login)) Sign in again on the Accounts page in Settings."))
        } catch {
            return (nil, Lack(message: "GitHub could not be reached to renew the sign-in."))
        }
    }

    private var signedOutLack: Lack {
        let hasTool = cli.tool != nil
        guard account.app.canSignIn else {
            return Lack(
                message: hasTool ? "Sign in to the GitHub CLI to use GitHub here:" : "Install the GitHub CLI to use GitHub here:",
                command: hasTool ? GitHubCLI.signInCommand : "brew install gh")
        }
        return Lack(
            message: "Sign in to GitHub on the Accounts page in Settings. Or \(hasTool ? "sign in to" : "install") the GitHub CLI:",
            command: hasTool ? GitHubCLI.signInCommand : "brew install gh")
    }

    private var refusedCLILack: Lack {
        Lack(
            message: account.app.canSignIn
                ? "GitHub no longer takes the GitHub CLI’s sign-in. Sign in to GitHub on the Accounts page in Settings, or sign in to the GitHub CLI again:"
                : "GitHub no longer takes the GitHub CLI’s sign-in. Sign in to it again:",
            command: GitHubCLI.signInCommand)
    }

    private func standingIn(for error: AccountError) async -> (String?, Lack?) {
        let standIn = await standIn()
        if case .used(let token, _) = standIn { return (token, nil) }
        return (nil, Lack(message: Self.words(error, standIn)))
    }

    /// The GitHub CLI's, for an organization that has approved that and not TTYrant.
    /// The client finds out whether it is the same user's.
    func fallback() async -> String? {
        fallsBack ? await cliToken() : nil
    }

    /// What came of looking to the GitHub CLI for a sign-in of the plugin's that is there and cannot be used.
    private enum StandIn {
        case used(token: String, login: String)
        /// The user does not want it.
        case off
        /// It was never kept whose the plugin's sign-in is.
        case unknownUser
        case noCLI
        case otherUser(login: String)
        /// GitHub did not say whose the GitHub CLI's is.
        case unreachable
        /// GitHub no longer takes the GitHub CLI's.
        case refused
    }

    private func standIn() async -> StandIn {
        guard fallsBack else { return .off }
        guard let user = await account.knownUser, !user.expired, let id = user.id else { return .unknownUser }
        guard let token = await cliToken() else { return .noCLI }
        switch await owner(of: token) {
        case .known(let login, id): return .used(token: token, login: login)
        case .known(let login, _): return .otherUser(login: login)
        case .refused: return .refused
        case .unknown: return .unreachable
        }
    }

    /// Not kept: `gh` may put another in its place at any time.
    private func cliToken() async -> String? {
        await Task.detached { [cli] in cli.token() }.value
    }

    /// Whose the GitHub CLI's token is, asked once for each token, or once more with `again`:
    /// one that was good may have been revoked since.
    private func owner(of token: String, again: Bool = false) async -> GitHubAccount.OtherOwner {
        if token == refusedCLIToken { return .refused }
        if !again, let cliOwner, cliOwner.token == token { return .known(login: cliOwner.owner.login, id: cliOwner.owner.id) }
        let owner = await account.owner(ofOther: token)
        switch owner {
        case .known(let login, let id): cliOwner = (token, (login, id))
        case .refused:
            refusedCLIToken = token
            if cliOwner?.token == token { cliOwner = nil }
        case .unknown: break
        }
        return owner
    }

    // MARK: Organizations that keep TTYrant out

    /// An organization kept the plugin's sign-in out. The GitHub CLI's is not for here to tell of.
    func note(_ refusal: GitHubRefusal) {
        guard !refusal.isGitHubCLI else { return }
        refusals = refusals.filter { Self.name($0.refusal) != Self.name(refusal) } + [(refusal, now())]
    }

    private static func name(_ refusal: GitHubRefusal) -> String { refusal.organization?.lowercased() ?? "" }

    /// What one user is kept out of says nothing of another.
    func signInChanged() {
        refusals = []
        cliOwner = nil
    }

    // MARK: In words

    private static func expired(_ login: String?) -> String {
        "The GitHub sign-in\(login.map { " as \($0)" } ?? "") has expired or was revoked."
    }

    private static func words(_ error: AccountError, _ standIn: StandIn) -> String {
        let what =
            error == .notInThisBuild
            ? "The GitHub sign-in has run out, and this build of TTYrant cannot renew it."
            : "The GitHub sign-in could not be read from the Keychain."
        let more: String? =
            switch standIn {
            case .used(_, let login): "Using the GitHub CLI's, as \(login)."
            case .off: nil
            case .unknownUser: "It is not known whose it was, so the GitHub CLI's is not used."
            case .noCLI: "The GitHub CLI is not signed in either."
            case .otherUser(let login): "The GitHub CLI is signed in as \(login), which is another user, so its sign-in is not used."
            case .unreachable: "GitHub did not say whose the GitHub CLI's sign-in is, so it is not used."
            case .refused: "GitHub no longer takes the GitHub CLI's sign-in either."
            }
        return [what, more].compactMap(\.self).joined(separator: " ")
    }

    /// How the account stands, for its row on the Accounts page: asks GitHub.
    func status() async -> JSON {
        var failure: AccountError?
        do { _ = try await account.check() } catch let error as AccountError { failure = error } catch { failure = .unreachable }
        var sentences: [String] = []
        var isProblem = false
        var needsSignIn = false
        var link: JSON?
        // Whether there is a sign-in of the plugin's to end, also one that is of no use any more.
        var canSignOut = false
        switch try? await account.known() {
        case .signedIn(let login):
            canSignOut = true
            if failure == .notInThisBuild {
                let standIn = await standIn()
                sentences.append(Self.words(.notInThisBuild, standIn))
                if case .used = standIn {} else { isProblem = true }
            } else {
                sentences.append("Signed in as \(login)")
                if let failure {
                    sentences.append(failure.localizedDescription)
                    isProblem = true
                }
            }
            if await account.isUnsaved {
                sentences.append("The sign-in could not be saved to the Keychain, so you may have to sign in again later")
                isProblem = true
            }
            let limit = now().addingTimeInterval(-Self.memory)
            refusals.removeAll { $0.at < limit }
            for refusal in refusals.map(\.refusal).sorted(by: { Self.name($0) < Self.name($1) }) {
                let name = refusal.organization ?? "An organization"
                switch refusal.reason {
                case .approval:
                    sentences.append(
                        "\(name) has not approved TTYrant: an owner has to, before it can reach private repositories there")
                case .singleSignOn: sentences.append("\(name) uses single sign-on: give TTYrant access to it on GitHub")
                }
                link = ["label": "Open GitHub…", "url": .string(account.app.reviewPage.absoluteString)]
            }
        case .expired(let login):
            sentences.append(Self.expired(login))
            isProblem = true
            needsSignIn = true
            canSignOut = true
        case .signedOut:
            sentences.append(account.app.canSignIn ? "Not signed in" : "This build of TTYrant cannot sign in to GitHub")
            if let token = await cliToken() {
                let owner = await owner(of: token, again: true)
                if owner == .refused {
                    sentences.append("GitHub no longer takes the GitHub CLI's sign-in: run \(GitHubCLI.signInCommand) to sign in to it again")
                    isProblem = true
                } else {
                    var login: String?
                    if case .known(let name, _) = owner { login = name }
                    sentences.append("Using the GitHub CLI's sign-in\(login.map { ", as \($0)" } ?? "")")
                    sentences.append("To end that too, run gh auth logout")
                }
            }
        case nil:
            let standIn = await standIn()
            sentences.append(Self.words(.unreadable, standIn))
            if case .used = standIn {} else { isProblem = true }
        }
        let text =
            sentences.count == 1
            ? sentences[0] : sentences.map { $0.hasSuffix(".") ? $0 : $0 + "." }.joined(separator: " ")
        var row: [String: JSON] = [
            "text": .string(text), "problem": .bool(isProblem), "signIn": .bool(needsSignIn),
            "canSignIn": .bool(account.app.canSignIn), "signOut": .bool(canSignOut),
        ]
        row["link"] = link
        return ["account": .object(row)]
    }

    // MARK: Stopping

    /// The plugin is stopping: see `GitHubAccount.finish` and `GitHubCLI.finish`.
    func finish() async {
        await account.finish()
        await Task.detached { [cli] in cli.finish() }.value
    }
}
