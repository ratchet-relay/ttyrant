import Darwin

/// How many files, terminals and connections the app may hold open at once.
///
/// macOS gives an app 256, and every pane takes two. What runs in a pane gets
/// the limit it would have had, not the app's.
public enum OpenFileLimit {
    /// What it was before `raise`.
    static let original = current

    static var current: rlim_t {
        var limit = rlimit()
        return getrlimit(RLIMIT_NOFILE, &limit) == 0 ? limit.rlim_cur : 256
    }

    /// Call it before anything is started. Never lowers the limit.
    public static func raise(to wanted: rlim_t = 4096) {
        guard original < wanted else { return }
        var limit = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &limit) == 0 else { return }
        limit.rlim_cur = min(wanted, limit.rlim_max)
        setrlimit(RLIMIT_NOFILE, &limit)
    }

    /// `original`, as the shell's `ulimit` takes it.
    static var originalForShell: String { original > rlim_t(Int32.max) ? "unlimited" : "\(original)" }
}
