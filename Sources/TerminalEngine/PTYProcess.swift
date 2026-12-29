import Darwin
import Foundation

/// A program running on a pseudo-terminal that the app owns.
///
/// The child is started with `posix_spawn` in a new session. A terminal only
/// becomes the controlling terminal of a session leader that opens it itself,
/// and the opens `posix_spawn` does for the child do not count. So the child
/// starts as a short `/bin/sh` step that opens the terminal and then execs
/// the program, with the limit on open files the app itself began with.
/// Without a controlling terminal nothing gets SIGWINCH, Ctrl-C or job control.
public final class PTYProcess: @unchecked Sendable {
    public struct Launch: Sendable {
        public var executable: String
        /// The arguments after the program's name.
        public var arguments: [String]
        public var environment: [String: String]
        public var directory: String?
        public var columns: Int
        public var rows: Int

        public init(
            executable: String, arguments: [String], environment: [String: String],
            directory: String? = nil, columns: Int = 80, rows: Int = 24
        ) {
            self.executable = executable
            self.arguments = arguments
            self.environment = environment
            self.directory = directory
            self.columns = columns
            self.rows = rows
        }
    }

    public struct LaunchError: Error, CustomStringConvertible {
        public let step: String
        public let code: Int32
        public var description: String { "\(step) failed: \(String(cString: strerror(code)))" }
    }

    public let pid: pid_t

    private let master: Int32
    /// Our own hold on the terminal, let go of once the program has exited
    /// and what it wrote has been read: when the last holder closes it, macOS
    /// throws away output not yet read, and a short program's would be lost.
    private let slave: Int32
    private let lock = NSLock()
    private var closed = false
    private var exited = false
    private var pending: [UInt8] = []
    private var drainScheduled = false
    private let callbackQueue: DispatchQueue
    private let outputQueue: DispatchQueue
    private let writeQueue = DispatchQueue(label: "ttyrant.pty.write")
    private var output: Output?

    private final class Output: Sendable {
        let call: @Sendable (ArraySlice<UInt8>) -> Void
        init(_ call: @escaping @Sendable (ArraySlice<UInt8>) -> Void) { self.call = call }
    }

    /// Starts the program. `onExit` is called on `callbackQueue`, and so is
    /// `onOutput` unless `outputQueue` names another serial queue for it. On
    /// its own queue, output still being read when the program exits can
    /// reach `onOutput` after `onExit`. Either way `onOutput` is let go of on
    /// `callbackQueue`, so what it holds (a view, say) is never freed on the
    /// reader's thread.
    public init(
        _ launch: Launch,
        callbackQueue: DispatchQueue = .main,
        outputQueue: DispatchQueue? = nil,
        onOutput: @escaping @Sendable (ArraySlice<UInt8>) -> Void,
        onExit: @escaping @Sendable (Int32) -> Void
    ) throws {
        let master = posix_openpt(O_RDWR | O_NOCTTY)
        guard master >= 0 else { throw LaunchError(step: "posix_openpt", code: errno) }
        guard grantpt(master) == 0, unlockpt(master) == 0, let name = ptsname(master) else {
            let code = errno
            close(master)
            throw LaunchError(step: "pty setup", code: code)
        }
        let slavePath = String(cString: name)
        _ = fcntl(master, F_SETFD, FD_CLOEXEC)

        // The first open of the slave resets the terminal, so the size and
        // modes are set after it. It stays open until the program has exited.
        let slave = open(slavePath, O_RDWR | O_NOCTTY | O_CLOEXEC)
        if slave >= 0 {
            var size = winsize(
                ws_row: UInt16(clamping: launch.rows), ws_col: UInt16(clamping: launch.columns),
                ws_xpixel: 0, ws_ypixel: 0)
            _ = ioctl(slave, TIOCSWINSZ, &size)
            // Mark the line as UTF-8 so the kernel erases whole characters.
            var attributes = termios()
            if tcgetattr(slave, &attributes) == 0 {
                attributes.c_iflag |= tcflag_t(IUTF8)
                _ = tcsetattr(slave, TCSANOW, &attributes)
            }
        }
        var keepsSlave = false
        defer { if slave >= 0 && !keepsSlave { close(slave) } }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, slavePath, O_RDWR | O_NOCTTY, 0)
        posix_spawn_file_actions_adddup2(&actions, 0, 1)
        posix_spawn_file_actions_adddup2(&actions, 0, 2)
        if let directory = launch.directory {
            posix_spawn_file_actions_addchdir_np(&actions, directory)
        }

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        var allSignals = sigset_t()
        sigfillset(&allSignals)
        var noSignals = sigset_t()
        sigemptyset(&noSignals)
        posix_spawnattr_setsigdefault(&attributes, &allSignals)
        posix_spawnattr_setsigmask(&attributes, &noSignals)
        let flags = POSIX_SPAWN_SETSID | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT
        posix_spawnattr_setflags(&attributes, Int16(flags))

