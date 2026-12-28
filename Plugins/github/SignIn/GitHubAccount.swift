import Foundation

/// Where the sign-in is kept: with the app, which has the Keychain. The
/// plugin never touches that itself.
protocol AccountVault: Sendable {
    /// What the app gave; nil when there is none. Throws when there may be
    /// one that the app could not read.
    func read() throws -> Data?
    /// Nil removes it. Sent before this returns, so that writes arrive in the
    /// order they were made. The task ends once the app has answered, and
    /// throws when it was not written.
    func write(_ data: Data?) -> Task<Void, any Error>
    /// As `write`, for when the app answers nothing any more.
    func send(_ data: Data?)
}

/// The plugin's one GitHub account: signs in and out, and gives a token that works.
///
/// The app's copy of the sign-in is taken once: until it could be read, it is
/// looked at each time, and from then on this goes by what it has. What the
/// app says later may be older than a renewal made here.
actor GitHubAccount {
    enum Standing: Equatable, Sendable {
        case signedOut
        case signedIn(login: String)
        /// Was signed in, and has to sign in again.
        case expired(login: String)
    }

    /// How long before its end a token is renewed.
    static let margin: TimeInterval = 10 * 60
    /// How long after a save that failed it is tried again, in seconds. After
    /// the last of these, at each request for a token.
    static let retries: [TimeInterval] = [1, 5, 30]

    nonisolated let app: GitHubApp
    private let calls: GitHubSignInCalls
    private let vault: any AccountVault
    private let file: GitHubUserFile
    private let open: @Sendable (URL) async -> Bool
    private let now: @Sendable () -> Date
    private let patience: TimeInterval
    private let pause: @Sendable (TimeInterval) async -> Void

    /// Never one without a token: of a sign-in GitHub no longer takes, only `user` is kept.
    private var signIn: GitHubSignIn?
    /// Who is signed in, or has to sign in again, as the file has it.
    private var user: GitHubUser?
    private var onChange: @Sendable () -> Void = {}
    private var isRead = false
    /// Whether the app could not read the sign-in when it was last looked at.
    private var couldNotRead = false
    private var renewing: Task<GitHubSignIn, any Error>?
    /// False while the Keychain lacks what is in memory.
    private var isSaved = true
    /// Tries a save that failed again.
    private var retrying: Task<Void, Never>?
    /// Bumped when the sign-in is replaced or removed, so that work begun before leaves it alone.
    private var era = 0
    /// The sign-in under way in the browser. Another takes its place.
    private var listener: AnswerListener?
    private var attempt = 0

    /// `open` shows a page in the user's browser. `count` hears of each
    /// request, and whether it goes with the GitHub CLI's sign-in.
    init(
        app: GitHubApp = .standard, vault: any AccountVault, file: GitHubUserFile,
        count: @escaping @Sendable (GitHubSignInCalls.Purpose, _ isOther: Bool) -> Void = { _, _ in },
        onChange: @escaping @Sendable () -> Void = {}, open: @escaping @Sendable (URL) async -> Bool
    ) {
        self.init(
            app: app, vault: vault, file: file, configuration: GitHubSignInCalls.configuration, count: count, onChange: onChange,
            open: open)
    }

    init(
        app: GitHubApp, vault: any AccountVault, file: GitHubUserFile, configuration: URLSessionConfiguration,
        patience: TimeInterval = 5 * 60, now: @escaping @Sendable () -> Date = { Date() },
        pause: @escaping @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) },
        count: @escaping @Sendable (GitHubSignInCalls.Purpose, _ isOther: Bool) -> Void = { _, _ in },
        onChange: @escaping @Sendable () -> Void = {}, open: @escaping @Sendable (URL) async -> Bool
    ) {
        self.app = app
        self.onChange = onChange
        self.vault = vault
        self.file = file
        self.patience = patience
        self.now = now
        self.pause = pause
        self.open = open
        calls = GitHubSignInCalls(app: app, configuration: configuration, count: count)
        user = file.read()
    }

    /// `tell` hears of every change to `known` and of every new token, also when nobody asked, such as a renewal
    /// GitHub refused. Given when it is made where a change must not be missed: one made before this is told to nobody.
    func onChange(_ tell: @escaping @Sendable () -> Void) { onChange = tell }

    // MARK: Signing in and out

    /// Has the user approve TTYrant in the browser. One that fails leaves an earlier sign-in as it was.
    @discardableResult
    func signIn() async throws -> Standing {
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
            returningTo: listener.address, state: code.state, challenge: code.challenge)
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
            replace(with: new, user: GitHubUser(login: owner.login, id: owner.id))
        } catch {
            await calls.revoke(tokens.token)
            throw error
        }
        await save()
        return standing
    }

    /// Ends a sign-in that waits for the browser.
    func cancelSignIn() {
        attempt += 1
        listener?.stop()
        listener = nil
    }

    /// Forgets the sign-in, has the app remove it, and then tells GitHub,
    /// whether or not that can be reached. Throws when the app did not
    /// remove it: the app then does so itself, once the plugin is gone.
    func signOut() async throws {
        cancelSignIn()
        let old = try? current()
        replace(with: nil, user: nil)
        let removal = await vault.write(nil).result
        isSaved = (try? removal.get()) != nil
        if let token = old?.token, app.canSignIn { await calls.revoke(token) }
        guard isSaved else { throw AccountError.notRemoved }
    }

    private func replace(with new: GitHubSignIn?, user: GitHubUser?) {
        era += 1
        signIn = new
        set(user)
        isRead = true
        couldNotRead = false
        renewing = nil
        isSaved = false
        onChange()
    }

    private func set(_ new: GitHubUser?) {
        guard new != user else { return }
        user = new
        file.write(new)
    }

    // MARK: Using it

    /// How the account stands by what is known here, without asking GitHub.
    func known() throws -> Standing {
        _ = try current()
        return standing
    }

    /// Who is signed in, or has to sign in again, as far as that is kept:
    /// also when the sign-in itself could not be read.
    var knownUser: GitHubUser? { user }

    /// Whether the Keychain lacks the sign-in that is used.
    var isUnsaved: Bool { signIn != nil && !isSaved }

    /// Asks GitHub how the account stands.
    func check() async throws -> Standing {
        do {
            let token = try await token()
            let mine = era
            let owner: (login: String, id: Int?, scopes: [String]?)
            do {
                owner = try await calls.owner(of: token)
            } catch AccountError.expired {
                owner = try await calls.owner(of: try await self.token(insteadOf: token))
            }
            if mine == era { await take(owner) }
        } catch AccountError.signedOut, AccountError.expired {
            // Which of the two it is, is in the standing.
        }
        return standing
    }

    /// What GitHub says of whose the token is.
    private func take(_ owner: (login: String, id: Int?, scopes: [String]?)) async {
        guard var signIn else { return }
        set(GitHubUser(login: owner.login, id: owner.id ?? (user?.login == owner.login ? user?.id : nil)))
        guard signIn.login != owner.login || signIn.scopes != owner.scopes ?? signIn.scopes else { return }
        signIn.login = owner.login
        signIn.scopes = owner.scopes ?? signIn.scopes
        self.signIn = signIn
        isSaved = false
        onChange()
        await save()
    }

    /// What GitHub says of a token of the GitHub CLI's.
    enum OtherOwner: Equatable, Sendable {
        case known(login: String, id: Int)
        /// GitHub does not take the token any more.
        case refused
        /// GitHub did not say.
        case unknown
    }

    /// Whose token of the GitHub CLI's it is.
    nonisolated func owner(ofOther token: String) async -> OtherOwner {
        do {
            let owner = try await calls.owner(of: token, isOther: true)
            return owner.id.map { .known(login: owner.login, id: $0) } ?? .unknown
        } catch AccountError.expired {
            return .refused
        } catch {
            return .unknown
        }
    }

    /// A token that works, renewed first when its time is nearly up.
    func token() async throws -> String {
        guard let signIn = try current(), let token = signIn.token else { throw missing }
        if !isSaved, renewing == nil { await attemptSave() }
        guard let expires = signIn.expires, expires.timeIntervalSince(now()) < Self.margin else { return token }
        // Without the client secret GitHub's answer would not say that the
        // sign-in is bad, so it is not asked.
        guard app.canSignIn else {
            guard expires > now() else { throw AccountError.notInThisBuild }
            return token
        }
        do {
            return try await renewed(signIn)
        } catch AccountError.unreachable where expires > now() {
            // Good for a little longer; the next call tries again.
            return token
        }
    }

    /// For when GitHub did not take `refused`: another token, or `.expired` when there is none to be had.
    func token(insteadOf refused: String) async throws -> String {
        guard let signIn = try current(), let token = signIn.token else { throw missing }
        // Renewed since by somebody else.
        guard token == refused else { return token }
        guard app.canSignIn else { throw AccountError.notInThisBuild }
        return try await renewed(signIn)
    }

    /// Why there is no token.
    private var missing: AccountError { user?.expired == true ? .expired : .signedOut }

    private var standing: Standing {
        if let signIn { return .signedIn(login: signIn.login) }
        if let user, user.expired { return .expired(login: user.login) }
        return .signedOut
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
            await expire(old.login)
            throw AccountError.expired
        }
        signIn = new
        isSaved = false
        onChange()
        // Before anybody uses it: the old pair is dead already. It is used
        // all the same when the save fails, as holding it back gains nothing.
        await save()
        guard era == mine else { throw AccountError.canceled }
        return new
    }

    /// GitHub takes neither the token nor the one to renew it by. Nothing of
    /// the sign-in is kept: only who has to sign in again.
    private func expire(_ login: String) async {
        set(GitHubUser(login: login, id: user?.login == login ? user?.id : nil, expired: true))
        signIn = nil
        isSaved = false
        onChange()
        await save()
    }

    private func fill(_ signIn: inout GitHubSignIn, from tokens: GitHubSignInCalls.Tokens) {
        signIn.token = tokens.token
        signIn.expires = tokens.life.map { now().addingTimeInterval($0) }
        signIn.renewal = tokens.renewal
    }

    // MARK: Keeping it

    /// The sign-in, as the app gave it the first time. One that the app could
    /// not read is looked for again each time: what the app has is at hand,
    /// and it may have read it since. That it then can be is a change.
    private func current() throws -> GitHubSignIn? {
        if isRead { return signIn }
        let found: GitHubSignIn?
        do {
            found = try read()
        } catch {
            couldNotRead = true
            throw AccountError.unreadable
        }
        isRead = true
        if couldNotRead {
            couldNotRead = false
            onChange()
        }
        guard let found else {
            // Signed out, or removed by the app while the plugin could not.
            // One that expired stays, to say who has to sign in again.
            if let user, !user.expired { set(nil) }
            return nil
        }
        let id = user?.login == found.login ? user?.id : nil
        guard found.token != nil else {
            // Kept by a version that saved what GitHub had refused. It must
            // not count as a sign-in, so it goes.
            set(GitHubUser(login: found.login, id: id, expired: true))
            isSaved = false
            Task { await save() }
            return nil
        }
        signIn = found
        set(GitHubUser(login: found.login, id: id))
        if id == nil { Task { await learnUser() } }
        return found
    }

    /// Asks GitHub for the user's number, which a sign-in from before that was kept does not have.
    private func learnUser() async {
        guard let token = signIn?.token else { return }
        let mine = era
        guard let owner = try? await calls.owner(of: token), mine == era else { return }
        await take(owner)
    }

    private func read() throws -> GitHubSignIn? {
        guard let data = try vault.read() else { return nil }
        let found = try JSONDecoder().decode(GitHubSignIn.self, from: data)
        // A newer TTYrant's: not ours to guess at, or to write over.
        guard found.version <= GitHubSignIn.version else { throw AccountError.unreadable }
        return found
    }

    /// Has the app keep what is in memory. What could not be saved is tried
    /// again after a while, and then whenever a token is asked for.
    private func save() async {
        await attemptSave()
        guard !isSaved, retrying == nil else { return }
        retrying = Task {
            for delay in Self.retries {
                await self.pause(delay)
                guard await self.saveAgain() else { break }
            }
            await self.retried()
        }
    }

    /// Whether it still is not saved.
    private func saveAgain() async -> Bool {
        if !isSaved, renewing == nil { await attemptSave() }
        return !isSaved
    }

    private func retried() { retrying = nil }

    private func attemptSave() async {
        let mine = era
        let saving = signIn
        // Sent before this first waits, so saves arrive in the order they were made.
        let written = vault.write(saving.flatMap { try? JSONEncoder().encode($0) })
        let result = await written.result
        if era == mine, signIn == saving { isSaved = (try? result.get()) != nil }
    }

    // MARK: Stopping

    /// The plugin is stopping, and the app answers nothing any more. Waits for
    /// a renewal under way, as the old pair is dead once GitHub has answered,
    /// and sends what is not saved without waiting for an answer.
    func finish() async {
        _ = await renewing?.result
        guard isRead, !isSaved else { return }
        vault.send(signIn.flatMap { try? JSONEncoder().encode($0) })
    }
}
