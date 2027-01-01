import CoreServices
import Foundation
import TTYrantKit

/// Keeps the git status of one directory, the active pane's, up to date.
/// Git runs in the background; the repository's files are watched, so the
/// status follows edits, commits and fetches without anyone asking.
@MainActor
final class GitMonitor {
    /// Called when `status` or `branch` changes.
    var onChange: (() -> Void)?
    /// Called when git was asked and the tracked directory is gone, for
    /// another to be tracked.
    var onDirectoryGone: (() -> Void)?
    /// The repository the tracked directory is in, or nil when it is in none
    /// or nothing is known yet.
    private(set) var status: GitStatus?
    /// The branch of the tracked directory; nil while git is still asked
    /// about a working tree inside the one `status` is of.
    var branch: String? { isInnerTree ? nil : status?.headName }
    private var isInnerTree = false

    /// Whether files git does not track are listed. A change asks git again.
    var showsUntracked = true {
        didSet {
            guard showsUntracked != oldValue else { return }
            cache = [:]
            refresh()
        }
    }

    private var directory: String?
    /// The last status seen from each directory, to show at once on coming back.
    private var cache: [String: GitStatus] = [:]
    private var isLoading = false
    private var isStale = false
    private var watcher: DirectoryWatcher?
    private var watched: [String] = []

    /// Says which directory to report on. The same one again does nothing.
    func track(directory: String?) {
        guard directory != self.directory else { return }
        self.directory = directory
        if let directory {
            if let known = cache[directory] {
                show(known)
            } else if let status, !(directory + "/").hasPrefix(status.root + "/") {
                // Somewhere else, and nothing known about it yet.
                show(nil)
            } else if let status {
                // Inside the same working tree the status on show is still the
                // right one. In one inside that, only the branch goes: the Git
                // panel stays, with what is typed in it, until git answers.
                let isInner = !Self.isInWorkingTree(directory, root: status.root)
                if isInner != isInnerTree {
                    isInnerTree = isInner
                    onChange?()
                }
            }
            refresh()
        } else {
            show(nil)
        }
    }

    /// Whether a directory is in the working tree at `root`, and not in
    /// another one that lies inside it, as Claude's own worktrees do. The
    /// directory is as a program reported it: one with `..` may lead out.
    nonisolated static func isInWorkingTree(_ directory: String, root: String) -> Bool {
        guard (directory + "/").hasPrefix(root + "/") else { return false }
        var path = root
        for name in directory.dropFirst(root.count).split(separator: "/") {
            path += "/" + name
            if name == ".." || FileManager.default.fileExists(atPath: path + "/.git") { return false }
        }
        return true
    }

    /// Asks git again. One question at a time: a change that comes while git
    /// is running asks once more when it is done.
    func refresh() {
        guard let directory else { return }
        guard !isLoading else {
            isStale = true
            return
        }
        isLoading = true
        let untracked = showsUntracked
        Task.detached(priority: .utility) { [weak self] in
            let loaded = GitStatus.load(directory: directory, untracked: untracked)
            await self?.finished(directory, loaded)
        }
    }

    func stop() {
        directory = nil
        watcher = nil
        watched = []
    }

    private func finished(_ loadedDirectory: String, _ loaded: GitStatus?) {
        isLoading = false
        cache[loadedDirectory] = loaded
        if loaded == nil, loadedDirectory == directory, !FileManager.default.fileExists(atPath: loadedDirectory) {
            onDirectoryGone?()
        }
        if loadedDirectory == directory { show(loaded) }
        if isStale || loadedDirectory != directory {
            isStale = false
            refresh()
        }
    }

    private func show(_ new: GitStatus?) {
        watch(new?.watchPaths ?? [])
        guard new != status || isInnerTree else { return }
        isInnerTree = false
        status = new
        onChange?()
    }

    private func watch(_ paths: [String]) {
        guard paths != watched else { return }
        watched = paths
        watcher = paths.isEmpty ? nil : DirectoryWatcher(paths: paths) { [weak self] in self?.refresh() }
    }
}

/// Tells when anything under some directories changes. Used from the main
/// thread only; the stream stops when the watcher goes away.
final class DirectoryWatcher {
    private final class Receiver: Sendable {
        let onChange: @MainActor () -> Void
        init(_ onChange: @escaping @MainActor () -> Void) { self.onChange = onChange }
    }

    private let receiver: Receiver
    private var stream: FSEventStreamRef?

    init(paths: [String], latency: TimeInterval = 1, onChange: @escaping @MainActor () -> Void) {
        receiver = Receiver(onChange)
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(receiver).toOpaque(), retain: nil, release: nil,
            copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            let receiver = Unmanaged<Receiver>.fromOpaque(info).takeUnretainedValue()
            // The stream is scheduled on the main queue.
            MainActor.assumeIsolated { receiver.onChange() }
        }
        // The first change is reported at once, the ones that follow it at
        // most once per `latency`.
        stream = FSEventStreamCreate(
            nil, callback, &context, paths as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), latency,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagNoDefer))
        guard let stream else { return }
        FSEventStreamSetDispatchQueue(stream, .main)
        FSEventStreamStart(stream)
    }

    deinit {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }
}
