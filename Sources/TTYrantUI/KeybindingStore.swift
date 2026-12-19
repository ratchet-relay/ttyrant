import AppKit
import TTYrantKit

/// Loads the keybindings file and applies edits to it as they are saved.
@MainActor
final class KeybindingStore {
    static let fileURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/ttyrant/keybindings.json")

    private(set) var keybindings = Keybindings()
    var onChange: (() -> Void)?

    private var directorySource: DispatchSourceFileSystemObject?
    private var fileSource: DispatchSourceFileSystemObject?
    private var reloadPending = false

    func start() {
        let directory = Self.fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Editors that save by replacing the file change the directory, not the file.
        directorySource = watch(directory.path, events: [.write])
        reload()
    }

    /// Creates an empty file when there is none, so there is something to open.
    func ensureFileExists() {
        guard !FileManager.default.fileExists(atPath: Self.fileURL.path) else { return }
        try? Data("{\n}\n".utf8).write(to: Self.fileURL)
    }

    private func reload() {
        reloadPending = false
        // The file may be a new one after a save, so watch it again each time.
        fileSource?.cancel()
        fileSource = watch(Self.fileURL.path, events: [.write, .extend, .delete, .rename])

        let updated = Keybindings(userJSON: try? Data(contentsOf: Self.fileURL))
        guard updated != keybindings else { return }
        keybindings = updated
        onChange?()
    }

    private func scheduleReload() {
        guard !reloadPending else { return }
        reloadPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            MainActor.assumeIsolated { self?.reload() }
        }
    }

    private func watch(_ path: String, events: DispatchSource.FileSystemEvent) -> DispatchSourceFileSystemObject? {
        let descriptor = open(path, O_EVTONLY)
        guard descriptor >= 0 else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: events, queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.scheduleReload() }
        }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        return source
    }
}
