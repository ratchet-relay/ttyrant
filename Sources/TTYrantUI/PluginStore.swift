import AppKit
import Observation
import PluginHost
import PluginKit
import SettingFields
import TTYrantKit

/// The plugins there are, whether each is on, and how it is doing.
@MainActor
@Observable
final class PluginStore {
    /// A plugin's row in Settings.
    @MainActor
    @Observable
    final class Entry: Identifiable {
        /// The name of its folder, which a plugin with a broken manifest has too.
        nonisolated let id: String
        /// Nil when its manifest cannot be used; `problem` says why.
        let supervisor: PluginSupervisor?
        let problem: String?
        fileprivate(set) var isOn = true
        fileprivate(set) var status = PluginSupervisor.Status.idle
        @ObservationIgnored fileprivate var file: WatchedFile?
        /// The settings file as it was read, so that saving one value keeps the rest.
        @ObservationIgnored fileprivate var settings: [String: JSON] = [:]

        /// The values of its fields, by id, without the secret ones.
        fileprivate(set) var values: [String: String] = [:]
        /// The secret ones, once they were read.
        fileprivate(set) var secrets: [String: String] = [:]
        /// The secret fields macOS did not let the app read.
        fileprivate(set) var unreadable: Set<String> = []
        /// Bumped by every change, so that values gathered before it are not taken for the latest.
        @ObservationIgnored fileprivate var revision = 0

        /// What its status rows say; nil until it has answered.
        fileprivate(set) var standing: Result<[String: PluginSettings.Answer], StandingProblem>?
        fileprivate(set) var isAsking = false
        @ObservationIgnored fileprivate var asks = 0
        /// The button whose work is under way.
        fileprivate(set) var pressed: String?
        /// What came of the last button, when it failed.
        fileprivate(set) var pressProblem: PressProblem?

        /// Nil until it was read, and when there is none.
        fileprivate(set) var logo: NSImage?
        /// Finds its tickets in a text; nil until its patterns have been tried.
        fileprivate(set) var tickets: TicketMatcher?

        fileprivate init(id: String, supervisor: PluginSupervisor?, problem: String?) {
            self.id = id
            self.supervisor = supervisor
            self.problem = problem
        }

        var name: String { supervisor?.plugin.manifest.name ?? id }
        var version: String? { supervisor?.plugin.manifest.version }
        var maker: String? { supervisor?.plugin.manifest.maker }
        var summary: String? { supervisor?.plugin.manifest.description }
    }

    private(set) var entries: [Entry] = []

    /// A folder with a plugin in it, and what stands against starting it.
    struct Source {
        var folder: URL
        var programFolder: URL?
        /// Whether it came with the app, which is what gets it the app's accounts.
        var isBundled = false
        var objection: @Sendable () -> String? = { nil }
    }

    /// The token of an account of the app's; nil when the user is not signed in.
    @ObservationIgnored var token: (PluginAccount) async -> String? = { _ in nil }
    @ObservationIgnored private let sources: () -> [Source]
    @ObservationIgnored private let folders: PluginFolders
    @ObservationIgnored private let settingsFolder: URL
    @ObservationIgnored private let patience: PluginSupervisor.Patience
    @ObservationIgnored private let secrets: SecretCache

    /// Does nothing until `start`.
    init(
        sources: @escaping () -> [Source] = { bundled + added },
        folders: PluginFolders = PluginFolders(root: ShellIntegration.standard.root.appendingPathComponent("plugins")),
        settingsFolder: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/ttyrant/plugins"),
        patience: PluginSupervisor.Patience = .init(),
        secrets: SecretStore = KeychainSecrets(service: KeychainSecrets.pluginService)
    ) {
        self.sources = sources
        self.folders = folders
        self.settingsFolder = settingsFolder
        self.patience = patience
        self.secrets = SecretCache(secrets)
    }

    /// The plugins that come with the app. Goes by their ids, so another put
    /// in the same folder is not looked at.
    static var bundled: [Source] {
        let app = Bundle.main.bundleURL
        #if DEBUG
        if app.pathExtension != "app" {
            // `swift run`: the manifests are in the sources and the programs beside this one.
            let root = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            return BundledPlugins.ids.map {
                Source(
                    folder: root.appendingPathComponent("Plugins/\($0)"),
                    programFolder: Bundle.main.executableURL?.deletingLastPathComponent(), isBundled: true)
            }
        }
        #endif
        return bundled(in: app)
    }

