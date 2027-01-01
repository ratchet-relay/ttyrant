import Foundation

/// A working tree as it stood at one moment, kept as a git tree object:
/// tracked files with their edits, and untracked files git does not ignore.
/// Taken through a copy of the index, so the user's own index, stash and
/// refs are never touched. An agent's turn is the change between two of them.
public enum GitSnapshot {
    /// The repository a directory is in: its working tree's top folder.
    /// A path not there yet, such as a file about to be written in a new
    /// folder, is looked up from its nearest folder that is.
    public static func root(of directory: String) -> String? {
        var folder = directory
        var isFolder: ObjCBool = false
        while !(FileManager.default.fileExists(atPath: folder, isDirectory: &isFolder) && isFolder.boolValue) {
            let parent = (folder as NSString).deletingLastPathComponent
            guard !parent.isEmpty, parent != folder else { return nil }
            folder = parent
        }
        return Git.run(["rev-parse", "--show-toplevel"], in: folder).flatMap(line)
    }

    /// The tree of the commit checked out, or the empty tree when there is
    /// none.
    public static func head(in root: String) -> String? {
        Git.run(["rev-parse", "--verify", "--quiet", "HEAD^{tree}"], in: root).flatMap(line)
            ?? Git.run(["mktree"], in: root).flatMap(line)
    }

    /// What a turn is measured from in a working tree it comes to only
    /// partway through.
    public struct Arrival: Equatable, Sendable {
        public var before: String
        /// The files changed between the turn's start and the look at them,
        /// by path: `before` has them as committed, and work of the user's
        /// in them that was not is lost to it.
        public var unsure: [String]
    }

    /// The working tree under `root` as it was when a turn began at
    /// `started`, as far as can be told now. The turn's first edit there may
    /// already have landed, so a file that is not as committed is the user's
    /// work only if it was last changed before the turn. Nil when git could
    /// not. Blocking, as `take` is.
    public static func arrival(in root: String, since started: Date) -> Arrival? {
        guard let head = head(in: root) else { return nil }
        // In a folder made during the turn, such as a new worktree, nothing is older.
        if let made = try? FileManager.default.attributesOfItem(atPath: root)[.creationDate] as? Date, made >= started {
            return Arrival(before: head, unsure: [])
        }
        guard let now = take(in: root), let files = changes(from: head, to: now, in: root) else { return nil }
        var doubted = Set(files.map(\.path).filter {
            changed($0, in: root) >= started || isMoved($0, in: root, since: started)
        })
        if !doubted.isEmpty {
            // A folder moved and then written in does not show that it was moved.
            guard let renames = renames(from: head, to: now, in: root) else { return nil }
            doubted.formUnion(renames.filter { doubted.contains($0.from) }.map(\.to))
        }
        // A committed file put back where a folder is now takes the place of all in it.
        let unsure = files.map(\.path).filter { path in
            var place = path
            while !place.isEmpty {
                if doubted.contains(place) { return true }
                place = (place as NSString).deletingLastPathComponent
            }
            return false
        }
        guard !unsure.isEmpty else { return Arrival(before: now, unsure: []) }
        return replacing(unsure, in: now, from: head, root: root).map { Arrival(before: $0, unsure: unsure) }
    }

    /// The files git takes for renamed between two snapshots.
    private static func renames(from before: String, to after: String, in root: String) -> [(from: String, to: String)]? {
        guard let output = Git.run(
            ["diff", "--name-status", "-z", "--find-renames", "--diff-filter=R", before, after], in: root)
        else { return nil }
        // Each is `R<similarity>`, the old path and the new, each ended by a NUL.
        let fields = output.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
        return stride(from: 0, to: fields.count - 2, by: 3).map { (fields[$0 + 1], fields[$0 + 2]) }
    }

