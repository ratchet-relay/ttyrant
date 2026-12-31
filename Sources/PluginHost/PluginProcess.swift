import Darwin
import Foundation
import TTYrantKit

/// A plugin's process and the three pipes to it.
///
/// Everything here happens on `queue`, which is never the main one, and
/// nothing waits: the pipes do not block, so a plugin that stops reading or
/// writing holds up nobody.
///
/// The plugin leads a process group of its own, and what it started, such as
/// `gh`, ends with it. Not all of that is in the group: Foundation's `Process`
/// gives each program one of its own. So those are looked up before the plugin
/// is ended. What a plugin that crashes had put in other groups can no longer
/// be found, and ends by itself.
final class PluginProcess: @unchecked Sendable {
    struct LaunchError: Error {
        var step: String
        var code: Int32
    }

    enum Exit: Equatable, Sendable {
        case code(Int32)
        case signal(Int32)
    }

    let pid: pid_t

    private let queue: DispatchQueue
    private let onExit: (Exit, pid_t) -> Void
    private var output: Reader?
    private var errors: Reader?
    private var input: Writer?
    private var exitSource: DispatchSourceProcess?
    private var hasExited = false
    /// What it had started when it was last told to stop.
    private var descendants: Set<ProcessIdentity> = []

    /// Call on `queue`; the closures are called there. `onExit` comes last, once.
    init(
        command: [String], environment: [String: String], directory: String, queue: DispatchQueue,
        onOutput: @escaping (Data) -> Void, onErrors: @escaping (Data) -> Void, onExit: @escaping (Exit, pid_t) -> Void
    ) throws {
        var ends: [Int32] = []
        func makePipe() throws -> (reading: Int32, writing: Int32) {
            var pair: [Int32] = [0, 0]
            guard pipe(&pair) == 0 else { throw LaunchError(step: "pipe", code: errno) }
            ends += pair
            // A shell in a terminal tab must not hold a pipe open after us.
            for end in pair { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
            return (pair[0], pair[1])
        }

        var pid: pid_t = 0
        let ours: (input: Int32, output: Int32, errors: Int32)
        do {
            let input = try makePipe()
            let output = try makePipe()
            let errors = try makePipe()

            var actions: posix_spawn_file_actions_t?
            posix_spawn_file_actions_init(&actions)
            defer { posix_spawn_file_actions_destroy(&actions) }
            posix_spawn_file_actions_adddup2(&actions, input.reading, 0)
            posix_spawn_file_actions_adddup2(&actions, output.writing, 1)
            posix_spawn_file_actions_adddup2(&actions, errors.writing, 2)
            posix_spawn_file_actions_addchdir_np(&actions, directory)

            var attributes: posix_spawnattr_t?
            posix_spawnattr_init(&attributes)
            defer { posix_spawnattr_destroy(&attributes) }
            // The app ignores the signals that ask it to stop; a plugin should not.
            var allSignals = sigset_t()
            sigfillset(&allSignals)
            var noSignals = sigset_t()
            sigemptyset(&noSignals)
            posix_spawnattr_setsigdefault(&attributes, &allSignals)
            posix_spawnattr_setsigmask(&attributes, &noSignals)
            posix_spawnattr_setpgroup(&attributes, 0)
            let flags =
                POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT
            posix_spawnattr_setflags(&attributes, Int16(flags))

            var argv: [UnsafeMutablePointer<CChar>?] = command.map { strdup($0) } + [nil]
            var envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
            defer {
                argv.forEach { free($0) }
                envp.forEach { free($0) }
            }
            let result = posix_spawn(&pid, command[0], &actions, &attributes, &argv, &envp)
            guard result == 0 else { throw LaunchError(step: "start", code: result) }
            for end in [input.reading, output.writing, errors.writing] { close(end) }
            ours = (input.writing, output.reading, errors.reading)
        } catch {
            for end in ends { close(end) }
            throw error
        }

        self.pid = pid
        self.queue = queue
        self.onExit = onExit
        input = Writer(ours.input, queue: queue)
        output = Reader(ours.output, queue: queue, onData: onOutput)
        errors = Reader(ours.errors, queue: queue, onData: onErrors)

        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
        // Holds the process until it has ended, so that it is always reaped.
        source.setEventHandler { self.ended() }
        exitSource = source
        source.resume()
    }

    private func ended() {
        guard !hasExited else { return }
        // Before it is reaped: until then its number, and so its group's, is not given out again.
        Darwin.kill(-pid, SIGKILL)
        for descendant in descendants { descendant.signal(SIGKILL) }
        // What it wrote last is still in the pipes.
        output?.finish()
        errors?.finish()
        input?.close()
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
        hasExited = true
        exitSource?.cancel()
        exitSource = nil
        onExit(status & 0x7f == 0 ? .code((status >> 8) & 0xff) : .signal(status & 0x7f), pid)
    }

    // MARK: On `queue`

    /// How many bytes wait for the plugin to read what came before them.
    var queuedBytes: Int { input?.queuedBytes ?? 0 }

    func send(_ line: Data, for call: Int?) { input?.send(line, for: call) }

    /// Takes back a call's message if none of it was written.
    func withdraw(_ call: Int) -> Bool { input?.withdraw(call) ?? false }

    /// Tells the plugin to stop.
    func closeInput() {
        if !hasExited { descendants.formUnion(ProcessIdentity.descendants(of: pid)) }
        input?.close()
    }

    /// Signals the plugin and everything it started.
    func signal(_ number: Int32) {
        guard !hasExited else { return }
        // Before the signal: once it has ended they are nobody's.
        descendants.formUnion(ProcessIdentity.descendants(of: pid))
        Darwin.kill(-pid, number)
        for descendant in descendants { descendant.signal(number) }
    }
}

/// Reads a pipe as things arrive in it.
private final class Reader {
    private static let size = 64 << 10
    private let descriptor: Int32
    private let source: DispatchSourceRead
    private let onData: (Data) -> Void
    private var isOver = false