    static func bundled(in app: URL) -> [Source] {
        BundledPlugins.ids.map {
            Source(
                folder: BundledPlugins.folder(in: app).appendingPathComponent($0), isBundled: true,
                objection: { BundledPlugins.problem(in: app) })
        }
    }

    /// A debug build also takes the plugins in the folder `TTYRANT_PLUGINS_DIR`
    /// names. None can take the place of a bundled one: that comes first.
    private static var added: [Source] {
        #if DEBUG
        if let folder = ProcessInfo.processInfo.environment["TTYRANT_PLUGINS_DIR"] {
            return plugins(in: URL(fileURLWithPath: folder))
        }
        #endif
        return []
    }

    func start() {
        let folders = folders
        DispatchQueue.global(qos: .utility).async { folders.endLeftovers() }
        for source in sources() {
            let entry = makeEntry(source)
            // The first of two with one id is the one there is.
            guard !entries.contains(where: { $0.id == entry.id }) else { continue }
            entries.append(entry)
            guard let supervisor = entry.supervisor else { continue }
            let plugin = supervisor.plugin
            if plugin.manifest.logo != nil {
                Task { [weak entry] in
                    let data = await Task.detached(priority: .utility) { plugin.logo() }.value
                    entry?.logo = data.flatMap(NSImage.init(data:))
                }
            }
            let patterns = plugin.manifest.ticketPatterns
            if !patterns.isEmpty {
                Task { [weak entry] in
                    let matcher = await Task.detached(priority: .utility) { TicketMatcher(patterns) }.value
                    for (index, refusal) in matcher.refusals.sorted(by: { $0.key < $1.key }) {
                        supervisor.log.note("TTYrant was given the pattern \"\(patterns[index].label)\". \(refusal.sentence)")
                    }
                    entry?.tickets = matcher
                }
            }
            // Sites and account names are no secrets, but no other account needs them.
            let file = WatchedFile(
                url: settingsFolder.appendingPathComponent("\(entry.id)/settings.json"), format: .pluginSettings,
                isPrivate: true
            ) { [weak self, weak entry] data in
                guard let entry, entry.read(data) else { return }
                self?.changed(entry)
            }
            entry.file = file
            file.start()
        }
        entries.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// The plugins in a folder, each in one of its own.
    static func plugins(in folder: URL) -> [Source] {
        let found = try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
        return (found ?? []).filter(\.hasDirectoryPath).sorted { $0.path < $1.path }.map { Source(folder: $0) }
    }

    private func makeEntry(_ source: Source) -> Entry {
        do {
            let plugin = try Plugin(folder: source.folder, programFolder: source.programFolder)
            // The token can write to all of the user's code, and nothing limits
            // what a plugin does with it. So such a plugin is never started.
            if !source.isBundled, let account = plugin.manifest.accounts.first {
                return Entry(
                    id: plugin.manifest.id, supervisor: nil,
                    problem: "It asks for your \(account.name) account, which only the plugins that come with TTYrant can use.")
            }
            // Told of changes on any thread; what the status is by then is read on this one.
            let owner = Owner()
            let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
            let supervisor = PluginSupervisor(
                plugin, isOn: true, folders: folders, appVersion: version, patience: patience,
                objection: source.objection, settings: { await owner.settings() },
                accounts: { await owner.accounts() },
                onChange: { Task { @MainActor in owner.entry?.showStatus() } })
            let entry = Entry(id: plugin.manifest.id, supervisor: supervisor, problem: nil)
            owner.entry = entry
            owner.store = self
            return entry
        } catch {
            return Entry(id: source.folder.lastPathComponent, supervisor: nil, problem: "\(error)")
        }
    }

    /// Who a supervisor belongs to, made before either.
    @MainActor private final class Owner {
        weak var entry: Entry?
        weak var store: PluginStore?

        func settings() async -> [String: JSON] {
            guard let entry, let store else { return [:] }
            return await store.handed(to: entry)
        }

        func accounts() async -> [String: JSON] {
            guard let entry, let store else { return [:] }
            var accounts: [String: JSON] = [:]
            for account in entry.supervisor?.plugin.manifest.accounts ?? [] {
                if let token = await store.token(account) { accounts[account.rawValue] = ["token": .string(token)] }
            }
            return accounts
        }
    }

    func turn(_ entry: Entry, on: Bool) {
        guard on != entry.isOn else { return }
        entry.settings["enabled"] = .bool(on)
        entry.save()
        entry.show(isOn: on)
    }

    /// A token was renewed, or the user signed in or out: tells the plugins that run.
    func accountsChanged() {
        for entry in entries { Task { await entry.supervisor?.updateAccounts() } }
    }

    // MARK: Settings

    private static func account(_ entry: Entry, _ field: SettingField) -> String { "\(entry.id)/\(field.id)" }

    /// Takes a value the user set; empty for none. A running plugin hears of it at once.
    func set(_ value: String, for field: SettingField, of entry: Entry) {
        if field.kind == .secret {
            entry.unreadable.remove(field.id)
            entry.secrets[field.id] = value
            // Written also when it is the same, which makes the entry this app's own.
            guard secrets.set(value, for: Self.account(entry, field)) else { return }
        } else {
            guard value != entry.values[field.id] ?? "" else { return }
            entry.store(value, for: field)
        }
        changed(entry)
    }

    /// Reads the secrets for the form to show, which may wait for macOS's prompt.
    func loadSecrets(of entry: Entry) async {
        for field in entry.form?.fields ?? [] where field.kind == .secret {
            do {
                let value = try await secrets.secret(Self.account(entry, field)) ?? ""
                entry.unreadable.remove(field.id)
                if entry.secrets[field.id] != value { entry.secrets[field.id] = value }
            } catch {
                entry.unreadable.insert(field.id)
                entry.supervisor?.log.note("TTYrant could not read \"\(field.label)\" from the Keychain.")
            }
        }
    }

    /// The values the plugin is given: its own only, each checked.
    private func handed(to entry: Entry) async -> [String: JSON] {
        guard let form = entry.form else { return [:] }
        while true {
            let revision = entry.revision
            await loadSecrets(of: entry)
            // Changed while the Keychain was read: gather them again.
            guard revision == entry.revision else { continue }
            return form.handed(entry.allValues)
        }
    }

    private func changed(_ entry: Entry) {
        entry.revision += 1
        guard let supervisor = entry.supervisor, supervisor.isUp else { return }
        Task {
            supervisor.update(await handed(to: entry))
            if entry.standing != nil { await ask(entry) }
        }
    }

    /// Has the plugin say what its status rows show, starting it if need be.
    func ask(_ entry: Entry) async {
        guard let form = entry.form, form.hasStatus, entry.isOn, !entry.canRestart, let supervisor = entry.supervisor
        else { return }
        entry.asks += 1
        let ask = entry.asks
        entry.isAsking = true
        let standing: Result<[String: PluginSettings.Answer], StandingProblem>
        do {
            standing = .success(form.answers(try await supervisor.call(PluginSettings.status)))
        } catch {
            standing = .failure(.init(text: Self.describe(error, entry)))
        }
        // Asked again since: that answer is the one to show.
        guard ask == entry.asks else { return }
        entry.isAsking = false
        // Left the page, which asks again when it is back.
        if !Task.isCancelled { entry.standing = standing }
    }

    func press(_ button: PluginSettings.Request, of entry: Entry) {
        guard entry.pressed == nil, let supervisor = entry.supervisor else { return }
        entry.pressed = button.id
        entry.pressProblem = nil
        Task {
            do {
                _ = try await supervisor.call(PluginSettings.press, ["button": .string(button.id)])
            } catch {
                entry.pressProblem = PressProblem(button: button.id, text: Self.describe(error, entry))
            }
            entry.pressed = nil
            await ask(entry)
        }
    }

    struct PressProblem: Equatable {
        /// The id of the button, for the message to show beside it.
        var button: String
        var text: String
    }

    struct StandingProblem: Error, Equatable {
        var text: String
    }

    /// Why the plugin did not answer, for the user.
    private static func describe(_ error: any Error, _ entry: Entry) -> String {
        guard let error = error as? PluginError else { return error.localizedDescription }
        let (what, outcome): (String, PluginError.Outcome) =
            switch error {
            case .notDeclared: ("\(entry.name) cannot do this.", .notSent)
            case .off: ("\(entry.name) is off.", .notSent)
            case .refused(_, let message): (message, .nothingChanged)
            case .timedOut(let outcome): ("\(entry.name) took too long.", outcome)
            case .canceled(let outcome): ("Canceled.", outcome)
            case .ended(.unfit(let reason), let outcome): (reason, outcome)
            case .ended(_, let outcome): ("\(entry.name) stopped working.", outcome)
            case .busy: ("\(entry.name) is busy.", .notSent)
            case .tooFarBehind(let outcome): ("\(entry.name) sent too much at once.", outcome)
            }
        return outcome == .unknown ? "\(what) It is not known whether it went through." : what
    }

    /// Stops them as the app quits. Waits for them, half a second at most.
    func stopForQuit() {
        for entry in entries { entry.file?.flush() }
        secrets.flush()
        PluginSupervisor.stopForQuit(entries.compactMap(\.supervisor))
    }
}

extension PluginStore.Entry {
    /// Whether a value of a field is not what it was.
    fileprivate func read(_ data: Data?) -> Bool {
        settings = data.flatMap { try? JSONDecoder().decode([String: JSON].self, from: $0) } ?? [:]
        show(isOn: settings["enabled"] != false)
        let read = form?.values(from: settings["settings"]) ?? [:]
        guard read != values else { return false }
        values = read
        return true
    }

