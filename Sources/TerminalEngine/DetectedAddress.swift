import Foundation

/// An address in terminal text that can be acted on from a menu.
public enum DetectedAddress: Equatable, Sendable {
    /// An http or https address.
    case web(URL)
    case email(String)
    /// A file or folder that is there, by its full path.
    case file(String, isDirectory: Bool)

    /// The file or folder at a path, or nil when there is none.
    public init?(existingPath path: String) {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else { return nil }
        self = .file(path, isDirectory: isDirectory.boolValue)
    }
}

extension DetectedLink {
    /// The web or email address around `index` in a line of text, and which
    /// of its characters spell it. `isLocalFile` is as for `webURL`.
    public static func address(
        in line: [Character], at index: Int, isLocalFile: (String) -> Bool
    ) -> (range: Range<Int>, address: DetectedAddress)? {
        guard line.indices.contains(index), isAddressCharacter(line[index]) else { return nil }
        var lower = index
        while lower > 0, isAddressCharacter(line[lower - 1]) { lower -= 1 }
        var upper = index + 1
        while upper < line.count, isAddressCharacter(line[upper]) { upper += 1 }
        let run = String(line[lower..<upper])

        /// Where `text`, found at `start` in the run, is in the line, when `index` is on it.
        func range(of text: some StringProtocol, at start: String.Index) -> Range<Int>? {
            let first = lower + run.distance(from: run.startIndex, to: start)
            let range = first..<min(first + text.count, upper)
            return range.contains(index) ? range : nil
        }

        for scheme in run.matches(of: /[Hh][Tt][Tt][Pp][Ss]?:\/\//) {
            let link = trimmed(String(run[scheme.range.lowerBound...]))
            if let range = range(of: link, at: scheme.range.lowerBound), let url = webURL(withScheme: link) {
                return (range, .web(url))
            }
        }
        for match in run.matches(of: /[A-Za-z0-9][A-Za-z0-9._%+\-]*@(?:[A-Za-z0-9](?:[A-Za-z0-9\-]*[A-Za-z0-9])?\.)+[A-Za-z]{2,}/) {
            // A user and host that are part of something else are no email:
            // `git@github.com:owner/repo`, `postgres://me@example.com/db`.
            let before = run[..<match.range.lowerBound], after = run[match.range.upperBound...]
            guard !before.contains("://"), !before.hasSuffix("/"), !after.hasPrefix("/"), !after.hasPrefix("@"),
                !(after.hasPrefix(":") && after.count > 1)
            else { continue }
            if let range = range(of: match.output, at: match.range.lowerBound) {
                return (range, .email(String(match.output)))
            }
        }
        // Written without a scheme, as a Command-click takes it too.
        let start = run.firstIndex { !"([".contains($0) } ?? run.startIndex
        let link = trimmed(String(run[start...]))
        if let range = range(of: link, at: start), let url = webURL(link, isLocalFile: isLocalFile) {
            return (range, .web(url))
        }
        return nil
    }

    /// What could be a path around `index` in a line of text, a line number
    /// after it included. Whether there is such a file is for the caller to find out.
    public static func path(in line: [Character], at index: Int) -> (range: Range<Int>, path: String)? {
        guard line.indices.contains(index), isPathCharacter(line[index]) else { return nil }
        var lower = index
        while lower > 0, isPathCharacter(line[lower - 1]) { lower -= 1 }
        var upper = index + 1
        while upper < line.count, isPathCharacter(line[upper]) { upper += 1 }
        let path = trimmed(String(line[lower..<upper]))
        let range = lower..<min(lower + path.count, upper)
        guard range.contains(index), path.contains(where: { $0.isLetter || $0.isNumber }) else { return nil }
        return (range, path)
    }

    private static func isPathCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || "/._-~+@:…".contains(character)
    }

    /// What the target of a hyperlink (OSC 8) is, when it is a web or email
    /// address or a file that is there.
    public static func address(ofHyperlink target: String) -> DetectedAddress? {
        if let url = webURL(withScheme: target) { return .web(url) }
        if let url = URL(string: target), url.isFileURL { return DetectedAddress(existingPath: url.path) }
        guard target.lowercased().hasPrefix("mailto:"),
            let path = URLComponents(string: target)?.path,
            path.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9._%+\-]*@[A-Za-z0-9.\-]+/) != nil
        else { return nil }
        return .email(path)
    }

    private static func webURL(withScheme link: String) -> URL? {
        guard let url = URL(string: link), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
            url.host()?.isEmpty == false
        else { return nil }
        return url
    }

    /// Whether a character can be in an address. The lines a program draws
    /// its boxes with cannot, so an address in a box ends at its border.
    private static func isAddressCharacter(_ character: Character) -> Bool {
        guard let ascii = character.asciiValue else { return character.isLetter || character.isNumber }
        return ascii > 0x20 && ascii < 0x7f && !"<>\"'`{}|\\^".contains(character)
    }
}
