import Foundation

/// Where one account's sign-in is kept. Called off the main thread and one
/// call at a time; a read may wait for macOS to ask the user.
public protocol AccountVault: Sendable {
    /// Nil when there is none; throws when there may be one that could not be read.
    func read() throws -> Data?
    /// Nil removes it.
    func write(_ data: Data?) throws
}

/// The app's one GitHub account: signs in and out, and gives a token that works.
public actor GitHubAccount {
    public enum Standing: Equatable, Sendable {
        case signedOut
        case signedIn(login: String, GitHubApp.Reach)
        /// Was signed in, and has to sign in again.
        case expired(login: String)
    }

    /// How long before its end a token is renewed.
    static let margin: TimeInterval = 10 * 60

    public nonisolated let app: GitHubApp
    private let calls: GitHubSignInCalls
    private let vault: any AccountVault
    private let vaultQueue = DispatchQueue(label: "com.ttyrant.accounts.vault", qos: .userInitiated)
    private let open: @Sendable (URL) async -> Bool
    private let now: @Sendable () -> Date
    private let patience: TimeInterval

    private var signIn: GitHubSignIn? {
        didSet { if Self.standing(of: signIn) != Self.standing(of: oldValue) { onChange() } }
    }
    private var onChange: @Sendable () -> Void = {}
    private var isRead = false
    private var couldNotRead = false
    private var reading: Task<GitHubSignIn?, any Error>?
    private var renewing: Task<GitHubSignIn, any Error>?
    /// False while the Keychain lacks what is in memory.
    private var isSaved = true
    /// Bumped when the sign-in is replaced or removed, so that work begun before leaves it alone.
    private var era = 0
    /// The sign-in under way in the browser. Another takes its place.
    private var listener: AnswerListener?
    private var attempt = 0

    /// `open` shows a page in the user's browser.
    public init(app: GitHubApp = .standard, vault: any AccountVault, open: @escaping @Sendable (URL) async -> Bool) {
        self.init(app: app, vault: vault, configuration: GitHubSignInCalls.configuration, open: open)
    }

    init(
        app: GitHubApp, vault: any AccountVault, configuration: URLSessionConfiguration, patience: TimeInterval = 5 * 60,
        now: @escaping @Sendable () -> Date = { Date() }, open: @escaping @Sendable (URL) async -> Bool
    ) {
        self.app = app
        self.vault = vault
        self.patience = patience
        self.now = now
        self.open = open
        calls = GitHubSignInCalls(app: app, configuration: configuration)
    }

    /// `tell` hears of every change to `known`, also of one nobody asked for, such as a renewal GitHub refused.
    public func onChange(_ tell: @escaping @Sendable () -> Void) { onChange = tell }

    // MARK: Signing in and out

    /// Has the user approve TTYrant in the browser. One that fails leaves an earlier sign-in as it was.
    @discardableResult
    public func signIn(_ reach: GitHubApp.Reach) async throws -> Standing {
        guard app.canSignIn else { throw AccountError.notInThisBuild }
        attempt += 1
        let mine = attempt
        self.listener?.stop()
        let code = OneTimeCode()
        let listener = try AnswerListener(state: code.state)
        self.listener = listener
        defer {
            listener.stop()
            if attempt == mine { self.listener = nil }
        }
        let page = app.approvalPage(
            for: reach, returningTo: listener.address, state: code.state, challenge: code.challenge)
        guard await open(page) else { throw AccountError.browserDidNotOpen }
        let answer = try await listener.answer(within: patience)
        guard case .code(let given) = answer else {
            guard case .refused(let reason) = answer, reason != "access_denied" else { throw AccountError.refused }
            throw AccountError.gitHub(reason)
        }
        let tokens = try await calls.tokens(for: given, returnedTo: listener.address, verifier: code.verifier)
        do {
            let owner = try await calls.owner(of: tokens.token)
            // Signed out, or began again, in the meantime.
            guard attempt == mine else { throw AccountError.canceled }
            var new = GitHubSignIn(login: owner.login, scopes: tokens.scopes)
            fill(&new, from: tokens)
            replace(with: new)
        } catch {
            await calls.revoke(tokens.token)
            throw error
        }
        await save()
        return standing
    }

    /// Ends a sign-in that waits for the browser.
    public func cancelSignIn() {
        attempt += 1
        listener?.stop()
        listener = nil
    }

    /// Removes the sign-in from this Mac, whether or not GitHub can be told.
    /// Throws when the Keychain would not let go of it.
    public func signOut() async throws {
        cancelSignIn()
        let old = try? await current()
        replace(with: nil)
        let removal = await Result { try await write(nil) }
        isSaved = (try? removal.get()) != nil
        if let token = old?.token, app.canSignIn { await calls.revoke(token) }
        guard isSaved else { throw AccountError.unreadable }
    }

    private func replace(with new: GitHubSignIn?) {
        era += 1
        signIn = new
        isRead = true
        couldNotRead = false
        reading = nil
        renewing = nil
        isSaved = false
    }

    // MARK: Using it

    /// How the account stands by what is known here, without asking GitHub.
    public func known() async throws -> Standing {
        _ = try await current()
        return standing
    }

    /// Asks GitHub how the account stands. Also reads the Keychain again when it could not be read before.
    public func check() async throws -> Standing {
        couldNotRead = false
        do {
            let token = try await token()
            let mine = era
            let owner: (login: String, scopes: [String]?)
            do {
                owner = try await calls.owner(of: token)
            } catch AccountError.expired {
                owner = try await calls.owner(of: try await self.token(insteadOf: token))
            }
            if mine == era, var signIn, signIn.login != owner.login || signIn.scopes != owner.scopes ?? signIn.scopes {
                signIn.login = owner.login
                signIn.scopes = owner.scopes ?? signIn.scopes
                self.signIn = signIn
                await save()
            }
        } catch AccountError.signedOut, AccountError.expired {
            // Which of the two it is, is in the standing.
        }
        return standing
    }

    /// A token that works, renewed first when its time is nearly up.
    public func token() async throws -> String {
        guard let signIn = try await current() else { throw AccountError.signedOut }
        guard let token = signIn.token else { throw AccountError.expired }
        if !isSaved, renewing == nil { await save() }
        guard let expires = signIn.expires, expires.timeIntervalSince(now()) < Self.margin else { return token }
        do {
            return try await renewed(signIn)
        } catch AccountError.unreachable where expires > now() {
            // Good for a little longer; the next call tries again.
            return token
        }
    }

    /// For when GitHub did not take `refused`: another token, or `.expired` when there is none to be had.
    public func token(insteadOf refused: String) async throws -> String {
        guard let signIn = try await current() else { throw AccountError.signedOut }
        guard let token = signIn.token else { throw AccountError.expired }
        // Renewed since by somebody else.
        guard token == refused else { return token }
        return try await renewed(signIn)
    }

    private var standing: Standing { Self.standing(of: signIn) }

    private static func standing(of signIn: GitHubSignIn?) -> Standing {
        guard let signIn else { return .signedOut }
        return signIn.token == nil ? .expired(login: signIn.login) : .signedIn(login: signIn.login, signIn.reach)
    }

    /// One at a time: a renewal token works once, so all who need one wait for the same.
    private func renewed(_ old: GitHubSignIn) async throws -> String {
        let mine = era
        let task: Task<GitHubSignIn, any Error>
        if let renewing {
            task = renewing
        } else {
            // A task of its own: one caller giving up must not lose the new tokens.
            task = Task { try await self.renew(old, in: mine) }
            renewing = task
        }
        guard let token = try await task.value.token else { throw AccountError.expired }
        return token
    }

    private func renew(_ old: GitHubSignIn, in mine: Int) async throws -> GitHubSignIn {
        defer { if era == mine { renewing = nil } }
        var new = old
        do {
            guard let renewal = old.renewal else { throw AccountError.expired }
            let tokens = try await calls.tokens(renewing: renewal)
            guard era == mine else {
                await calls.revoke(tokens.token)
                throw AccountError.canceled
            }
            fill(&new, from: tokens)
            if !tokens.scopes.isEmpty { new.scopes = tokens.scopes }
        } catch AccountError.expired {
            guard era == mine else { throw AccountError.canceled }
            new.token = nil
            new.expires = nil
            new.renewal = nil
        }
        signIn = new
        isSaved = false
        // Before anybody uses it: the old pair is dead already.
        await save()
        guard era == mine else { throw AccountError.canceled }
        return new
    }

    private func fill(_ signIn: inout GitHubSignIn, from tokens: GitHubSignInCalls.Tokens) {
        signIn.token = tokens.token
        signIn.expires = tokens.life.map { now().addingTimeInterval($0) }
        signIn.renewal = tokens.renewal
    }

    // MARK: Keeping it

    /// The sign-in, read from the Keychain the first time. One that could not
    /// be read is not asked for again until `check`, as macOS may ask the user each time.
    private func current() async throws -> GitHubSignIn? {
        if isRead { return signIn }
        if couldNotRead { throw AccountError.unreadable }
        let mine = era
        let task = reading ?? Task { try await self.read() }
        reading = task
        let result = await task.result
        // Signed in or out since, or another who waited was first.
        guard era == mine, !isRead else { return signIn }
        reading = nil
        do {
            signIn = try result.get()
            isRead = true
            return signIn
        } catch {
            couldNotRead = true
            throw AccountError.unreadable
        }
    }

    private func read() async throws -> GitHubSignIn? {
        let data = try await withCheckedThrowingContinuation { (done: CheckedContinuation<Data?, any Error>) in
            vaultQueue.async { [vault] in done.resume(with: Result { try vault.read() }) }
        }
        guard let data else { return nil }
        let found = try JSONDecoder().decode(GitHubSignIn.self, from: data)
        // A newer TTYrant's: not ours to guess at, or to write over.
        guard found.version <= GitHubSignIn.version else { throw AccountError.unreadable }
        return found
    }

    /// What could not be saved is kept in memory, and saved when next used.
    private func save() async {
        let mine = era
        let saving = signIn
        let result = await Result { try await write(try saving.map { try JSONEncoder().encode($0) }) }
        if era == mine, signIn == saving { isSaved = (try? result.get()) != nil }
    }

    /// Queued before it first waits, so writes land in the order they were made.
    private func write(_ data: Data?) async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
            vaultQueue.async { [vault] in done.resume(with: Result { try vault.write(data) }) }
        }
    }
}

extension Result where Failure == any Error {
    fileprivate init(_ isolation: isolated (any Actor)? = #isolation, _ work: () async throws -> Success) async {
        do { self = .success(try await work()) } catch { self = .failure(error) }
    }
}