    fileprivate func save() {
        if let data = try? JSONEncoder().encode(settings) { file?.write(data) }
    }

    /// Keeps what the file has besides the plugin's fields, but never a secret.
    fileprivate func store(_ value: String, for field: SettingField) {
        values[field.id] = value.isEmpty ? nil : value
        var stored: [String: JSON] = [:]
        if case .object(let old) = settings["settings"] { stored = old }
        stored[field.id] = form?.stored(value, for: field)
        for field in form?.fields ?? [] where field.kind == .secret { stored[field.id] = nil }
        settings["settings"] = .object(stored)
        save()
    }

    /// The settings it declares.
    var form: PluginSettings? { supervisor?.plugin.manifest.settings }

    var allValues: [String: String] { values.merging(secrets) { _, secret in secret } }

    fileprivate var isTicketSource: Bool { supervisor?.plugin.manifest.declares(nil, for: "tickets") ?? false }

    /// The app's accounts it uses. One that is off uses none.
    var accounts: [PluginAccount] { isOn ? supervisor?.plugin.manifest.accounts ?? [] : [] }

    /// Whether there are settings to show. One that is off keeps them out of sight.
    var hasSettings: Bool { isOn && form?.items.isEmpty == false }

    /// Stands in for a logo.
    var icon: Icon { isTicketSource ? .ticket : .plug }