        // posix_spawn reports a missing shell step, not a missing program.
        guard access(launch.executable, X_OK) == 0 else {
            let code = errno
            close(master)
            throw LaunchError(step: "starting \(launch.executable)", code: code)
        }
        // $0 is the terminal, $1 the limit, the rest is the program and its arguments.
        let openTerminalThenExec = #"exec 0<>"$0" 1>&0 2>&0 || exit 126; ulimit -S -n "$1" 2>/dev/null; shift; exec "$@""#
        let arguments = ["sh", "-c", openTerminalThenExec, slavePath, OpenFileLimit.originalForShell, launch.executable]
            + launch.arguments
        var argv: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) } + [nil]
        var envp: [UnsafeMutablePointer<CChar>?] = launch.environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }

        var pid: pid_t = 0
        let result = posix_spawn(&pid, "/bin/sh", &actions, &attributes, &argv, &envp)
        guard result == 0 else {
            close(master)
            throw LaunchError(step: "starting \(launch.executable)", code: result)
        }

        keepsSlave = true
        self.pid = pid
        self.master = master
        self.slave = slave
        self.callbackQueue = callbackQueue
        self.outputQueue = outputQueue ?? callbackQueue
        self.output = Output(onOutput)

        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global())
        // The handler holds the source until it has run. A pane that closes
        // hangs up its program and lets go of this object at once, and the
        // reader, the last to hold it, ends while the program is still on its
        // way out: a source that only this object held went with it, and the
        // program was never waited for and stayed behind defunct.
        source.setEventHandler { [weak self] in
            var status: Int32 = 0
            while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
            // Canceling lets go of this handler, and with it of the source.
            source.cancel()
            let code = (status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
            guard let self else {
                // Nobody is left to read what the program wrote.
                if slave >= 0 { close(slave) }
                return
            }
            self.lock.withLock { self.exited = true }
            self.letGoOfTerminal()
            // Let output that is still in the pipe reach the screen first.
            self.callbackQueue.asyncAfter(deadline: .now() + 0.05) { onExit(code) }
        }
        source.resume()

        Thread.detachNewThread { [self] in readLoop() }
    }

    /// Closes our hold on the terminal once the reader has taken what the
    /// program left in it, or after a second: a reader held back by a slow
    /// screen must not keep the pane open. The reader then sees the end.
    private func letGoOfTerminal() {
        guard slave >= 0 else { return }
        for _ in 0..<1000 {
            let unread: Int32 = lock.withLock {
                guard !closed else { return 0 }
                var count: Int32 = 0
                // FIONREAD, _IOR('f', 127, int): the macro does not reach Swift.
                return ioctl(master, 0x4004_667F, &count) == 0 ? count : 0
            }
            if unread == 0 { break }
            usleep(1000)
        }
        close(slave)
    }

    private func readLoop() {
        let capacity = 64 * 1024
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
        defer { buffer.deallocate() }
        while true {
            let count = read(master, buffer, capacity)
            if count < 0 && errno == EINTR { continue }
            if count <= 0 { break }

            // Hold back while the screen is behind, so a flood cannot eat memory.
            while lock.withLock({ pending.count }) > 4 * 1024 * 1024 { usleep(1000) }

            let schedule = lock.withLock {
                pending.append(contentsOf: UnsafeBufferPointer(start: buffer, count: count))
                if drainScheduled { return false }
                drainScheduled = true
                return true
            }
            if schedule {
                // Held until it has run: output read just before the end
                // must not be lost when nothing else holds the process.
                outputQueue.async { self.drain() }
            }
        }
        // Only the reader closes the descriptor, so its number is never reused under a blocked read.
        closeMaster()
    }

    private func drain() {
        let bytes: [UInt8] = lock.withLock {
            drainScheduled = false
            let taken = pending
            pending.removeAll(keepingCapacity: true)
            return taken
        }
        if !bytes.isEmpty { output?.call(bytes[...]) }
    }

    deinit {
        // The last reference to this object can go on the reader's thread or
        // the output queue. Hand the closure over as the only reference left,
        // so it is certain to be freed on the callback queue.
        // No local strong reference here: it would be dropped on this thread,
        // perhaps after the callback queue had already dropped its own.
        guard let held = output.map({ Unmanaged.passRetained($0) }) else { return }
        output = nil
        callbackQueue.async { held.release() }
    }

    public var isRunning: Bool { lock.withLock { !exited } }

    /// Whether the terminal itself shows what is typed. A shell turns that off
    /// once its line editor reads the keys.
    public var echoesInput: Bool {
        lock.withLock {
            var attributes = termios()
            return !exited && tcgetattr(master, &attributes) == 0 && attributes.c_lflag & tcflag_t(ECHO) != 0
        }
    }

    /// Whether a line editor, such as a shell's at its prompt, reads each key
    /// as it is typed. A question asked with `read`, or for a passphrase, is
    /// answered with a whole line instead.
    public var isEditingLine: Bool {
        lock.withLock {
            var attributes = termios()
            return !exited && !closed && tcgetattr(master, &attributes) == 0
                && attributes.c_lflag & tcflag_t(ECHO | ICANON) == 0
        }
    }

    /// True while something other than the program itself holds the terminal,
    /// for example a command the shell started.
    public var hasForegroundJob: Bool { foregroundGroup != nil }

    /// The name of the program in the foreground, such as `vim`, when it is
    /// not the program started here (the shell).
    public var foregroundJobName: String? {
        foregroundGroup.map { Self.name(of: $0) ?? "a command" }
    }

    /// The name of a running program, or nil when the system does not tell it.
    private static func name(of process: pid_t) -> String? {
        var name = [UInt8](repeating: 0, count: 256)
        guard proc_name(process, &name, UInt32(name.count)) > 0 else { return nil }
        return String(decoding: name.prefix { $0 != 0 }, as: UTF8.self)
    }

    /// The arguments of the program in the foreground, its own name first,
    /// when it is not the program started here (the shell).
    public var foregroundArguments: [String]? { foregroundGroup.flatMap(Self.arguments) }

    /// The host the program in the foreground connects to, when it is `ssh`
    /// and its arguments name one.
    public var foregroundSSHHost: String? {
        guard let group = foregroundGroup, Self.name(of: group) == "ssh", let arguments = Self.arguments(of: group)
        else { return nil }
        return SSHDestination.host(arguments: arguments)
    }

    /// A process's arguments, its own name first, from the kernel. Laid out
    /// as the count, the executable's path, padding, then each argument, each
    /// ending in a zero byte.
    static func arguments(of pid: pid_t) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_ARGMAX]
        var argmax: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctl(&mib, 2, &argmax, &size, nil, 0) == 0, argmax > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: Int(argmax))
        mib = [CTL_KERN, KERN_PROCARGS2, pid]
        size = buffer.count
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        let count = buffer.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
        let bytes = buffer[MemoryLayout<Int32>.size..<size]
        // Past the path and the padding after it.
        guard var start = bytes.firstIndex(of: 0) else { return nil }
        guard let first = bytes[start...].firstIndex(where: { $0 != 0 }) else { return nil }
        start = first
        var arguments: [String] = []
        while arguments.count < count, start < bytes.endIndex {
            let end = bytes[start...].firstIndex(of: 0) ?? bytes.endIndex
            arguments.append(String(decoding: bytes[start..<end], as: UTF8.self))
            start = end + 1
        }
        return arguments.count == count ? arguments : nil
    }

    private var foregroundGroup: pid_t? {
        guard isRunning, !lock.withLock({ closed }) else { return nil }
        let group = tcgetpgrp(master)
        return group > 0 && group != pid ? group : nil
    }

    /// The program's current working directory, asked from the kernel.
    public var currentDirectory: String? {
        guard isRunning else { return nil }
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let path = withUnsafePointer(to: &info.pvi_cdir.vip_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
        return path.isEmpty ? nil : path
    }

    public func write(_ bytes: ArraySlice<UInt8>) {
        let data = Array(bytes)
        writeQueue.async { [weak self] in
            guard let self, !self.lock.withLock({ self.closed }) else { return }
            var offset = 0
            while offset < data.count {
                let written = data[offset...].withUnsafeBytes { Darwin.write(self.master, $0.baseAddress, $0.count) }
                if written < 0 {
                    if errno == EINTR || errno == EAGAIN { continue }
                    return
                }
                offset += written
            }
        }
    }

    public func resize(columns: Int, rows: Int) {
        guard !lock.withLock({ closed }) else { return }
        var size = winsize(
            ws_row: UInt16(clamping: rows), ws_col: UInt16(clamping: columns), ws_xpixel: 0, ws_ypixel: 0)
        _ = ioctl(master, TIOCSWINSZ, &size)
    }

    /// Hangs up the terminal, as closing a window does.
    public func terminate() {
        if isRunning { kill(pid, SIGHUP) }
    }

    private func closeMaster() {
        // Under the lock, so the number is not reused while it is asked about.
        lock.withLock {
            guard !closed else { return }
            closed = true
            close(master)
        }
    }
}