    init(_ descriptor: Int32, queue: DispatchQueue, onData: @escaping (Data) -> Void) {
        self.descriptor = descriptor
        self.onData = onData
        _ = fcntl(descriptor, F_SETFL, O_NONBLOCK)
        source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        // One helping at a time, so that a flood leaves room on the queue for timers.
        source.setEventHandler { [weak self] in _ = self?.read() }
        source.setCancelHandler { close(descriptor) }
        source.resume()
    }

    deinit { source.cancel() }

    private func read() -> Bool {
        guard !isOver else { return false }
        var buffer = [UInt8](repeating: 0, count: Self.size)
        let count = Darwin.read(descriptor, &buffer, buffer.count)
        if count > 0 {
            onData(Data(buffer[..<count]))
            return true
        }
        if count == 0 || (errno != EAGAIN && errno != EINTR) { stop() }
        return false
    }

    /// Reads what is left and stops. Bounded: something that left the
    /// plugin's group may still be writing.
    func finish() {
        for _ in 0..<16 { guard read() else { break } }
        stop()
    }

    private func stop() {
        guard !isOver else { return }
        isOver = true
        source.cancel()
    }
}

/// Writes to a pipe as far as there is room, and keeps the rest until there is.
private final class Writer {
    private struct Entry {
        var call: Int?
        var bytes: Data
        var hasBegun = false
    }

    private let descriptor: Int32
    private let source: DispatchSourceWrite
    private var entries: [Entry] = []
    private(set) var queuedBytes = 0
    /// The source runs only while something waits for room.
    private var isWaiting = false
    private var isClosed = false

    init(_ descriptor: Int32, queue: DispatchQueue) {
        self.descriptor = descriptor
        _ = fcntl(descriptor, F_SETFL, O_NONBLOCK)
        // Writing to a plugin that has died would otherwise end the app.
        _ = fcntl(descriptor, F_SETNOSIGPIPE, 1)
        source = DispatchSource.makeWriteSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler { [weak self] in self?.write() }
        source.setCancelHandler { Darwin.close(descriptor) }
    }

    deinit { close() }

    func send(_ line: Data, for call: Int?) {
        guard !isClosed else { return }
        entries.append(Entry(call: call, bytes: line))
        queuedBytes += line.count
        if !isWaiting { write() }
    }

    func withdraw(_ call: Int) -> Bool {
        guard let index = entries.firstIndex(where: { $0.call == call && !$0.hasBegun }) else { return false }
        queuedBytes -= entries[index].bytes.count
        entries.remove(at: index)
        return true
    }

    private func write() {
        while !isClosed, let entry = entries.first {
            let count = entry.bytes.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
            if count < 0 {
                if errno == EINTR { continue }
                // Otherwise it reads no more, and is about to be seen to have ended.
                return wait(errno == EAGAIN)
            }
            queuedBytes -= count
            if count == entry.bytes.count {
                entries.removeFirst()
            } else {
                entries[0].bytes = Data(entry.bytes.dropFirst(count))
                entries[0].hasBegun = true
            }
        }
        wait(false)
    }

    private func wait(_ waits: Bool) {
        guard waits != isWaiting, !isClosed else { return }
        isWaiting = waits
        if waits { source.resume() } else { source.suspend() }
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        // Kept, so that calls not sent can still be told from the others.
        source.cancel()
        // A canceled source lets go of its descriptor only when it is running.
        if !isWaiting { source.resume() }
    }
}