    /// Whether the user should look at it.
    var needsAttention: Bool { problem != nil || canRestart }

    fileprivate func show(isOn: Bool) {
        self.isOn = isOn
        supervisor?.turn(on: isOn)
        showStatus()
    }

    fileprivate func showStatus() {
        if let supervisor, status != supervisor.status { status = supervisor.status }
    }

    /// What it has the app look for, and why the app does not when it won't.
    var lookedFor: [(label: String, places: String, refusal: String?)] {
        (supervisor?.plugin.manifest.ticketPatterns ?? []).enumerated().map { index, pattern in
            let places = TicketPattern.Place.allCases.filter(pattern.places.contains).map(\.name)
            return (
                pattern.label, "In \(places.formatted(.list(type: .and).locale(Locale(identifier: "en_US"))))",
                tickets?.refusals[index]?.sentence
            )
        }
    }

    /// How it is doing, in words.
    var statusText: String {
        if let problem { return problem }
        return switch status {
        case .off: "Off"
        case .idle: "Starts when it is needed"
        case .starting: "Starting…"
        case .running: "Running"
        case .stopped(.unfit(let reason)): reason
        case .stopped(let ending): "\(name) stopped working. \(ending.sentence)"
        }
    }

    var canRestart: Bool {
        if case .stopped = status { true } else { false }
    }
}

extension TicketPattern.Place {
    fileprivate var name: String {
        switch self {
        case .prompt: "prompts"
        case .branch: "branch names"
        case .title: "titles of an agent's pull requests"
        case .pasted: "what you paste to add a ticket"
        }
    }
}

extension TicketMatcher.Refusal {
    fileprivate var sentence: String {
        switch self {
        case .matchesTooMuch: "Not used: it matches too much ordinary text."
        case .tooSlow: "Not used: it takes too long."
        case .invalid: "Not used: it is not a valid regular expression."
        }
    }
}
