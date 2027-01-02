import Darwin
import Foundation

/// What a process's environment says of who started it. Nothing else of an
/// environment is kept: it can hold secrets.
public struct ProcessOrigin: Hashable, Sendable {
    /// The Claude session whose command it is, or was started by.
    public var sessionID: String?
    /// The process of the Claude that session ran in.
    public var claude: pid_t?
    /// The terminal it was started in.
    public var paneID: String?
    /// The app it says it is part of. One opened with `open` has its own
    /// here, and the rest of the environment of what opened it.
    public var bundleID: String?
    /// The folder of the TTYrant whose terminal it was started in. A
    /// development build has its own, and its terminals are not the installed app's.
    public var root: String?

    public init(
        sessionID: String? = nil, claude: pid_t? = nil, paneID: String? = nil, bundleID: String? = nil, root: String? = nil
    ) {
        self.sessionID = sessionID
        self.claude = claude
        self.paneID = paneID
        self.bundleID = bundleID
        self.root = root
    }

    /// The id of Docker Desktop.
    public static let docker = "com.docker.docker"
}

/// A process as it was at one moment.
public struct RunningProcess: Hashable, Sendable, Identifiable {
    public var id: ProcessIdentity
    public var parent: pid_t
    public var name: String
    /// Nil for a process that has no mark of a terminal, or hides its
    /// environment as macOS's own programs do.
    public var origin: ProcessOrigin?
    /// In percent of one core, as Activity Monitor has it. Nil until it was seen twice.
    public var cpu: Double?
    /// Its physical footprint in bytes, as Activity Monitor has it.
    public var memory: UInt64

    public var pid: pid_t { id.pid }

    /// The script an interpreter such as `node` runs, without its folder.
    public var script: String?
    /// Whether it is the virtual machine that Docker's containers run in.
    public var isDockerMachine = false

    /// Whether a name is that of a virtual machine of macOS's own service.
    /// The kernel may give only the start of it.
    static func isVirtualMachine(_ name: String) -> Bool { name.hasPrefix("com.apple.Virtualization.Virtual") }

    public init(
        id: ProcessIdentity, parent: pid_t, name: String, origin: ProcessOrigin? = nil, cpu: Double? = nil, memory: UInt64 = 0
    ) {
        self.id = id
        self.parent = parent
        self.name = name
        self.origin = origin
        self.cpu = cpu
        self.memory = memory
    }
}

/// The arguments and the environment a process was started with, as
/// `KERN_PROCARGS2` lays them out: the count of the arguments, the
/// executable's path, padding, the arguments, then the environment, each
/// ending in a zero byte.
struct ProcessArguments {
    var arguments: [String]
    var origin: ProcessOrigin?

    init?(_ bytes: ArraySlice<UInt8>) {
        let countSize = MemoryLayout<Int32>.size
        guard bytes.count > countSize else { return nil }
        let count = Int(bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        let rest = bytes.dropFirst(countSize)
        guard count >= 0, let pathEnd = rest.firstIndex(of: 0),
            var start = rest[pathEnd...].firstIndex(where: { $0 != 0 })
        else { return nil }
        func next() -> ArraySlice<UInt8>? {
            guard start < rest.endIndex else { return nil }
            let end = rest[start...].firstIndex(of: 0) ?? rest.endIndex
            defer { start = end + 1 }
            return rest[start..<end]
        }
        arguments = []
        while arguments.count < count {
            guard let argument = next() else { return nil }
            arguments.append(String(decoding: argument, as: UTF8.self))
        }
        var found = ProcessOrigin()
        // A program that set a shorter title left zeros where its arguments were.
        while start < rest.endIndex, rest[start] == 0 { start += 1 }
        // The kernel's own notes come after an empty one.
        while let variable = next(), !variable.isEmpty {
            func value(_ name: StaticString) -> String? {
                let length = name.utf8CodeUnitCount
                let isNamed = variable.count > length + 1 && variable[variable.startIndex + length] == UInt8(ascii: "=")
                    && variable.prefix(length).elementsEqual(UnsafeBufferPointer(start: name.utf8Start, count: length))
                return isNamed ? String(decoding: variable.dropFirst(length + 1), as: UTF8.self) : nil
            }
            if let id = value("CLAUDE_CODE_SESSION_ID") { found.sessionID = id }
            if let pid = value("CLAUDE_PID") { found.claude = pid_t(pid) }
            if let id = value("TTYRANT_PANE_ID") { found.paneID = id }
            if let id = value("__CFBundleIdentifier") { found.bundleID = id }
            if let path = value("TTYRANT_SHELL_DIR") { found.root = path }
        }
        origin = found.sessionID == nil && found.paneID == nil ? nil : found
    }
}

/// Reads the user's processes from the kernel. It keeps what it needs from
/// one time to the next: CPU is what was used between two of them.
public final class ProcessSampler {
    private struct Known {
        var kernelName: String
        var name: String
        var origin: ProcessOrigin?
        var isDockerMachine: Bool
        var script: String?
        var cpuTime: UInt64
        var read: ContinuousClock.Instant
    }

    private var known: [ProcessIdentity: Known] = [:]
    private var buffer: [UInt8]
    private let timebase: mach_timebase_info_data_t

    public init() {
        buffer = [UInt8](repeating: 0, count: Self.argumentsLimit)
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        self.timebase = timebase
    }