    /// When a file was last written, moved or replaced. That of a file that
    /// is gone is when its folder last changed, which is no earlier. Not the
    /// modification date, which a move or a copy can carry along.
    private static func changed(_ path: String, in root: String) -> Date {
        var place = (root as NSString).appendingPathComponent(path)
        var status = stat()
        while lstat(place, &status) != 0 {
            let parent = (place as NSString).deletingLastPathComponent
            guard parent != place, !parent.isEmpty else { return .distantFuture }
            place = parent
        }
        return date(status.st_ctimespec)
    }

    /// Whether a folder `path` is in, under `root`, was moved since
    /// `started`: that leaves the files in it as old as they were. It changes
    /// the folder's status alone, where a file saved in it changes both dates.
    private static func isMoved(_ path: String, in root: String, since started: Date) -> Bool {
        var folder = (path as NSString).deletingLastPathComponent
        while !folder.isEmpty {
            var status = stat()
            if lstat((root as NSString).appendingPathComponent(folder), &status) == 0,
                date(status.st_ctimespec) >= started, date(status.st_mtimespec) < started
            {
                return true
            }
            folder = (folder as NSString).deletingLastPathComponent
        }
        return false
    }

    private static func date(_ time: timespec) -> Date {
        Date(timeIntervalSince1970: Double(time.tv_sec) + Double(time.tv_nsec) / 1e9)
    }

    /// `tree` with `paths` as they are in `other`, gone if it lacks them.
    private static func replacing(_ paths: [String], in tree: String, from other: String, root: String) -> String? {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("ttyrant-arrival-\(UUID().uuidString).index")
        let list = scratch.appendingPathExtension("paths")
        defer {
            try? FileManager.default.removeItem(at: scratch)
            try? FileManager.default.removeItem(at: list)
        }
        let environment = ["GIT_INDEX_FILE": scratch.path, "GIT_LITERAL_PATHSPECS": "1"]
        guard (try? Data(paths.joined(separator: "\0").utf8).write(to: list)) != nil,
            Git.run(["read-tree", tree], in: root, environment: environment) != nil,
            // Without a refresh, which would read every file there is.
            Git.run(
                ["reset", "--quiet", "--no-refresh", "--pathspec-from-file=\(list.path)", "--pathspec-file-nul", other], in: root,
                environment: environment) != nil
        else { return nil }
        return Git.run(["write-tree"], in: root, environment: environment).flatMap(line)
    }

    /// Every working tree of the repository `root` is in, the main one
    /// first, that is still on disk.
    public static func worktrees(of root: String) -> [String] {
        guard let output = Git.run(["worktree", "list", "--porcelain"], in: root) else { return [] }
        return String(decoding: output, as: UTF8.self)
            .split(separator: "\n")
            .filter { $0.hasPrefix("worktree ") }
            .map { String($0.dropFirst("worktree ".count)) }
            .filter { FileManager.default.fileExists(atPath: $0) }
    }

    /// Whether the working tree at `root` is a linked one, not the main one:
    /// its `.git` is a file that points into the repository's `worktrees`.
    /// A submodule's points elsewhere.
    public static func isLinked(_ root: String) -> Bool {
        let file = (root as NSString).appendingPathComponent(".git")
        guard let link = try? String(contentsOfFile: file, encoding: .utf8) else { return false }
        let folder = link.trimmingCharacters(in: .whitespacesAndNewlines) as NSString
        return link.hasPrefix("gitdir:") && (folder.deletingLastPathComponent as NSString).lastPathComponent == "worktrees"
    }

