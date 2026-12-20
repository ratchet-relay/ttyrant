import Foundation

/// A config file that is read at start, read again whenever something else
/// changes it, and written when the app changes it.
@MainActor
final class WatchedFile {
    let url: URL
    /// Readable and writable by its owner only, as are the files saved over it.
    let isPrivate: Bool
    private let onChange: (Data?) -> Void

    private var directorySource: DispatchSourceFileSystemObject?
    private var fileSource: DispatchSourceFileSystemObject?
    private var reloadPending = false
    private var pendingWrite: Data?
    private var lastWritten: Data?

    /// `onChange` gets the file's contents, or nil when there is no file.
    init(url: URL, isPrivate: Bool = false, onChange: @escaping (Data?) -> Void) {
        self.url = url
        self.isPrivate = isPrivate
        self.onChange = onChange
    }

    func start() {
        let directory = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // A file an earlier build saved open to every account is closed now.
        restrict()
        // Editors that save by replacing the file change the directory, not the file.
        directorySource = watch(directory.path, events: [.write])
        reload()
    }

    /// Creates the file when there is none, so there is something to open.
    func ensureExists(initial: Data) {
        flush()
        guard !FileManager.default.fileExists(atPath: url.path) else { return }
        try? initial.write(to: url)
        restrict()
    }

    /// Saves soon. A run of edits, such as dragging in a color picker, is one save.
    func write(_ data: Data) {
        let scheduled = pendingWrite != nil
        pendingWrite = data
        guard !scheduled else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            MainActor.assumeIsolated { self?.flush() }
        }
    }

    func flush() {
        guard let data = pendingWrite else { return }
        pendingWrite = nil
        lastWritten = data
        try? data.write(to: url, options: .atomic)
        // An atomic write puts a new file in place, made with the default permissions.
        restrict()
    }

    private func restrict() {
        guard isPrivate, FileManager.default.fileExists(atPath: url.path) else { return }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func reload() {
        reloadPending = false
        // The file may be a new one after a save, so watch it again each time.
        fileSource?.cancel()
        fileSource = watch(url.path, events: [.write, .extend, .delete, .rename])

        let data = try? Data(contentsOf: url)
        // Our own save coming back, or an older state than what is about to be saved.
        guard pendingWrite == nil, data == nil || data != lastWritten else { return }
        lastWritten = nil
        onChange(data)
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
