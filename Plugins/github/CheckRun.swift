import PluginKit

/// One run of a check on a pull request's last commit.
struct CheckRun: Equatable {
    /// What runs of the same check share: the workflow and the name.
    var workflow: String
    var name: String
    /// In ISO 8601 and UTC, as GitHub gives it; nil when it has not started.
    var started: String?
    /// GitHub's word for how it ended, such as `SUCCESS`; nil until it has.
    var outcome: String?

    /// Whether it came after another run of the same check. One still
    /// waiting to start is the newest.
    func isNewer(than other: CheckRun) -> Bool {
        func order(_ run: CheckRun) -> (Int, String) {
            if let started = run.started { return (1, started) }
            return (run.outcome == nil ? 2 : 0, "")
        }
        return order(self) >= order(other)
    }

    /// One answer for all the checks: failing when any has failed, else
    /// running while any has not finished, else passing. GitHub lists the
    /// runs of a check that a newer one replaced too, often canceled for it:
    /// only the newest run of each counts.
    static func taken(together runs: [CheckRun]) -> PullRequest.Checks? {
        guard !runs.isEmpty else { return nil }
        var newest: [[String]: CheckRun] = [:]
        for run in runs {
            let check = [run.workflow, run.name]
            if let known = newest[check], !run.isNewer(than: known) { continue }
            newest[check] = run
        }
        var running = false
        for run in newest.values {
            switch run.outcome {
            case "FAILURE", "ERROR", "TIMED_OUT", "CANCELLED", "ACTION_REQUIRED", "STARTUP_FAILURE": return .failing
            case "SUCCESS", "NEUTRAL", "SKIPPED": break
            default: running = true
            }
        }
        return running ? .running : .passing
    }
}