    /// The repository a directory is in, the same for all its working trees:
    /// the folder git keeps it in. A submodule is one of its own. Read from
    /// the disk, without running git.
    public static func repository(of directory: String) -> String? {
        var folder = URL(fileURLWithPath: directory).standardizedFileURL
        var isFolder: ObjCBool = false
        while !FileManager.default.fileExists(atPath: folder.appendingPathComponent(".git").path, isDirectory: &isFolder) {
            guard folder.path != "/" else { return nil }
            folder.deleteLastPathComponent()
        }
        var place = folder.appendingPathComponent(".git")
        if !isFolder.boolValue {
            guard let link = try? String(contentsOf: place, encoding: .utf8), link.hasPrefix("gitdir:") else { return nil }
            let path = link.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespacesAndNewlines)
            place = URL(fileURLWithPath: path, relativeTo: URL(fileURLWithPath: folder.path, isDirectory: true)).standardizedFileURL
            // A linked tree has a folder in its repository's `worktrees`.
            let trees = place.deletingLastPathComponent()
            if trees.lastPathComponent == "worktrees" { place = trees.deletingLastPathComponent() }
        }
        return place.resolvingSymlinksInPath().path
    }

    /// The tree of the commit a working tree was made at: the oldest its
    /// HEAD's reflog remembers, so commits made in it since still count as
    /// change. The commit checked out when there is no reflog.
    public static func creation(of worktree: String) -> String? {
        if let log = Git.run(["reflog", "--format=%H", "HEAD"], in: worktree),
            let first = String(decoding: log, as: UTF8.self).split(separator: "\n").last,
            let tree = Git.run(["rev-parse", "--verify", "--quiet", "\(first)^{tree}"], in: worktree).flatMap(line)
        {
            return tree
        }
        return head(in: worktree)
    }

    /// Whether a command or path names a working tree: its whole path, or
    /// its folder's name standing alone, as in `git -C ../name` or
    /// `cd name`, and not as part of a longer name like `name-2`.
    public static func names(_ root: String, in text: String) -> Bool {
        if text.contains(root) { return true }
        let name = (root as NSString).lastPathComponent
        guard !name.isEmpty else { return false }
        let joining = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        var searched = text.startIndex..<text.endIndex
        while let found = text.range(of: name, range: searched) {
            let before = found.lowerBound == text.startIndex ? nil : text[text.index(before: found.lowerBound)]
            let after = found.upperBound == text.endIndex ? nil : text[found.upperBound]
            let standsAlone = [before, after].allSatisfy { character in
                character.map { !$0.unicodeScalars.allSatisfy(joining.contains) } ?? true
            }
            if standsAlone { return true }
            searched = found.upperBound..<text.endIndex
        }
        return false
    }

    /// Whether a command commits or pushes from a working tree other than by
    /// being in it already, or runs one of `commands` from it: each a tool
    /// and the words that follow it, which publish in some other way.
    public static func publishes(from root: String, in command: String, commands: [[String]] = []) -> Bool {
        ShellCommandReader.publishes(from: root, in: command, commands: commands)
    }

    /// Whether a snapshot is still in the repository: git prunes trees no
    /// commit holds, as these are, once they are a couple of weeks old.
    public static func exists(_ tree: String, in root: String) -> Bool {
        Git.run(["cat-file", "-e", "\(tree)^{tree}"], in: root) != nil
    }

    /// Writes the working tree under `root` as a tree and gives its id. Nil
    /// when git could not. Blocking: it reads every changed file.
    public static func take(in root: String) -> String? { snapshot(in: root)?.tree }

    /// An untracked file larger than this is left out of a snapshot: a
    /// dataset, a log or a build product would otherwise be copied into
    /// the repository every time it changed.
    public static let largestUntracked = 10 * 1024 * 1024

    /// A snapshot's tree, and the untracked files too large to be in it,
    /// with when each was last changed.
    public struct Snapshot: Equatable, Sendable {
        public var tree: String
        public var skipped: [String: Date]
    }

    public static func snapshot(in root: String, largest: Int = largestUntracked) -> Snapshot? {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("ttyrant-snapshot-\(UUID().uuidString).index")
        let list = scratch.appendingPathExtension("paths")
        defer {
            try? FileManager.default.removeItem(at: scratch)
            try? FileManager.default.removeItem(at: list)
        }
        // A copy of the real index keeps what git knows of each file's
        // timestamps, so only files changed since are read again.
        if let index = Git.run(["rev-parse", "--path-format=absolute", "--git-path", "index"], in: root).flatMap(line),
            FileManager.default.fileExists(atPath: index)
        {
            try? FileManager.default.copyItem(atPath: index, toPath: scratch.path)
        }
        let environment = ["GIT_INDEX_FILE": scratch.path, "GIT_LITERAL_PATHSPECS": "1"]
        // Tracked files as they are, then the untracked ones not ignored,
        // but for those too large.
        guard Git.run(["add", "--update"], in: root, environment: environment) != nil,
            let untracked = Git.run(["ls-files", "-z", "--others", "--exclude-standard", "--", "."], in: root)
        else { return nil }
        var small: [String] = []
        var skipped: [String: Date] = [:]
        for record in untracked.split(separator: 0) {
            let path = String(decoding: record, as: UTF8.self)
            let attributes = try? FileManager.default.attributesOfItem(atPath: (root as NSString).appendingPathComponent(path))
            if let size = attributes?[.size] as? Int, size > largest, attributes?[.type] as? FileAttributeType == .typeRegular {
                skipped[path] = attributes?[.modificationDate] as? Date ?? .distantPast
            } else {
                small.append(path)
            }
        }
        if !small.isEmpty {
            guard (try? Data(small.joined(separator: "\0").utf8).write(to: list)) != nil,
                Git.run(["add", "--pathspec-from-file=\(list.path)", "--pathspec-file-nul"], in: root, environment: environment) != nil
            else { return nil }
        }
        guard let tree = Git.run(["write-tree"], in: root, environment: environment).flatMap(line) else { return nil }
        return Snapshot(tree: tree, skipped: skipped)
    }

    /// One file's change between two snapshots.
    public struct File: Codable, Equatable, Identifiable, Sendable {
        public var id: String { path }
        public var path: String
        /// Nil for a binary file.
        public var added: Int?
        public var deleted: Int?
        /// An untracked file changed during the turn but too large to be in
        /// its snapshots: changed, with no diff to show.
        public var isTooLarge: Bool?

        public init(path: String, added: Int?, deleted: Int?, isTooLarge: Bool? = nil) {
            self.path = path
            self.added = added
            self.deleted = deleted
            self.isTooLarge = isTooLarge
        }
    }

    /// The files that differ between two snapshots, by path.
    public static func changes(from before: String, to after: String, in root: String) -> [File]? {
        guard before != after else { return [] }
        guard let output = Git.run(["diff", "--numstat", "-z", "--no-renames", before, after], in: root) else {
            return nil
        }
        // Each record is `added<TAB>deleted<TAB>path` ended by a NUL; a
        // binary file has `-` for both counts.
        return output.split(separator: 0).compactMap { record in
            let fields = String(decoding: record, as: UTF8.self).split(separator: "\t", maxSplits: 2)
            guard fields.count == 3 else { return nil }
            return File(path: String(fields[2]), added: Int(fields[0]), deleted: Int(fields[1]))
        }
    }

    /// One file's change between two snapshots, as a diff page draws it.
    public static func diff(
        of path: String, from before: String, to after: String, options: GitDiff.Options = GitDiff.Options(), in root: String
    ) -> GitDiff? {
        var arguments = ["diff", "--no-color", "--no-ext-diff", "--no-renames", "-U\(max(0, options.contextLines))"]
        if options.ignoresWhitespace { arguments.append("-w") }
        return Git.run(arguments + [before, after, "--", path], in: root).map(GitDiff.init)
    }

    /// The whole file, with its change between two snapshots marked in it.
    public static func wholeFile(_ path: String, from before: String, to after: String, in root: String) -> GitDiff? {
        Git.run(["diff", "--no-color", "--no-ext-diff", "--no-renames", "-U\(wholeLimit)", before, after, "--", path], in: root)
            .map { GitDiff($0, limit: wholeLimit) }
    }

    /// The most lines of a whole file. More than of a change, as it is asked for one file at a time.
    static let wholeLimit = 50_000

    /// Each file's change between two snapshots, by path, as `diff` gives it.
    /// Git runs once for all: a run for each takes seconds for many files.
    public static func diffs(of paths: [String], from before: String, to after: String, in root: String) -> [String: GitDiff] {
        // The quoting and the prefixes are said, as the user's settings can change them.
        guard !paths.isEmpty, let output = Git.run(
            ["-c", "core.quotePath=false", "diff", "--no-color", "--no-ext-diff", "--no-renames", "--src-prefix=a/", "--dst-prefix=b/", "-U\(GitDiff.Options().contextLines)", before, after, "--"] + paths,
            in: root)
        else { return [:] }
        let byHeader = Dictionary(paths.map { (Data("diff --git a/\($0) b/\($0)".utf8), $0) }) { first, _ in first }
        var parts: [String: Data] = [:]
        var path: String?
        // Every line of a file's content starts with a sign, so a header is no such line.
        for line in output.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false) {
            if line.starts(with: Data("diff --git ".utf8)) { path = byHeader[Data(line)] }
            guard let path else { continue }
            parts[path, default: Data()] += line + [UInt8(ascii: "\n")]
        }
        var diffs = parts.mapValues(GitDiff.init)
        // A path git quotes, as for a line break or a quote in it, is not told by its header.
        for path in paths where diffs[path] == nil { diffs[path] = diff(of: path, from: before, to: after, in: root) }
        return diffs
    }

    /// Which of `paths` differ between two snapshots: in content, in mode,
    /// or by being in one and not the other. Nil when git could not tell.
    public static func differing(_ paths: [String], between first: String, and second: String, in root: String) -> Set<String>? {
        guard !paths.isEmpty, first != second else { return [] }
        guard
            let output = Git.run(
                ["diff", "--name-only", "-z", "--no-renames", first, second, "--"] + paths, in: root,
                environment: ["GIT_LITERAL_PATHSPECS": "1"])
        else { return nil }
        return Set(output.split(separator: 0).map { String(decoding: $0, as: UTF8.self) })
    }

    /// Writes `paths` in the working tree under `root` as they are in
    /// `tree`, with their modes, and deletes those it does not hold along
    /// with any folder that leaves empty. Goes through a scratch index, so
    /// the user's index is never touched. False when git could not.
    public static func restore(_ paths: [String], from tree: String, in root: String) -> Bool {
        guard !paths.isEmpty else { return true }
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("ttyrant-restore-\(UUID().uuidString).index")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let environment = ["GIT_INDEX_FILE": scratch.path, "GIT_LITERAL_PATHSPECS": "1"]
        guard Git.run(["read-tree", tree], in: root, environment: environment) != nil,
            let listed = Git.run(["ls-files", "-z", "--"] + paths, in: root, environment: environment)
        else { return false }
        let held = Set(listed.split(separator: 0).map { String(decoding: $0, as: UTF8.self) })
        // Deletions first: a file may stand where the tree has a folder.
        for path in paths where !held.contains(path) {
            let url = URL(fileURLWithPath: root).appendingPathComponent(path)
            // Not following a link: a link is deleted, not what it points at.
            if (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil {
                guard (try? FileManager.default.removeItem(at: url)) != nil else { return false }
            }
            removeEmptyFolders(above: url, upTo: root)
        }
        let written = paths.filter(held.contains)
        guard !written.isEmpty else { return true }
        return Git.run(["checkout-index", "--force", "--"] + written, in: root, environment: environment) != nil
    }

    private static func removeEmptyFolders(above file: URL, upTo root: String) {
        let top = URL(fileURLWithPath: root).standardizedFileURL.path
        var folder = file.deletingLastPathComponent().standardizedFileURL
        while folder.path.hasPrefix(top + "/"),
            let contents = try? FileManager.default.contentsOfDirectory(atPath: folder.path), contents.isEmpty
        {
            guard (try? FileManager.default.removeItem(at: folder)) != nil else { return }
            folder = folder.deletingLastPathComponent()
        }
    }

    private static func line(_ data: Data) -> String? {
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
}
