import Foundation
import PluginKit

/// The hosts a plugin's manifest lists under `pages`, and the rules an
/// address has to keep for the app to open it in the browser, or to show it
/// as a link, for that plugin.
///
/// This does not hold a plugin back: it is a program, and can open what it
/// likes by itself. It keeps TTYrant from being the one that opens it.
public struct PluginPages: Equatable, Sendable {
    /// Lowercase, each word for word: no wildcards, and no host beneath one of them.
    public var hosts: [String]

    public init(hosts: [String] = []) {
        self.hosts = hosts
    }

    static let longest = 4096

    /// The address to open, parsed once: what is opened is this, never the
    /// text it came from. Nil for one that breaks a rule: `https`, no user
    /// name or password, the default port, and a host that is listed.
    public func address(_ text: String) -> URL? {
        // What browsers read in ways of their own is turned down outright.
        guard text.utf8.count <= Self.longest, text.utf8.allSatisfy({ $0 > 0x20 && $0 < 0x7f && $0 != UInt8(ascii: "\\") }),
            let parts = URLComponents(string: text), parts.scheme?.lowercased() == "https",
            parts.user == nil, parts.password == nil, parts.port == nil || parts.port == 443,
            let host = parts.host?.lowercased(), hosts.contains(host),
            // As the parser took it apart, and still the same host when read back.
            let url = parts.url, url.scheme?.lowercased() == "https", url.host()?.lowercased() == host, url.user() == nil,
            url.password() == nil, [host, host + ":443"].contains(Self.authority(of: url.absoluteString))
        else { return nil }
        return url
    }

    /// What stands between the `//` and the path, read by hand: a second look at the one part
    /// that says where the page is, which has to agree with the parser's.
    private static func authority(of address: String) -> String? {
        guard let start = address.range(of: "://")?.upperBound else { return nil }
        let rest = address[start...]
        return rest[..<(rest.firstIndex(where: { "/?#".contains($0) }) ?? rest.endIndex)].lowercased()
    }

    /// The hosts in a manifest: a list of plain names, such as `github.com`.
    static func read(_ json: JSON?) throws -> PluginPages {
        guard let json else { return PluginPages() }
        guard case .array(let entries) = json else { throw PluginManifest.Problem("Its \"pages\" are not a list.") }
        let hosts = try entries.map { entry -> String in
            guard let host = entry.text, isHost(host) else {
                throw PluginManifest.Problem(
                    "Its \"pages\" may only name hosts, such as example.com: in lowercase, and without a wildcard, a port or a path.")
            }
            return host
        }
        return PluginPages(hosts: hosts)
    }

    private static func isHost(_ text: String) -> Bool {
        let labels = text.split(separator: ".", omittingEmptySubsequences: false)
        return text.utf8.count <= 253 && labels.count >= 2
            && labels.allSatisfy { label in
                !label.isEmpty && label.first != "-" && label.last != "-"
                    && label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
            }
    }
}
