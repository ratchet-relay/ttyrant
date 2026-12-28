import AppKit
import Observation
import os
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
        /// Whether the user installed it from a file, and so can remove it.
        fileprivate(set) var isInstalled = false
        /// Whether it is one of those the app brings along, whatever its signature says.
        fileprivate(set) var cameWithApp = false
        /// Whether it came with the app, which is as it was signed.
        fileprivate(set) var isOurs = false
        /// Who signed its program, when Apple vouches for that.
        fileprivate(set) var developer: PluginDeveloper?
        fileprivate(set) var isOn = true
        fileprivate(set) var status = PluginSupervisor.Status.idle
        /// Whether calls failed as it could not be checked, and it has not run since.
        @ObservationIgnored fileprivate var wasWaiting = false
        @ObservationIgnored fileprivate var file: WatchedFile?
        @ObservationIgnored fileprivate var onTurned: () -> Void = {}
        /// The settings file as it was read, so that saving one value keeps the rest.
        @ObservationIgnored fileprivate var settings: [String: JSON] = [:]

        /// The values of its fields, by id, without the secret ones.
        fileprivate(set) var values: [String: String] = [:]
        /// The secret ones, once they were read.
        fileprivate(set) var secrets: [String: String] = [:]
        /// Whether they were, so that one that is missing is known to be.
        fileprivate(set) var hasReadSecrets = false
        /// The secret fields macOS did not let the app read.
        fileprivate(set) var unreadable: Set<String> = []
        /// Whether those are being read again at the user's word.
        fileprivate(set) var isReadingAgain = false
        /// Whether a setting the app had for itself was looked for, to carry it over.
        @ObservationIgnored fileprivate var hasCarriedSetting = false
        /// What it has asked of its platform since it started, once it said so.
        fileprivate(set) var usage: PluginUsage?
        /// Bumped by every change, so that values gathered before it are not taken for the latest.
        @ObservationIgnored fileprivate var revision = 0

        /// What its status rows say; nil until it has answered.
        fileprivate(set) var standing: Result<[String: PluginSettings.Answer], StandingProblem>?
        fileprivate(set) var isAsking = false
        @ObservationIgnored fileprivate var asks = 0
        /// The button whose work is under way.
        fileprivate(set) var pressed: String?
        /// That work, for the user to cancel.
        @ObservationIgnored fileprivate var pressing: Task<Void, Never>?
        /// What came of the last button, when it failed.
        fileprivate(set) var pressProblem: PressProblem?

        /// Nil until it was read, and when its manifest cannot be used.
        fileprivate(set) var logo: NSImage?
        /// Stands for it at the size of text, in the color of that; nil for one that has none.
        fileprivate(set) var mark: NSImage?
        /// Finds its tickets in a text; nil until its patterns have been tried.
        fileprivate(set) var tickets: TicketMatcher?
        /// What the plugin last filled the blanks of its patterns with.
        @ObservationIgnored fileprivate var blanks: [String: [String]] = [:]
        @ObservationIgnored fileprivate var filledAt: Date?
        /// Has the plugin fill them again from time to time, while it runs.
        @ObservationIgnored fileprivate var filling: Task<Void, Never>?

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
    struct Source: Sendable {
        var folder: URL
        var programFolder: URL?
        /// Whether the user installed it from a file.
        var isInstalled = false
        /// Whether it came with the app, which is what lets it have an account.
        var isBundled = false
        var objection: @Sendable () -> PluginObjection? = { nil }
    }

    /// What a setting was that the app had for itself and a plugin has now, for
    /// the one time it is carried over; nil when the user never set it.
    @ObservationIgnored var formerSetting: (BundledPlugins.FormerSetting) -> JSON? = { _ in nil }
    /// Called with a plugin's id when the user has signed in to its account with its button.
    @ObservationIgnored var onSignedIn: (String) -> Void = { _ in }
    /// A plugin, by its id, has news of a role it has.
    @ObservationIgnored var onUpdate: (String, PluginUpdate) -> Void = { _, _ in }
    /// The plugins that have pull requests and are on may be others now.
    @ObservationIgnored var onPullPluginsChanged: () -> Void = {}
    /// How things stand in the app, for the plugins that are told of it.
    @ObservationIgnored private var context = PluginContext()
    @ObservationIgnored private var contextTickets = PluginTickets()
    /// Called when there may be tickets to find that could not be before: a
    /// plugin is ready or was turned on, or an account has changed.
    @ObservationIgnored var onTicketsReady: () -> Void = {}
    /// Called with a plugin's id when the user signed in to its own account, or out of it.
    @ObservationIgnored var onAccountChanged: (String) -> Void = { _ in }
    @ObservationIgnored private let sources: () -> [Source]
    @ObservationIgnored private let folders: PluginFolders
    /// What is wrong with plugins that have no log of their own, as they cannot be started.
    @ObservationIgnored let problems: PluginLog
    @ObservationIgnored private let settingsFolder: URL
    @ObservationIgnored private let patience: PluginSupervisor.Patience
    @ObservationIgnored private let secrets: SecretCache
    /// The one path every write of a kept secret takes, by its name in the
    /// Keychain: the plugin's saves, in the order they were received, and the
    /// app's own removal behind them. A secret the user types in never goes
    /// this way, and no plugin can have one of those kept.
    @ObservationIgnored private let saves = InOrder<String>()
    /// Opens a page in the browser for a plugin that may have it opened: whether it did.
    @ObservationIgnored private let openPage: @Sendable (URL) async -> Bool
    /// Where the app kept a secret for itself that is a plugin's now, by the old entry's service.
    @ObservationIgnored private let formerSecrets: @Sendable (String) -> any SecretStore
    /// The fields, by their names in the Keychain, whose old entry is known to be gone.
    @ObservationIgnored private var carriedOver: Set<String> = []

    /// Does nothing until `start`.
    init(
        sources: @escaping () -> [Source] = { bundled + added },
        folders: PluginFolders = PluginFolders(root: ShellIntegration.standard.root.appendingPathComponent("plugins")),
        settingsFolder: URL = ShellIntegration.configFolder.appendingPathComponent("plugins"),
        patience: PluginSupervisor.Patience = .init(),
        secrets: SecretStore = KeychainSecrets(service: KeychainSecrets.pluginService),
        formerSecrets: @escaping @Sendable (String) -> any SecretStore = { KeychainSecrets(service: KeychainSecrets.service(named: $0)) },
        openPage: @escaping @Sendable (URL) async -> Bool = { url in await MainActor.run { NSWorkspace.shared.open(url) } }
    ) {
        self.sources = sources
        self.folders = folders
        problems = folders.problems
        self.settingsFolder = settingsFolder
        self.patience = patience
        self.secrets = SecretCache(secrets)
        self.openPage = openPage
        self.formerSecrets = formerSecrets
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
        for (old, new) in BundledPlugins.renamed { rename(old, to: new) }
        let folders = folders
        PluginInstaller(folders: folders).clearIncoming()
        DispatchQueue.global(qos: .utility).async { folders.endLeftovers() }
        for source in sources() + installed { add(source) }
        sort()
        onPullPluginsChanged()
    }

    /// Gives a plugin what was saved for it under an id it had before. A copy:
    /// an installed app that shares the settings may still have it under the old one.
    private func rename(_ old: String, to new: String) {
        let files = FileManager.default
        for folder in [settingsFolder, folders.root.appendingPathComponent("data")] {
            let (from, to) = (folder.appendingPathComponent(old), folder.appendingPathComponent(new))
            // What the new one has saved since is not written over.
            guard files.fileExists(atPath: from.path), !files.fileExists(atPath: to.path) else { continue }
            do { try files.copyItem(at: from, to: to) } catch {
                problems.note("What \(old) had saved could not be given to \(new): \(error.localizedDescription)")
            }
        }
    }

    private func sort() {
        entries.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func add(_ source: Source) {
        let entry = makeEntry(source)
        // The first of two with one id is the one there is.
        guard !entries.contains(where: { $0.id == entry.id }) else { return }
        entry.isInstalled = source.isInstalled
        entry.cameWithApp = source.isBundled
        if source.isInstalled { entry.developer = PluginInstaller.developer(of: source.folder) }
        entries.append(entry)
        if let supervisor = entry.supervisor {
            let plugin = supervisor.plugin
            if source.isBundled {
                Task { [weak entry, patience] in
                    var delay = patience.retry
                    while entry != nil {
                        let objection = await BundledPlugins.ask(source.objection)
                        guard case .unknown = objection else {
                            entry?.isOurs = objection == nil
                            return
                        }
                        try? await Task.sleep(for: .seconds(delay))
                        delay = min(delay * 2, patience.longestRetry)
                    }
                }
            }
            Task { [weak entry] in
                let (logo, mark) = await Task.detached(priority: .utility) { (plugin.logo(), plugin.mark()) }.value
                entry?.logo = logo.flatMap(NSImage.init(data:))
                entry?.mark = mark.flatMap(NSImage.init(data:)).flatMap { $0.isValid ? $0 : nil }
            }
            if !plugin.manifest.ticketPatterns.isEmpty { Task { await prepareMatcher(of: entry) } }
            let file = WatchedFile(
                url: settingsFolder.appendingPathComponent("\(entry.id)/settings.json"), format: .pluginSettings
            ) { [weak self, weak entry] data in
                guard let entry else { return }
                let before = entry.finds(with: entry.values)
                let isAnother = entry.read(data)
                // After the file was read, so that a value the plugin has is never written over.
                let isCarried = self?.carryOverSetting(of: entry) ?? false
                guard isAnother || isCarried else { return }
                self?.changed(entry, onlyPace: entry.finds(with: entry.values) == before)
            }
            entry.onTurned = { [weak self] in self?.onPullPluginsChanged() }
            entry.file = file
            file.start()
            // Only now is it known whether it is on: the context can start it.
            supervisor.update(contextTickets.added(to: context, for: entry.id))
            keepFilled(entry)
        }
    }

    /// Tries the patterns with what fills their blanks now.
    private func prepareMatcher(of entry: Entry) async {
        guard let supervisor = entry.supervisor else { return }
        let patterns = supervisor.plugin.manifest.ticketPatterns
        let blanks = entry.blanks
        let matcher = await Task.detached(priority: .utility) { TicketMatcher(patterns, blanks: blanks) }.value
        // Filled anew since: that one is the one to use.
        guard blanks == entry.blanks else { return }
        for (index, refusal) in matcher.refusals.sorted(by: { $0.key < $1.key })
        where entry.tickets?.refusals[index] != refusal {
            supervisor.log.note("TTYrant was given the pattern \"\(patterns[index].label)\", which is not used: \(refusal.sentence)")
        }
        entry.tickets = matcher
        onTicketsReady()
    }

    /// How long what fills the blanks is used before the plugin is asked again.
    private static let fillTime: TimeInterval = 60 * 60

    /// Fills the blanks of its patterns with what was saved, if that is of the
    /// settings it has now.
    private func keepFilled(_ entry: Entry) {
        entry.filling?.cancel()
        entry.filling = nil
        let saved = entry.isOn && entry.mayBeSignedIn ? folders.savedBlanks(of: entry.id) : nil
        let usable = saved.flatMap { entry.finds(with: $0.settings) == entry.finds(with: entry.values) ? $0 : nil }
        entry.filledAt = usable?.at
        fill(entry, with: usable?.blanks ?? [:])
        refill(entry)
    }

    /// Has the plugin fill the blanks when that was a while ago, and every
    /// hour. Only while it runs: it is not started for this, as that has its
    /// secrets read, which a launch must not do.
    private func refill(_ entry: Entry) {
        guard entry.filling == nil, entry.isOn, entry.mayBeSignedIn, let supervisor = entry.supervisor,
            supervisor.status == .running, let source = TicketSource(supervisor),
            supervisor.plugin.manifest.ticketPatterns.contains(where: { !$0.blanks.isEmpty })
        else { return }
        entry.filling = Task { [weak self, weak entry] in
            // Slower each time: a sign-in that is refused is not to be tried every minute.
            var retry: TimeInterval = 60
            while !Task.isCancelled {
                // A time ahead of the clock's says nothing.
                let age = entry?.filledAt.map { -$0.timeIntervalSinceNow } ?? .infinity
                var delay = age < 0 ? 0 : Self.fillTime - age
                if delay <= 0 {
                    guard supervisor.status == .running else { break }
                    do {
                        let blanks = try await source.blanks(again: entry?.blanks.isEmpty == false)
                        guard !Task.isCancelled, let self, let entry else { return }
                        entry.filledAt = Date()
                        folders.save(SavedBlanks(blanks: blanks, settings: entry.values, at: Date()), of: entry.id)
                        fill(entry, with: blanks)
                        retry = 60
                        delay = Self.fillTime
                    } catch {
                        // Starting it had the secrets read, and there may be none.
                        guard entry?.mayBeSignedIn == true else { break }
                        delay = retry
                        retry = min(retry * 2, Self.fillTime)
                    }
                }
                try? await Task.sleep(for: .seconds(delay))
            }
            // One that was canceled has been replaced.
            if !Task.isCancelled { entry?.filling = nil }
        }
    }

    private func fill(_ entry: Entry, with blanks: [String: [String]]) {
        guard blanks != entry.blanks else { return }
        entry.blanks = blanks
        Task { await prepareMatcher(of: entry) }
    }

    /// The plugins in a folder, each in one of its own.
    static func plugins(in folder: URL) -> [Source] {
        let found = try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
        return (found ?? []).filter(\.hasDirectoryPath).sorted { $0.path < $1.path }.map { Source(folder: $0) }
    }

    private var installed: [Source] {
        Self.plugins(in: folders.installed).map { Source(folder: $0.folder, isInstalled: true) }
    }

    // MARK: Installing

    /// Unpacks an archive and checks the plugin in it, for the user to agree to.
    func examine(_ archive: URL) async throws -> PluginPackage {
        let taken = Set(entries.filter { !$0.isInstalled }.map(\.id))
        let installer = PluginInstaller(folders: folders, isPicture: { NSImage(data: $0)?.isValid == true })
        do {
            return try await Task.detached { try installer.examine(archive, taken: taken) }.value
        } catch {
            note(error, of: archive.lastPathComponent)
            throw error
        }
    }

    /// Installs what the user agreed to. An update keeps the settings.
    func install(_ package: PluginPackage) async throws {
        let installer = PluginInstaller(folders: folders)
        try await change(package.plugin.manifest.id) { try installer.install(package) }
    }

    private func note(_ error: any Error, of name: String) {
        guard let detail = (error as? PluginManifest.Problem)?.detail else { return }
        problems.note("\(name): \(detail)")
    }

    func discard(_ package: PluginPackage) {
        let installer = PluginInstaller(folders: folders)
        Task.detached { installer.discard(package) }
    }

    /// Removes a plugin the user installed, with its settings, secrets and data.
    func remove(_ entry: Entry) async throws {
        guard entry.isInstalled else { return }
        let installer = PluginInstaller(folders: folders)
        let id = entry.id
        try await change(id) { try installer.remove(id) }
        // Its process is gone by now. Behind what it had kept last, or that would come back.
        for field in entry.form?.secretFields ?? [] { await remove(field, of: entry) }
        try? FileManager.default.removeItem(at: settingsFolder.appendingPathComponent(id))
    }

    /// Stops an installed plugin, changes its files and shows what is there then, also when the change failed.
    private func change(_ id: String, _ work: @escaping @Sendable () throws -> Void) async throws {
        let old = entries.first { $0.id == id }
        old?.file?.flush()
        old?.filling?.cancel()
        // Else a change of its settings turns it on again.
        old?.file?.stop()
        old?.file = nil
        let supervisor = old?.supervisor
        let result = await Task.detached {
            if let supervisor {
                // Until its process is gone, so that what it has kept by then is not lost, and
                // nothing of it is left to run from files that change under it.
                supervisor.turn(on: false)
                await supervisor.gone()
                // What it still had to write to its log is written before that goes.
                await supervisor.log.prepareToShow()
            }
            return Result { try work() }
        }.value
        entries.removeAll { $0.id == id }
        if let source = installed.first(where: { $0.folder.lastPathComponent == id }) { add(source) }
        sort()
        onPullPluginsChanged()
        try result.get()
    }

    private func makeEntry(_ source: Source) -> Entry {
        do {
            let plugin = try Plugin(folder: source.folder, programFolder: source.programFolder)
            if !source.isBundled, let problem = plugin.manifest.accountProblem {
                return Entry(id: plugin.manifest.id, supervisor: nil, problem: "\(problem)")
            }
            // Told of changes on any thread; what the status is by then is read on this one.
            let owner = Owner()
            let (saves, id, openPage) = (saves, plugin.manifest.id, openPage)
            let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
            let supervisor = PluginSupervisor(
                plugin, isOn: true, folders: folders, appVersion: version, patience: patience,
                objection: source.objection, settings: { await owner.settings() },
                onUpdate: { update in Task { @MainActor in owner.updated(update) } },
                // On the plugin's queue, as the line is received: under way from here on.
                onKeep: { field, value, done in saves.add("\(id)/\(field)") { done(await owner.keep(value, in: field)) } },
                onOpen: openPage,
                onChange: { Task { @MainActor in owner.showStatus() } })
            let entry = Entry(id: plugin.manifest.id, supervisor: supervisor, problem: nil)
            owner.entry = entry
            owner.store = self
            return entry
        } catch {
            let id = source.folder.lastPathComponent
            note(error, of: id)
            return Entry(id: id, supervisor: nil, problem: "\(error)")
        }
    }

    /// Who a supervisor belongs to, made before either.
    @MainActor private final class Owner {
        weak var entry: Entry?
        weak var store: PluginStore?

        func showStatus() {
            guard let entry else { return }
            entry.showStatus()
            store?.refill(entry)
            if case .waiting = entry.status {
                entry.wasWaiting = true
            } else if entry.status == .running, entry.wasWaiting {
                entry.wasWaiting = false
                store?.recovered(entry)
            }
        }

        func updated(_ update: PluginUpdate) {
            // One turned off meanwhile has nothing to say.
            guard let entry, entry.isOn else { return }
            guard update.role != PluginUsage.role else { return entry.take(update.content) }
            store?.onUpdate(entry.id, update)
        }

        func settings() async -> PluginSettingValues {
            guard let entry, let store else { return .init() }
            return await store.handed(to: entry)
        }

        /// Why it was not kept; nil when it was.
        func keep(_ value: String?, in field: String) async -> String? {
            guard let entry, let store else { return "TTYrant no longer has this plugin." }
            return await store.write(value, to: field, of: entry)
        }
    }

    func turn(_ entry: Entry, on: Bool) {
        guard on != entry.isOn else { return }
        entry.settings["enabled"] = .bool(on)
        entry.save()
        entry.show(isOn: on)
        keepFilled(entry)
        if on { onTicketsReady() }
    }

    // MARK: Events

    /// Tells the plugins that list this event.
    func send(_ event: PluginEvent) {
        for entry in entries where entry.isOn { entry.supervisor?.send(event) }
    }

    /// Tells the plugins that list events, or have pull requests or tickets, how things stand.
    func update(_ context: PluginContext, _ tickets: PluginTickets = PluginTickets()) {
        (self.context, contextTickets) = (context, tickets)
        for entry in entries { entry.supervisor?.update(tickets.added(to: context, for: entry.id)) }
    }

    // MARK: Pull requests

    /// Those that are on and have pull requests, by their ids.
    var pullPlugins: Set<String> {
        Set(entries.filter { $0.isOn && $0.supervisor?.plugin.manifest.declares(nil, for: PullSource.role) == true }.map(\.id))
    }

    /// The commands that publish from a working tree, as the manifests of those plugins list them.
    var pullCommands: [[String]] {
        let ids = pullPlugins
        return entries.filter { ids.contains($0.id) }.flatMap { $0.supervisor?.plugin.manifest.pullCommands ?? [] }
    }

    /// Finds the URLs of the plugins' pull requests, also of those that are
    /// off: it takes nothing of them but their manifests.
    var pullURLs: PullURLs { PullURLs(entries.flatMap { $0.supervisor?.plugin.manifest.pullPatterns ?? [] }) }

    /// Has all of them look at an agent's pull requests now. What keeps one
    /// from it is in its log, and in the pull requests' lines.
    func refreshPulls(of agent: String) async {
        let ids = pullPlugins
        let supervisors = entries.filter { ids.contains($0.id) }.compactMap(\.supervisor)
        await withTaskGroup { group in
            for supervisor in supervisors {
                group.addTask {
                    do { try await PullSource(supervisor)?.refresh(agent: agent) } catch {
                        supervisor.log.note("It could not check the pull requests: \(error)")
                    }
                }
            }
        }
    }

    /// Whether a plugin is on and its ticket patterns are still being prepared.
    func isStartingTickets(_ id: String) -> Bool {
        entries.contains {
            $0.id == id && $0.isOn && $0.tickets == nil && $0.supervisor?.plugin.manifest.ticketPatterns.isEmpty == false
        }
    }

    /// Those that are on and find tickets.
    var ticketPlugins: [TicketPlugin] {
        entries.compactMap { entry -> TicketPlugin? in
            guard entry.isOn, let matcher = entry.tickets, let supervisor = entry.supervisor,
                let source = TicketSource(supervisor)
            else { return nil }
            var plugin = TicketPlugin(
                id: entry.id, name: entry.name, matcher: matcher,
                resolve: { try await source.resolve($0, from: $1, remote: $2) }, ticket: { try await source.ticket($0) },
                note: { supervisor.log.note($0) })
            if source.readsComments { plugin.comments = { try await source.comments(on: $0) } }
            if source.changesStatus {
                plugin.moves = { try await source.moves(of: $0) }
                plugin.move = { try await source.move($0, by: $1) }
            }
            if source.addsComments { plugin.addComment = { try await source.addComment($1, to: $0, under: $2) } }
            plugin.replies = source.replies
            plugin.describe = { Self.describe($0, entry) }
            return plugin
        }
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
        changed(entry, onlyPace: entry.form?.paceFields.contains(field.id) == true)
    }

    /// Reads the secrets for the form to show, which may wait for macOS's
    /// prompt. The plugin hears of those that could not be read before.
    func loadSecrets(of entry: Entry) async {
        let wasUnreadable = !entry.unreadable.isEmpty
        await readSecrets(of: entry)
        guard wasUnreadable, entry.unreadable.isEmpty else { return }
        if let supervisor = entry.supervisor, supervisor.isUp { supervisor.update(await handed(to: entry)) }
        keepFilled(entry)
        // What was waiting for them can be asked now.
        onTicketsReady()
        if entry.isSignedIn || entry.standing != nil || entry.hasButtonAccount { await ask(entry) }
    }

    /// Why a plugin, by its id, was not given a secret of its own that may well be there.
    func signInTrouble(of id: String) -> SignInTrouble? {
        guard let entry = entries.first(where: { $0.id == id }), entry.isOn, !entry.unreadable.isEmpty else { return nil }
        return SignInTrouble(
            message: "The \(entry.ownAccount?.name ?? entry.name) sign-in could not be read from the Keychain.",
            isBusy: entry.isReadingAgain, tryAgain: { Task { await self.readAgain(entry) } })
    }

    func readAgain(_ entry: Entry) async {
        guard !entry.isReadingAgain else { return }
        entry.isReadingAgain = true
        await loadSecrets(of: entry)
        entry.isReadingAgain = false
    }

    private func readSecrets(of entry: Entry) async {
        for field in entry.form?.secretFields ?? [] {
            do {
                // What the plugin has asked to have kept is written first. A save that comes
                // after this bumps the revision, and the values are gathered again. Looked at
                // before waiting: with nothing under way, this must not let go of the main actor,
                // as callers count on reading secrets that are known already without a pause.
                let name = Self.account(entry, field)
                if saves.isUnderWay(name) { await saves.settle(name) }
                var value = try await secrets.secret(Self.account(entry, field)) ?? ""
                if let former = BundledPlugins.formerSecrets[entry.id], former.field == field.id, !carriedOver.contains(name) {
                    value = try await carryOver(former, to: field, of: entry, has: value)
                }
                entry.unreadable.remove(field.id)
                if entry.secrets[field.id] != value { entry.secrets[field.id] = value }
            } catch {
                entry.unreadable.insert(field.id)
                entry.supervisor?.log.note("TTYrant could not read \"\(field.label)\" from the Keychain.")
            }
        }
        if !entry.hasReadSecrets { entry.hasReadSecrets = true }
    }

    // MARK: What the app had for itself

    private struct NotCarriedOver: Error {}

    /// Gives a plugin the secret the app kept for itself before it was the
    /// plugin's, so that nobody has to sign in again. `value` is what the
    /// plugin's own entry has, read just now; returns what it has after.
    ///
    /// The plugin's own wins and the old one goes. Else the old one is copied
    /// as it is, by the path the plugin's saves take, and removed only once
    /// that is written: cut off at any point, the next reading starts over or
    /// finds both. Throws when the old one could not be read or the copy not
    /// written. The field then counts as one that could not be read: taken for
    /// "no sign-in", the plugin might use another user's.
    private func carryOver(
        _ former: BundledPlugins.FormerSecret, to field: SettingField, of entry: Entry, has value: String
    ) async throws -> String {
        let old = formerSecrets(former.service)
        let name = Self.account(entry, field)
        @Sendable func remove() async -> Bool {
            await Task.detached { (try? old.setSecret(nil, for: former.account)) != nil }.value
        }
        if !value.isEmpty {
            // Left there by a removal that failed, or by an older build that signed in since.
            if await remove() { carriedOver.insert(name) }
            return value
        }
        let found: String?
        do {
            found = try await Task.detached { try old.secret(former.account) }.value
        } catch {
            entry.supervisor?.log.note("TTYrant could not read the sign-in an earlier version kept, to carry it over.")
            throw NotCarriedOver()
        }
        guard let found, !found.isEmpty else {
            carriedOver.insert(name)
            return value
        }
        let problem = OSAllocatedUnfairLock<String?>(initialState: nil)
        saves.add(name) { [weak self, weak entry] in
            guard let self, let entry else { return problem.withLock { $0 = "gone" } }
            let failure = await self.write(found, to: field.id, of: entry)
            problem.withLock { $0 = failure }
        }
        await saves.settle(name)
        guard problem.withLock({ $0 }) == nil else {
            entry.supervisor?.log.note("TTYrant could not carry over the sign-in an earlier version kept.")
            throw NotCarriedOver()
        }
        entry.supervisor?.log.note("TTYrant carried over the sign-in an earlier version kept.")
        if await remove() { carriedOver.insert(name) }
        return found
    }

    /// Removes the secret the app kept for itself, which a removal that failed
    /// may have left: signed out of, it must not come back.
    private func removeFormerSecret(of entry: Entry) async {
        guard let former = BundledPlugins.formerSecrets[entry.id] else { return }
        let old = formerSecrets(former.service)
        _ = await Task.detached { try? old.setSecret(nil, for: former.account) }.value
    }

    /// Gives a plugin, once, the value of a setting the app had for itself
    /// before it was the plugin's. Whether it did: not when the plugin has a
    /// value of its own, and not when the user never set the old one.
    private func carryOverSetting(of entry: Entry) -> Bool {
        guard let former = BundledPlugins.formerSettings[entry.id], !entry.hasCarriedSetting else { return false }
        entry.hasCarriedSetting = true
        guard let field = entry.form?.fields.first(where: { $0.id == former.field }), field.kind != .secret,
            entry.values[field.id] == nil, let old = formerSetting(former), let values = entry.form?.values(from: .object([field.id: old])),
            let value = values[field.id]
        else { return false }
        entry.store(value, for: field)
        return true
    }

    // MARK: Its account

    /// Takes what the user signs in with, all at once, so that a secret never
    /// goes with half of what was typed. Whether it is right, the plugin says.
    func signIn(to entry: Entry, with values: [String: String]) async {
        for field in entry.form?.account?.fields ?? [] {
            // A pasted secret often has a line break after it.
            let value = (values[field.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if field.kind == .secret {
                entry.unreadable.remove(field.id)
                entry.secrets[field.id] = value
                _ = secrets.set(value, for: Self.account(entry, field))
            } else {
                entry.store(value, for: field)
            }
        }
        await accountChanged(entry)
    }

    /// Forgets the secrets. The rest stays, for the next sign-in.
    func signOut(of entry: Entry) async {
        if entry.hasButtonAccount { return await signOutByPlugin(of: entry) }
        for field in entry.form?.account?.fields ?? [] where field.kind == .secret {
            entry.unreadable.remove(field.id)
            entry.secrets[field.id] = ""
            _ = secrets.set(nil, for: Self.account(entry, field))
        }
        await accountChanged(entry)
    }

    /// Of an account with a button, the plugin signs out: it forgets the
    /// sign-in, asks for its secrets to be removed and revokes the token. If
    /// it cannot, the app stops it and removes them itself, so that signing
    /// out always works. The token is then not revoked.
    private func signOutByPlugin(of entry: Entry) async {
        guard let supervisor = entry.supervisor else { return }
        let kept = entry.form?.account?.kept ?? []
        do {
            _ = try await supervisor.call(PluginSettings.signOut)
            // Behind all that it asked to have kept. It knows that it signed out.
            for field in kept { await remove(field, of: entry) }
            await removeFormerSecret(of: entry)
        } catch {
            supervisor.log.note("It did not sign out, so TTYrant removes the sign-in itself: \(Self.describe(error, entry))")
            // Off, so that nothing starts it again before the secrets are gone: a new run would
            // be given them, and is told nothing of their removal. And only once its process is
            // gone: a save that comes late would bring the sign-in back. One that is off or has
            // stopped for good has no process, and cannot be started by a call.
            let runs: Bool
            switch supervisor.status {
            case .off, .stopped: runs = false
            case .idle, .starting, .running, .waiting: runs = true
            }
            if runs { supervisor.turn(on: false) }
            await supervisor.gone()
            for field in kept { await remove(field, of: entry) }
            await removeFormerSecret(of: entry)
            if runs, entry.isOn { supervisor.turn(on: true) }
        }
        await ask(entry)
    }

    /// The app's own removal of a secret, by the path the plugin's saves take.
    private func remove(_ field: SettingField, of entry: Entry) async {
        let name = Self.account(entry, field)
        saves.add(name) { [weak self, weak entry] in
            guard let self, let entry else { return }
            _ = await self.write(nil, to: field.id, of: entry)
        }
        await saves.settle(name)
    }

    /// Writes a secret field, or removes it with no value, and waits for the
    /// Keychain. Why it was not written; nil when it was. Only ever called
    /// through `saves`, which keeps the order.
    fileprivate func write(_ value: String?, to id: String, of entry: Entry) async -> String? {
        guard let field = entry.form?.secretFields.first(where: { $0.id == id }) else {
            return "That is not a secret field of this plugin's."
        }
        let value = value.flatMap { $0.isEmpty ? nil : $0 }
        let wasSignedIn = entry.isSignedIn
        do {
            _ = try await secrets.write(value, for: Self.account(entry, field))
        } catch {
            entry.supervisor?.log.note("TTYrant could not write \"\(field.label)\" to the Keychain.")
            return "TTYrant could not write it to the Keychain."
        }
        // Values being gathered for the plugin are gathered again.
        entry.revision += 1
        entry.unreadable.remove(field.id)
        entry.secrets[field.id] = value ?? ""
        // A renewed token changes nothing for the rest of the app. The plugin is not told
        // of its own save either: once it runs, it goes by what it has.
        guard entry.isSignedIn != wasSignedIn else { return nil }
        let wasShown = entry.standing != nil
        entry.standing = nil
        // Another user of the same site can see other projects.
        folders.save(nil, of: entry.id)
        keepFilled(entry)
        onAccountChanged(entry.id)
        onTicketsReady()
        if wasShown, entry.pressed == nil { Task { await ask(entry) } }
        return nil
    }

    private func accountChanged(_ entry: Entry) async {
        entry.revision += 1
        entry.standing = nil
        // Another user of the same site can see other projects.
        folders.save(nil, of: entry.id)
        if let supervisor = entry.supervisor, supervisor.isUp { supervisor.update(await handed(to: entry)) }
        keepFilled(entry)
        if entry.isSignedIn || entry.hasButtonAccount { await ask(entry) }
        // What was waiting for it can be asked now.
        onAccountChanged(entry.id)
        onTicketsReady()
    }

    /// The values the plugin is given: its own only, each checked. With
    /// them, the secrets that could not be read: those are not the same as
    /// none, and a plugin that took them for that might sign in some other way.
    private func handed(to entry: Entry) async -> PluginSettingValues {
        guard let form = entry.form else { return .init() }
        while true {
            let revision = entry.revision
            await readSecrets(of: entry)
            // Changed while the Keychain was read: gather them again.
            guard revision == entry.revision else { continue }
            return PluginSettingValues(
                form.handed(entry.allValues), unreadable: form.secretFields.map(\.id).filter(entry.unreadable.contains))
        }
    }

    /// `onlyPace` says that nothing its status rows tell of can be another now.
    private func changed(_ entry: Entry, onlyPace: Bool) {
        entry.revision += 1
        defer { keepFilled(entry) }
        guard let supervisor = entry.supervisor, supervisor.isUp else { return }
        Task {
            supervisor.update(await handed(to: entry))
            if entry.standing != nil, !onlyPace { await ask(entry) }
        }
    }

    /// It runs after all: asks again what failed while it could not be checked.
    private func recovered(_ entry: Entry) {
        onTicketsReady()
        if entry.standing != nil { Task { await ask(entry) } }
    }

    /// The plugins whose accounts the screen that offers them once shows:
    /// those that came with the app, are on and have one.
    var offeredAccounts: [Entry] {
        entries.filter { $0.cameWithApp && $0.ownAccount != nil }
    }

    /// Whether one of those says that it can sign the user in with its
    /// button. Asks each, which starts it, and that reads its secrets. With a
    /// question of its own, and not `ask`: that keeps only the answer to the
    /// last question, and at a launch others ask too.
    func canSignInByButton() async -> Bool {
        for entry in offeredAccounts where entry.hasButtonAccount && entry.isOn && !entry.canRestart {
            guard let form = entry.form, let supervisor = entry.supervisor,
                let answer = try? await supervisor.call(PluginSettings.status)
            else { continue }
            let answers = form.answers(answer, pages: supervisor.plugin.manifest.pages)
            if answers[PluginSettings.accountStatus]?.canSignIn == true { return true }
        }
        return false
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
            standing = .success(
                form.answers(try await supervisor.call(PluginSettings.status), pages: supervisor.plugin.manifest.pages))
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
        let signsIn = entry.form?.account?.button?.id == button.id
        entry.pressing = Task {
            var isDone = false
            do {
                _ = try await supervisor.call(PluginSettings.press, ["button": .string(button.id)])
                isDone = true
            } catch PluginError.canceled where Task.isCancelled {
                // The user's own doing, and no news to them.
            } catch {
                entry.pressProblem = PressProblem(button: button.id, text: Self.describe(error, entry))
            }
            entry.pressed = nil
            entry.pressing = nil
            if isDone, signsIn {
                // It may be another user now, who can see other projects.
                folders.save(nil, of: entry.id)
                keepFilled(entry)
                onAccountChanged(entry.id)
                onTicketsReady()
                onSignedIn(entry.id)
            }
            // In a task of its own: one that was canceled would not be answered.
            await Task { await ask(entry) }.value
        }
    }

    /// Gives up on the button being handled, which cancels the plugin's work on it.
    func cancelPress(of entry: Entry) {
        entry.pressing?.cancel()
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
        if let error = error as? TicketSource.BadAnswer {
            let what = "TTYrant could not read what \(entry.name) answered."
            return error.mayHaveChanged ? "\(what) It is not known whether it went through." : what
        }
        guard let error = error as? PluginError else { return error.localizedDescription }
        let (what, outcome): (String, PluginError.Outcome) =
            switch error {
            case .notDeclared: ("\(entry.name) cannot do this.", .notSent)
            case .off: ("\(entry.name) is off.", .notSent)
            case .refused(_, let message): (message, .nothingChanged)
            case .timedOut(let outcome): ("\(entry.name) took too long.", outcome)
            case .canceled(let outcome): ("Canceled.", outcome)
            case .ended(.unfit(let reason), let outcome), .ended(.unchecked(let reason), let outcome): (reason, outcome)
            case .ended(_, let outcome): ("\(entry.name) stopped working.", outcome)
            case .busy: ("\(entry.name) is busy.", .notSent)
            case .tooFarBehind(let outcome): ("\(entry.name) sent too much at once.", outcome)
            }
        return outcome == .unknown ? "\(what) It is not known whether it went through." : what
    }

    /// Stops them as the app quits. Waits for them, half a second at most.
    func stopForQuit() {
        for entry in entries {
            entry.filling?.cancel()
            entry.file?.flush()
        }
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

    /// The values that can have to do with what its patterns look for, or with who is signed in.
    fileprivate func finds(with values: [String: String]) -> [String: String] {
        let others = form?.paceFields ?? []
        return values.filter { !others.contains($0.key) }
    }

    fileprivate func take(_ usage: JSON) {
        do { self.usage = try usage.decoded(as: PluginUsage.self) } catch {
            supervisor?.log.note("TTYrant could not read what it told of its usage: \(error)")
        }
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

    /// Whether there are settings to show. One that is off keeps them out of sight.
    var hasSettings: Bool { isOn && form?.groups.contains { !$0.items.isEmpty } == true }

    /// The account it adds to the Accounts page.
    var ownAccount: PluginSettings.Account? { isOn ? form?.account : nil }

    /// Whether its account is signed in to with a button. How such an account stands, the plugin
    /// is asked in any case: without a sign-in of its own it may be using another one.
    var hasButtonAccount: Bool { form?.account?.button != nil }

    /// Its mark, where that is drawn in place of its logo: for a plugin that came with the app.
    /// Another's is made to be tinted, and may not show on white.
    var ownMark: NSImage? { cameWithApp ? mark : nil }

    /// Whether there is all it takes to sign in to its account. Known once the secrets were read.
    var isSignedIn: Bool { form?.isSignedIn(allValues) ?? false }

    /// What can be said of that without reading a secret. True of a plugin without an account.
    fileprivate var mayBeSignedIn: Bool {
        guard let account = form?.account else { return true }
        let hasFields = account.fields.allSatisfy { field in
            if field.kind == .secret { return !hasReadSecrets || !field.isRequired || secrets[field.id]?.isEmpty == false }
            return !field.isRequired || values[field.id]?.isEmpty == false
        }
        return hasFields && (account.kept.isEmpty || !hasReadSecrets || account.kept.contains { secrets[$0.id]?.isEmpty == false })
    }

    /// Whether the user should look at it.
    var needsAttention: Bool {
        if case .waiting = status { return true }
        return problem != nil || canRestart
    }

    fileprivate func show(isOn: Bool) {
        let wasOn = self.isOn
        self.isOn = isOn
        supervisor?.turn(on: isOn)
        showStatus()
        if isOn != wasOn { onTurned() }
    }

    fileprivate func showStatus() {
        if let supervisor, status != supervisor.status { status = supervisor.status }
        // One that starts counts anew.
        if status != .running { usage = nil }
    }

    var abilities: [String] { supervisor?.plugin.manifest.abilities(refusals: tickets?.refusals ?? [:]) ?? [] }

    /// How it is doing, in words.
    var statusText: String {
        if let problem { return problem }
        return switch status {
        case .off: "Off"
        case .idle: supervisor?.plugin.manifest.program == nil ? "On" : "Starts when it is needed"
        case .starting: "Starting…"
        case .running: "Running"
        case .waiting(let ending): ending.sentence
        case .stopped(.unfit(let reason)): reason
        case .stopped(let ending): "\(name) stopped working. \(ending.sentence)"
        }
    }

    var canRestart: Bool {
        if case .stopped = status { true } else { false }
    }
}

extension PluginManifest {
    /// What its program can do, in a few words each; empty without one. `refusals` has the patterns the app
    /// does not use, by their index.
    func abilities(refusals: [Int: TicketMatcher.Refusal] = [:]) -> [String] {
        guard program != nil else { return [] }
        // True of every program, whatever the plugin declares: nothing holds it back.
        var abilities = ["Read and change your files, and use the network"] + eventAbilities
        if !pages.hosts.isEmpty {
            let hosts = pages.hosts.formatted(.list(type: .and).locale(Locale(identifier: "en_US")))
            abilities.append("Open pages on \(hosts) in your browser")
        }
        if declares(nil, for: PullSource.role) { abilities.append("Find your agents’ pull requests and follow them") }
        guard declares(nil, for: "tickets") else { return abilities }
        // One with events or pull requests is told more, which is listed already.
        if events.isEmpty, !declares(nil, for: PullSource.role) {
            abilities.append("Know when your agents work and when TTYrant is in front")
        }
        abilities.append("Keep tickets up to date while they are on screen")
        let places = ticketPatterns.enumerated().filter { refusals[$0.offset] == nil }
            .reduce(into: Set<TicketPattern.Place>()) { $0.formUnion($1.element.places) }
        // What the user pastes to add a ticket is theirs to know of.
        let names = TicketPattern.Place.allCases.filter(places.contains).compactMap(\.name)
        abilities.append(
            names.isEmpty
                ? "Look up tickets"
                : "Find tickets in \(names.formatted(.list(type: .and).locale(Locale(identifier: "en_US"))))")
        for (capability, ability) in [
            ("search", "Search tickets"), ("comments.read", "Read comments on tickets"),
            ("comments.add", "Add comments to tickets"), ("comments.reply", "Reply to comments on tickets"),
            ("status.change", "Change the status of tickets"),
        ] where declares(capability, for: "tickets") {
            abilities.append(ability)
        }
        return abilities
    }
}

extension PluginManifest {
    /// What it hears of, by the events it lists.
    private var eventAbilities: [String] {
        guard !events.isEmpty else { return [] }
        let abilities: [(Set<PluginEvent.Name>, String)] = [
            ([.promptSent], "See your messages to Claude"),
            ([.commandFinished], "See the commands your agents run, and their output"),
            ([.appActivated, .appDeactivated], "Know when you switch to TTYrant and away from it"),
            ([.systemWoke], "Know when your Mac wakes"),
        ]
        // The context, which every one of them gets.
        return ["See what your agents are doing, and the folders and branches they work in"]
            + abilities.filter { !$0.0.isDisjoint(with: events) }.map(\.1)
    }
}

extension TicketPattern.Place {
    fileprivate var name: String? {
        switch self {
        case .prompt: "your messages to Claude"
        case .branch: "branch names"
        case .title: "pull request titles"
        case .pasted: nil
        }
    }
}

extension TicketMatcher.Refusal {
    fileprivate var sentence: String {
        switch self {
        case .matchesTooMuch: "it matches too much ordinary text."
        case .tooSlow: "it takes too long."
        case .invalid: "it is not a valid regular expression."
        }
    }
}
