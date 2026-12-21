import Foundation

/// Finds the file a path Command-clicked in the terminal means. Claude
/// writes paths relative to where it works, which need not be the shell's
/// folder, and shortens long ones with `...` in the middle, as in
/// `ratchet-spring/.../listener/Acknowledgment.java`.
public enum LocalLink {
    /// The file or folder `link` names, tried against each folder of `bases`
    /// in turn and then the repository each is in. Nil when none has it.
    /// Blocking: a shortened path asks git.
    public static func resolve(_ link: String, in bases: [String]) -> String? {
        var path = withoutPosition(link.trimmingCharacters(in: .whitespaces))
        if path.hasPrefix("~/") { path = NSHomeDirectory() + path.dropFirst(1) }
        guard !path.isEmpty else { return nil }
        let folders = searched(bases)
        let components = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        if let gap = components.firstIndex(where: { $0 == "..." || $0 == "…" }) {
            let head = components[..<gap].joined(separator: "/")
            let tail = components[(gap + 1)...].filter { !$0.isEmpty }.joined(separator: "/")
            guard !tail.isEmpty else { return nil }
            if path.hasPrefix("/") { return expand(head: "", tail: tail, in: head.isEmpty ? "/" : head) }
            for folder in folders {
                if let found = expand(head: head, tail: tail, in: folder) { return found }
            }
            return nil
        }
        if path.hasPrefix("/") { return exists(path) ? path : nil }
        for folder in folders {
            let joined = (folder as NSString).appendingPathComponent(path)
            if exists(joined) { return (joined as NSString).standardizingPath }
        }
        return nil
    }

    /// `name.swift:12` and `name.swift:12:5` name a place in the file; the
    /// file is what is opened.
    static func withoutPosition(_ path: String) -> String {
        var result = Substring(path)
        for _ in 0..<2 {
            guard let colon = result.lastIndex(of: ":"),
                !result[result.index(after: colon)...].isEmpty,
                result[result.index(after: colon)...].allSatisfy(\.isNumber)
            else { break }
            result = result[..<colon]
        }
        return String(result)
    }

    /// The folders to look in: each base, then the top of the repository
    /// it is in, each once.
    private static func searched(_ bases: [String]) -> [String] {
        var folders: [String] = []
        for base in bases where !base.isEmpty && !folders.contains(base) { folders.append(base) }
        for base in bases {
            if let root = repository(of: base), !folders.contains(root) { folders.append(root) }
        }
        return folders
    }

    private static func repository(of folder: String) -> String? {
        var url = URL(fileURLWithPath: folder).standardizedFileURL
        while url.path != "/" {
            if FileManager.default.fileExists(atPath: url.appendingPathComponent(".git").path) { return url.path }
            url.deleteLastPathComponent()
        }
        return nil
    }

    /// The file git tracks under `folder` whose path starts `head` and ends
    /// `tail`, the shortest when several do.
    private static func expand(head: String, tail: String, in folder: String) -> String? {
        let start = head.isEmpty ? folder : (folder as NSString).appendingPathComponent(head)
        guard exists(start) else { return nil }
        let pattern = ":(glob)**/" + escaped(tail)
        guard let output = Git.run(["ls-files", "-z", "--", pattern], in: start) else { return nil }
        let matches = output.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
        guard let best = matches.min(by: { ($0.count, $0) < ($1.count, $1) }) else { return nil }
        let found = (start as NSString).appendingPathComponent(best)
        return exists(found) ? found : nil
    }

    /// A path in a glob, its own wildcards taken as plain characters.
    private static func escaped(_ path: String) -> String {
        var result = ""
        for character in path {
            if "*?[]\\".contains(character) { result.append("\\") }
            result.append(character)
        }
        return result
    }

    private static func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }
}
