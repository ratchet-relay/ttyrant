import Foundation

/// Putting a turn's files back as they were before it, one file at a time,
/// and taking that back. A stack: a file is reverted only from the newest
/// turn that changed it, and only while it is still as that turn left it,
/// so nothing done to it since is ever written over. Blocking: each call
/// snapshots the working tree.
public enum TurnRevert {
    /// Why a file cannot be reverted, or put back, now.
    public enum Lock: Equatable, Sendable {
        case running
        case tooLarge
        case snapshotGone
        case treeGone
        /// Changed before the turn's first snapshot of its repository, so
        /// what the user had in it is not known.
        case unsure
        /// A later turn changed the file and still holds that change; named
        /// as the user would find it, such as "turn 5".
        case laterTurn(String)
        /// A later turn wrote it too, but is `unsure` of it and so cannot
        /// revert it; named as in `laterTurn`.
        case laterTurnUnsure(String)
        /// It differs from how the turn left it, or from how it was reverted.
        case changedSince
        case unknown

        public func reason(reverted: Bool) -> String {
            switch self {
            case .running: "The turn is still running"
            case .tooLarge: "Too large to be in the turn's snapshots, so it cannot be put back"
            case .snapshotGone: "Git has pruned this turn's snapshots"
            case .treeGone: "Its working tree is gone"
            case .unsure: "Changed before the turn's first snapshot here: reverting could lose work that was not committed"
            case .laterTurn(let turn): "Changed again in \(turn): revert it there first"
            case .laterTurnUnsure(let turn): "Also changed in \(turn), which cannot revert it: that change would be lost"
            case .changedSince:
                reverted
                    ? "Changed since it was reverted: putting the turn's version back would lose that"
                    : "Changed since the turn: reverting would lose that"
            case .unknown: "Git could not compare it with the turn's snapshots"
            }
        }
    }

    public enum State: Equatable, Sendable {
        /// As the turn left it: it can be reverted.
        case ready
        /// Reverted; it can be put back unless locked.
        case reverted(Lock?)
        case locked(Lock)
    }

    /// A turn that began after the one looked at, of any agent, with the
    /// name to give it.
    public struct Later: Sendable {
        public var name: String
        public var turn: Agent.Turn

        public init(name: String, turn: Agent.Turn) {
            self.name = name
            self.turn = turn
        }
    }

    /// What can be done with each file of one repository's part of a turn, by path.
    public static func states(of part: Agent.Turn.Part, running: Bool, later: [Later]) -> [String: State] {
        let files = part.files ?? []
        let reverted = Set(part.reverted ?? [])
        let unsure = Set(part.unsure ?? [])
        func all(_ lock: Lock) -> [String: State] {
            Dictionary(files.map { ($0.path, reverted.contains($0.path) ? .reverted(lock) : .locked(lock)) }) { first, _ in first }
        }
        if running { return all(.running) }
        guard let after = part.after else { return all(.running) }
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: part.root, isDirectory: &isFolder), isFolder.boolValue else {
            return all(.treeGone)
        }
        guard GitSnapshot.exists(part.before, in: part.root), GitSnapshot.exists(after, in: part.root) else {
            return all(.snapshotGone)
        }
        let snapshotted = files.filter { $0.isTooLarge != true }.map(\.path)
        guard let now = GitSnapshot.take(in: part.root),
            let movedFromAfter = GitSnapshot.differing(snapshotted.filter { !reverted.contains($0) }, between: after, and: now, in: part.root),
            let movedFromBefore = GitSnapshot.differing(snapshotted.filter(reverted.contains), between: part.before, and: now, in: part.root)
        else { return all(.unknown) }

        let newestFirst = later.sorted { $0.turn.started > $1.turn.started }
        var states: [String: State] = [:]
        for file in files {
            let path = file.path
            func holds(_ other: Later, unsure: Bool) -> Bool {
                other.turn.parts.contains { theirs in
                    theirs.root == part.root && theirs.files?.contains { $0.path == path } == true
                        && theirs.reverted?.contains(path) != true && (theirs.unsure?.contains(path) == true) == unsure
                }
            }
            let holder = newestFirst.first { holds($0, unsure: false) }
            // One that is unsure of it may never have touched it, and cannot
            // revert it. If it did write it, this turn's end may have that too.
            let writer = newestFirst.first { holds($0, unsure: true) && $0.turn.mayHaveWritten("\(part.root)/\(path)") }
            let lock: Lock? =
                if file.isTooLarge == true { .tooLarge }
                else if unsure.contains(path) { .unsure }
                else if let holder { .laterTurn(holder.name) }
                else if let writer { .laterTurnUnsure(writer.name) }
                else if movedFromAfter.contains(path) || movedFromBefore.contains(path) { .changedSince }
                else { nil }
            if reverted.contains(path) {
                states[path] = .reverted(lock)
            } else {
                states[path] = lock.map(State.locked) ?? .ready
            }
        }
        return states
    }

    /// Reverts those of `paths` that can be, looking again first. Gives the
    /// part's reverted files after, or nil when git failed partway.
    public static func revert(_ paths: [String], in part: Agent.Turn.Part, later: [Later]) -> [String]? {
        let states = states(of: part, running: false, later: later)
        let ready = paths.filter { states[$0] == .ready }
        guard GitSnapshot.restore(ready, from: part.before, in: part.root) else { return nil }
        return (part.reverted ?? []) + ready.filter { !(part.reverted ?? []).contains($0) }
    }

    /// Puts back the turn's version of those of `paths` that can be, looking
    /// again first. Gives the part's reverted files after, or nil when git
    /// failed partway.
    public static func putBack(_ paths: [String], in part: Agent.Turn.Part, later: [Later]) -> [String]? {
        guard let after = part.after else { return part.reverted ?? [] }
        let states = states(of: part, running: false, later: later)
        let free = Set(paths.filter { states[$0] == .reverted(nil) })
        guard GitSnapshot.restore(Array(free), from: after, in: part.root) else { return nil }
        return (part.reverted ?? []).filter { !free.contains($0) }
    }
}