    /// Every process of the user's that is running now.
    public func sample() -> [RunningProcess] {
        var seen: [ProcessIdentity: Known] = [:]
        var processes: [RunningProcess] = []
        let user = getuid()
        for pid in Self.allPIDs() {
            guard let info = Self.info(of: pid), info.pbi_uid == user, info.pbi_status != UInt32(SZOMB),
                let usage = Self.usage(of: pid)
            else { continue }
            let id = ProcessIdentity(info)
            let now = ContinuousClock.now
            // The kernel counts in the ticks of the chip, not in nanoseconds.
            let ticks = usage.ri_user_time &+ usage.ri_system_time
            let time = UInt64(Double(ticks) * Double(timebase.numer) / Double(timebase.denom))
            let kernelName = Self.name(of: info)
            let before = known[id]
            // A process that became another program has another name, and its arguments are new.
            var current: Known
            if let before, before.kernelName == kernelName {
                current = before
            } else {
                let read = arguments(of: pid)
                let name = Self.shownName(kernelName, read?.arguments.first)
                current = Known(
                    kernelName: kernelName, name: name, origin: read?.origin, isDockerMachine: false,
                    script: Self.script(name, read?.arguments ?? []),
                    cpuTime: time, read: now)
            }
            var cpu: Double?
            if let before {
                let elapsed = before.read.duration(to: now) / .nanoseconds(1)
                if elapsed > 0 { cpu = Double(time >= before.cpuTime ? time - before.cpuTime : 0) / elapsed * 100 }
            }
            // Asked until it is so: the machine opens its disk only after it has started.
            if !current.isDockerMachine, RunningProcess.isVirtualMachine(current.name) {
                current.isDockerMachine = Self.openFiles(of: pid).contains { $0.contains("/\(ProcessOrigin.docker)/") }
            }
            current.cpuTime = time
            current.read = now
            seen[id] = current
            var process = RunningProcess(
                id: id, parent: pid_t(info.pbi_ppid), name: current.name, origin: current.origin, cpu: cpu,
                memory: usage.ri_phys_footprint)
            process.isDockerMachine = current.isDockerMachine
            process.script = current.script
            processes.append(process)
        }
        known = seen
        return processes
    }

    /// The whole command of a process, for its details. Nil when it is gone.
    public static func command(of process: ProcessIdentity) -> [String]? {
        var buffer = [UInt8](repeating: 0, count: argumentsLimit)
        let read = arguments(of: process.pid, into: &buffer)
        return ProcessIdentity(process.pid) == process ? read?.arguments : nil
    }

    /// The program's own name for itself, unless it wrote something else there.
    static func shownName(_ kernelName: String, _ first: String?) -> String {
        guard var first, !first.isEmpty, !first.contains(" ") else { return kernelName }
        // A login shell's starts with a dash.
        if first.hasPrefix("-") { first.removeFirst() }
        let name = (first as NSString).lastPathComponent
        return name.isEmpty ? kernelName : name
    }

    private static let interpreters = ["node", "python", "ruby", "perl", "bun", "deno", "php"]

    /// The script that an interpreter was given. Only its name: what else is
    /// in the arguments can be a secret, or a whole program.
    static func script(_ name: String, _ arguments: [String]) -> String? {
        // `python3.13` is one too.
        let plain = name.lowercased().prefix { $0.isLetter }
        guard interpreters.contains(String(plain)) else { return nil }
        for (index, argument) in arguments.enumerated().dropFirst() {
            if argument == "-m" { return arguments.dropFirst(index + 1).first }
            if ["-c", "-e", "-p", "--eval", "--print", "-r"].contains(argument) { return nil }
            if argument.hasPrefix("-") || argument == "run" { continue }
            let script = (argument as NSString).lastPathComponent
            return script.isEmpty || script.count > 60 ? nil : script
        }
        return nil
    }

    private static let argumentsLimit: Int = {
        var mib: [Int32] = [CTL_KERN, KERN_ARGMAX]
        var limit: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctl(&mib, 2, &limit, &size, nil, 0) == 0 && limit > 0 ? Int(limit) : 1 << 20
    }()

    private func arguments(of pid: pid_t) -> ProcessArguments? { Self.arguments(of: pid, into: &buffer) }

    private static func arguments(of pid: pid_t, into buffer: inout [UInt8]) -> ProcessArguments? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = buffer.count
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return nil }
        return ProcessArguments(buffer[..<size])
    }

    private static func allPIDs() -> [pid_t] {
        let stride = MemoryLayout<pid_t>.stride
        // Room for those that start in between.
        var pids = [pid_t](repeating: 0, count: Int(max(proc_listallpids(nil, 0), 0)) + 256)
        let count = proc_listallpids(&pids, Int32(pids.count * stride))
        return pids.prefix(Int(max(count, 0))).filter { $0 > 0 }
    }

    private static func info(of pid: pid_t) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size ? info : nil
    }

    private static func usage(of pid: pid_t) -> rusage_info_v4? {
        var usage = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        return result == 0 ? usage : nil
    }

    /// The paths of the files a process has open.
    private static func openFiles(of pid: pid_t) -> [String] {
        let stride = MemoryLayout<proc_fdinfo>.stride
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0 else { return [] }
        var open = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / stride)
        let used = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &open, Int32(open.count * stride))
        return open.prefix(Int(max(used, 0)) / stride).compactMap { file in
            guard file.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) else { return nil }
            var info = vnode_fdinfowithpath()
            let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
            guard proc_pidfdinfo(pid, file.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, size) == size else { return nil }
            return withUnsafeBytes(of: info.pvip.vip_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        }
    }

    private static func name(of info: proc_bsdinfo) -> String {
        func text(_ field: some Any) -> String {
            withUnsafeBytes(of: field) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        }
        let name = text(info.pbi_name)
        return name.isEmpty ? text(info.pbi_comm) : name
    }
}
