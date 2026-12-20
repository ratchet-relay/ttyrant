import Foundation

/// What a link found in terminal text means, where the text alone says
/// more than the terminal's own matcher: `developer.apple.com/account` is a
/// web address, not a relative path, and the period that ends a sentence is
/// not part of a link.
public enum DetectedLink {
    /// The web address a detected link stands for, when that differs from
    /// how the terminal would open it: a host and path written without a
    /// scheme, or an http(s) URL with sentence punctuation after it. Nil
    /// leaves the link to the terminal. `isLocalFile` says whether a
    /// relative path names a file or folder in the shell's directory, which
    /// wins over a web address of the same spelling.
    public static func webURL(_ text: String, isLocalFile: (String) -> Bool) -> URL? {
        let link = trimmed(text)
        guard !link.isEmpty else { return nil }
        // A colon and digits after a host is its port, not a scheme.
        if let scheme = link.range(of: "^[A-Za-z][A-Za-z0-9+.-]*:(?![0-9])", options: .regularExpression) {
            let name = link[scheme].dropLast().lowercased()
            guard name == "http" || name == "https", link != text else { return nil }
            return URL(string: link)
        }
        guard let first = link.first, !"/~.$".contains(first) else { return nil }
        let host = link.prefix { $0 != "/" && $0 != "?" && $0 != "#" }
            .split(separator: ":", maxSplits: 1).first.map(String.init) ?? ""
        guard host.range(of: #"^([A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?\.)+[A-Za-z]{2,}$"#, options: .regularExpression) != nil
        else { return nil }
        let labels = host.lowercased().split(separator: ".")
        guard let top = labels.last, webDomains.contains(String(top)) || labels.first == "www" else { return nil }
        guard !isLocalFile(link), !isLocalFile(text) else { return nil }
        return URL(string: "https://" + link)
    }

    /// The text without what ends a sentence after it: `.,;:!?` and quotes,
    /// and a closing bracket the link did not open.
    public static func trimmed(_ text: String) -> String {
        var link = Substring(text)
        while let last = link.last {
            if ".,;:!?'\"".contains(last) {
                link.removeLast()
            } else if let open = ([")": "(", "]": "[", "}": "{"] as [Character: Character])[last],
                link.filter({ $0 == open }).count < link.filter({ $0 == last }).count
            {
                link.removeLast()
            } else {
                break
            }
        }
        return String(link)
    }

    /// Top-level domains common in links and unlikely as file extensions.
    /// Left out on purpose, as files end in them: md, rs, py, sh, pl, so, ts, js, cc, mk.
    static let webDomains: Set<String> = [
        "com", "org", "net", "io", "dev", "app", "ai", "co", "gov", "edu", "mil", "info", "biz", "me", "tv",
        "us", "uk", "ca", "de", "fr", "jp", "au", "nl", "eu", "ch", "se", "no", "dk", "fi", "es", "it", "ie",
        "nz", "br", "mx", "in", "cn", "kr", "ru", "xyz", "cloud", "tech", "site", "online", "page",
        "blog", "news", "store", "shop", "email", "team", "tools", "build", "run", "systems", "social",
    ]
}
