import Darwin
import Foundation

/// A `ttyrant://` link, read. Any web page can open one, so each is taken as
/// written by a stranger: what is not exactly as expected is refused.
public enum AppLink: Equatable, Sendable {
    /// The agent that opened a pull request, by the pull request's URL.
    case pullRequest(String)
    /// The agent that works on a ticket, by the ticket's key.
    case ticket(String)
    /// The agent with this Claude session, resumed when it is not open.
    case session(String)
    /// A new tab in a folder.
    case open(folder: String)
    /// A page of Settings by its id; nil is Settings as it was left.
    case settings(page: String?)
    /// A new tab with a command, in the home folder when it names none.
    case command(String, folder: String)

    /// Why a link was refused, as the user is told.
    public struct Refusal: Error, Equatable, Sendable {
        public var reason: String
        init(_ reason: String) { self.reason = reason }
    }

    /// The installed app's scheme, and that of a development build. macOS
    /// decides which of them an app is sent.
    public static let schemes: Set<String> = ["ttyrant", "ttyrant-dev"]
    static let maxLength = 8192

    /// Reads a link without touching the disk. `pullURLs` finds the URLs of pull requests in a text.
    public init(
        _ url: URL, home: String = NSHomeDirectory(), pullURLs: (String) -> [String] = { _ in [] }
    ) throws(Refusal) {
        let text = url.absoluteString
        guard text.utf8.count <= Self.maxLength else { throw Refusal("It is too long.") }
        guard let parts = URLComponents(string: text), let scheme = parts.scheme, Self.schemes.contains(scheme.lowercased()),
            parts.user == nil, parts.password == nil, parts.port == nil
        else { throw Refusal("It is not a TTYrant link.") }
        // An unescaped # would cut a command short without a word.
        guard parts.percentEncodedFragment == nil else { throw Refusal("It has a # that is not written as %23.") }

        let path = try Self.decoded(parts.percentEncodedPath).split(separator: "/").joined(separator: "/")
        let query = try Self.query(parts.percentEncodedQuery)
        func values(_ required: String, optional: String? = nil) throws(Refusal) -> (String, String?) {
            guard path.isEmpty, query.keys.allSatisfy({ $0 == required || $0 == optional }) else {
                throw Refusal("It has a part TTYrant does not know.")
            }
            guard let value = query[required], !value.isEmpty else { throw Refusal("It has no “\(required)”.") }
            return (value, optional.flatMap { query[$0] })
        }

        switch parts.host?.lowercased() {
        case "pr":
            let (value, _) = try values("url")
            guard let found = pullURLs(value).first, value.hasPrefix(found),
                value.dropFirst(found.count).first.map({ "/?#".contains($0) }) ?? true
            else { throw Refusal("It does not name a pull request TTYrant knows.") }
            self = .pullRequest(found)
        case "ticket":
            let key = try values("key").0.trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else { throw Refusal("It has no “key”.") }
            self = .ticket(key)
        case "session":
            guard query.isEmpty, let id = UUID(uuidString: path) else { throw Refusal("It does not name a session.") }
            self = .session(id.uuidString.lowercased())
        case "open":
            self = .open(folder: try Self.folder(try values("path").0, home: home))
        case "settings":
            guard query.isEmpty else { throw Refusal("It has a part TTYrant does not know.") }
            self = .settings(page: path.isEmpty ? nil : path)
        case "command":
            let (command, folder) = try values("c", optional: "d")
            guard command.contains(where: { $0 != " " }) else { throw Refusal("Its command is empty.") }
            self = .command(command, folder: try Self.folder(folder ?? "~", home: home))
        default:
            throw Refusal("TTYrant has no such link.")
        }
    }

    private static func query(_ text: String?) throws(Refusal) -> [String: String] {
        var found: [String: String] = [:]
        for item in (text ?? "").split(separator: "&") {
            let pair = item.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let name = try decoded(String(pair[0]))
            guard found[name] == nil else { throw Refusal("It gives “\(name)” twice.") }
            // A + stays one: `chmod +x` must not lose it.
            found[name] = pair.count > 1 ? try decoded(String(pair[1])) : ""
        }
        return found
    }

    /// Text without its percent encoding, when it is plain to see what it says.
    private static func decoded(_ text: String) throws(Refusal) -> String {
        guard let value = text.removingPercentEncoding else { throw Refusal("Its encoding is broken.") }
        guard !value.unicodeScalars.contains(where: isDeceptive) else {
            throw Refusal("It has a line break, or a character that can’t be seen.")
        }
        return value
    }

    /// Whether a character can make text read as one thing and run as
    /// another: it ends a line, moves what is around it, shows nothing, or
    /// passes for a space.
    static func isDeceptive(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator, .surrogate, .privateUse, .unassigned: true
        case .spaceSeparator: scalar != " "
        // U+2800 is a braille pattern with no dots.
        default: scalar.properties.isDefaultIgnorableCodePoint || scalar == "\u{2800}"
        }
    }

    // MARK: Folders

    /// An absolute path, from one that may start in the home folder.
    private static func folder(_ path: String, home: String) throws(Refusal) -> String {
        let full = path == "~" ? home : path.hasPrefix("~/") ? home + path.dropFirst() : path
        guard full.hasPrefix("/"), !full.hasPrefix("//") else { throw Refusal("Its folder is not a full path.") }
        let parts = full.split(separator: "/").filter { $0 != "." }
        guard !parts.contains("..") else { throw Refusal("Its folder is not a full path.") }
        return "/" + parts.joined(separator: "/")
    }

    /// Checks that a link's folder is there and on this Mac. A look at a
    /// folder on a server can connect to it, so what is known to be remote
    /// is refused by its path, before the disk is asked.
    public static func checkFolder(_ path: String) throws(Refusal) {
        try checkFolder(path, mounts: mounts())
    }

    static func checkFolder(_ path: String, mounts: [(path: String, isLocal: Bool)]) throws(Refusal) {
        let remote = Refusal("Its folder is not on this Mac.")
        guard !isRemote(path, mounts) else { throw remote }
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isFolder), isFolder.boolValue else {
            throw Refusal("There is no folder at \(path).")
        }
        // Where its symbolic links lead.
        var info = statfs()
        guard statfs(path, &info) == 0, info.f_flags & UInt32(MNT_LOCAL) != 0 else { throw remote }
    }

    private static func isRemote(_ path: String, _ mounts: [(path: String, isLocal: Bool)]) -> Bool {
        // Disks here seldom tell upper from lower case.
        let parts = path.lowercased().split(separator: "/")
        // Where macOS mounts servers as somebody looks there.
        if let first = parts.first, ["net", "network", "home"].contains(first) { return true }
        let holding = mounts.filter { parts.starts(with: $0.path.lowercased().split(separator: "/")) }
        return holding.max { $0.path.count < $1.path.count }?.isLocal == false
    }

    private static func mounts() -> [(path: String, isLocal: Bool)] {
        var list: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&list, MNT_NOWAIT)
        guard count > 0, let list else { return [] }
        defer { free(list) }
        return UnsafeBufferPointer(start: list, count: Int(count)).map { info in
            func text<T>(_ field: T) -> String {
                withUnsafeBytes(of: field) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            }
            return (text(info.f_mntonname), info.f_flags & UInt32(MNT_LOCAL) != 0 && text(info.f_fstypename) != "autofs")
        }
    }
}
