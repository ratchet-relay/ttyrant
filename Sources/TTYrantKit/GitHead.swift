import Foundation

/// The branch a working tree is on, read from its files: cheap enough to
/// ask for every tab without running git.
public enum GitHead {
    /// The branch checked out in the working tree holding `directory`, the
    /// first seven characters of the commit when none is, or nil outside a
    /// working tree.
    public static func branch(holding directory: String) -> String? {
        var url = URL(fileURLWithPath: directory).standardizedFileURL
        let files = FileManager.default
        while url.path != "/" {
            let dotGit = url.appendingPathComponent(".git")
            var isDirectory: ObjCBool = false
            if files.fileExists(atPath: dotGit.path, isDirectory: &isDirectory) {
                guard let gitDirectory = isDirectory.boolValue ? dotGit : linkedGitDirectory(dotGit, in: url),
                    let head = try? String(contentsOf: gitDirectory.appendingPathComponent("HEAD"), encoding: .utf8)
                else { return nil }
                return branch(fromHead: head)
            }
            url.deleteLastPathComponent()
        }
        return nil
    }

    /// The name in a HEAD file's contents.
    static func branch(fromHead contents: String) -> String? {
        let head = contents.trimmingCharacters(in: .whitespacesAndNewlines)
        if head.hasPrefix("ref: ") {
            let ref = head.dropFirst(5)
            return ref.hasPrefix("refs/heads/") ? String(ref.dropFirst(11)) : String(ref)
        }
        return head.isEmpty ? nil : String(head.prefix(7))
    }

    /// A linked worktree's `.git` is a file naming its git directory.
    private static func linkedGitDirectory(_ file: URL, in root: URL) -> URL? {
        guard let contents = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        let line = contents.trimmingCharacters(in: .whitespacesAndNewlines)
        guard line.hasPrefix("gitdir: ") else { return nil }
        let path = String(line.dropFirst(8))
        return path.hasPrefix("/") ? URL(fileURLWithPath: path) : root.appendingPathComponent(path).standardizedFileURL
    }
}
