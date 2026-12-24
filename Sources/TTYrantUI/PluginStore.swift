import Foundation
import Observation
import PluginHost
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
        @ObservationIgnored fileprivate var settings: [String: Any] = [:]

        fileprivate init(id: String, supervisor: PluginSupervisor?, problem: String?) {
            self.id = id
            self.supervisor = supervisor
            self.problem = problem
        }

        var name: String { supervisor?.plugin.manifest.name ?? id }
        var version: String? { supervisor?.plugin.manifest.version }
    }

    private(set) var entries: [Entry] = []

    /// A folder with a plugin in it, and what stands against starting it.
    struct Source {
        var folder: URL
        var programFolder: URL?
        var objection: @Sendable () -> String? = { nil }
    }

    @ObservationIgnored private let sources: () -> [Source]
    @ObservationIgnored private let folders: PluginFolders
    @ObservationIgnored private let settingsFolder: URL
    @ObservationIgnored private let patience: PluginSupervisor.Patience

    /// Does nothing until `start`.
    init(
        sources: @escaping () -> [Source] = { bundled + added },
        folders: PluginFolders = PluginFolders(root: ShellIntegration.standard.root.appendingPathComponent("plugins")),
        settingsFolder: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/ttyrant/plugins"),
        patience: PluginSupervisor.Patience = .init()
    ) {
        self.sources = sources
        self.folders = folders
        self.settingsFolder = settingsFolder
        self.patience = patience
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
                    programFolder: Bundle.main.executableURL?.deletingLastPathComponent())
            }
        }
        #endif
        return bundled(in: app)
    }

    static func bundled(in app: URL) -> [Source] {
        BundledPlugins.ids.map {
            Source(
                folder: BundledPlugins.folder(in: app).appendingPathComponent($0),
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
            guard entry.supervisor != nil else { continue }
            let file = WatchedFile(
                url: settingsFolder.appendingPathComponent("\(entry.id).json"), format: .pluginSettings
            ) { [weak entry] data in entry?.read(data) }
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
            // Told of changes on any thread; what the status is by then is read on this one.
            let changed = Signal()
            let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
            let supervisor = PluginSupervisor(
                plugin, isOn: true, folders: folders, appVersion: version, patience: patience,
                objection: source.objection, onChange: { Task { @MainActor in changed.entry?.showStatus() } })
            let entry = Entry(id: plugin.manifest.id, supervisor: supervisor, problem: nil)
            changed.entry = entry
            return entry
        } catch {
            return Entry(id: source.folder.lastPathComponent, supervisor: nil, problem: "\(error)")
        }
    }

    @MainActor private final class Signal {
        weak var entry: Entry?
    }

    func turn(_ entry: Entry, on: Bool) {
        guard on != entry.isOn else { return }
        entry.settings["enabled"] = on
        if let data = try? JSONSerialization.data(withJSONObject: entry.settings) { entry.file?.write(data) }
        entry.show(isOn: on)
    }

    /// Stops them as the app quits. Waits for them, half a second at most.
    func stopForQuit() {
        for entry in entries { entry.file?.flush() }
        PluginSupervisor.stopForQuit(entries.compactMap(\.supervisor))
    }
}

extension PluginStore.Entry {
    fileprivate func read(_ data: Data?) {
        settings = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        show(isOn: settings["enabled"] as? Bool ?? true)
    }

    fileprivate func show(isOn: Bool) {
        self.isOn = isOn
        supervisor?.turn(on: isOn)
        showStatus()
    }

    fileprivate func showStatus() {
        if let supervisor, status != supervisor.status { status = supervisor.status }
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
