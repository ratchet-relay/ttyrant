import Darwin
import Foundation

/// A process, told apart from a later one that was given the same number.
public struct ProcessIdentity: Hashable, Codable, Sendable {
    public let pid: pid_t
    private let seconds: UInt64
    private let microseconds: UInt64

    /// Nil when there is no such process, or it is another user's.
    public init?(_ pid: pid_t) {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        self.init(info)
    }

    /// From what the kernel already told of it.
    init(_ info: proc_bsdinfo) {
        self.init(pid: pid_t(info.pbi_pid), seconds: info.pbi_start_tvsec, microseconds: info.pbi_start_tvusec)
    }

    init(pid: pid_t, seconds: UInt64, microseconds: UInt64 = 0) {
        self.pid = pid
        self.seconds = seconds
        self.microseconds = microseconds
    }

    public var started: Date { Date(timeIntervalSince1970: Double(seconds) + Double(microseconds) / 1_000_000) }

    /// What the process started, and what that started. Those whose parent
    /// has ended belong to launchd by now and are not found.
    public static func descendants(of pid: pid_t) -> Set<ProcessIdentity> {
        var found: Set<ProcessIdentity> = []
        var parents = [pid]
        while let parent = parents.popLast() {
            var children = [pid_t](repeating: 0, count: 1024)
            _ = proc_listchildpids(parent, &children, Int32(children.count * MemoryLayout<pid_t>.stride))
            for child in children where child > 0 {
                if let identity = ProcessIdentity(child), found.insert(identity).inserted { parents.append(child) }
            }
        }
        return found
    }

    /// Signals it if it is still the same process.
    public func signal(_ number: Int32) {
        if ProcessIdentity(pid) == self { kill(pid, number) }
    }
}
