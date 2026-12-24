import Darwin

/// A process, told apart from a later one that was given the same number.
struct ProcessIdentity: Hashable, Codable, Sendable {
    let pid: pid_t
    private let seconds: UInt64
    private let microseconds: UInt64

    /// Nil when there is no such process, or it is another user's.
    init?(_ pid: pid_t) {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        self.pid = pid
        seconds = info.pbi_start_tvsec
        microseconds = info.pbi_start_tvusec
    }

    /// What the process started, and what that started. Those whose parent
    /// has ended belong to launchd by now and are not found.
    static func descendants(of pid: pid_t) -> Set<ProcessIdentity> {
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
    func signal(_ number: Int32) {
        if ProcessIdentity(pid) == self { kill(pid, number) }
    }
}
