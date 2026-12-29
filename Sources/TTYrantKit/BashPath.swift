import Foundation

/// The path being written at the cursor of a bash script, to complete it.
public struct BashPath: Equatable, Sendable {
    /// The folder it is in so far, in full.
    public let directory: String
    /// The start of a name in that folder, as the shell reads it.
    public let typed: String
    /// Where that start is, in UTF-16 units: what a whole name replaces.
    public let range: NSRange
    /// `cd` takes nothing else.
    public let takesOnlyFolders: Bool
    /// Whether it says so itself, as `./a` and `b/` do. A plain word may be anything.
    public let isPlainWord: Bool
    /// The quote the name is in.
    private let quote: Unicode.Scalar?
    /// Whether that quote is in what is replaced.
    private let opensQuote: Bool

    /// Nil where no path can be: in a comment, after a variable, or in a
    /// folder that is not known. One that starts at no folder is from where
    /// the last `cd` before it goes, or from `home`.
    public static func at(_ cursor: Int, in text: String, home: String = NSHomeDirectory()) -> BashPath? {
        let before = (text as NSString).substring(to: cursor)
        let script = BashText(before)
        guard let word = script.openWord else { return nil }
        // `--out=x` and `OUT=x` have one after the sign.
        let sign = word.text.firstIndex(of: "=").flatMap { $0 < word.text.firstIndex { "'\"\\".contains($0) } ?? word.text.endIndex ? $0 : nil }
        let path = sign.map { String(word.text[word.text.index(after: $0)...]) } ?? word.text
        let isAssignment = sign.map { word.text[..<$0].wholeMatch(of: /[A-Za-z_][A-Za-z0-9_]*/) != nil } ?? true
        guard let read = Read(path), !(path.hasPrefix("~/") && !isAssignment) else { return nil }
        // A command with no slash is one the shell looks for elsewhere.
        if !read.hasSlash, path.isEmpty || path == "~" || word.isCommand && sign == nil && !path.hasPrefix(".") { return nil }

        var base: String? = home
        for folder in script.folders { base = folder == "-" ? nil : Read(folder).flatMap { resolved($0.all, folder, from: base, home: home) } }
        guard let directory = resolved(read.folder, path, from: base, home: home) else { return nil }
        guard read.quoteAtName == nil || read.quoteAtName == read.quote else { return nil }
        let length = read.name.utf16.count
        return BashPath(
            directory: directory, typed: read.typed, range: NSRange(location: cursor - length, length: length),
            takesOnlyFolders: word.command == "cd", isPlainWord: !read.hasSlash && !path.hasPrefix("."), quote: read.quote,
            opensQuote: read.quote != nil && read.quoteAtName == nil)
    }

    /// `path` as read, and `written` for whether its tilde is one to the shell.
    private static func resolved(_ path: String, _ written: String, from base: String?, home: String) -> String? {
        if written == "~" { return home }
        if written.hasPrefix("~/") { return joined(home, String(path.dropFirst(2))) }
        if written.hasPrefix("~") { return nil }
        if path.hasPrefix("/") { return joined("/", path) }
        return base.map { joined($0, path) }
    }

    /// One way to write each, for what was read of it to be found again. A
    /// `..` stays, as it can go elsewhere than back from a link.
    private static func joined(_ folder: String, _ path: String) -> String {
        "/" + (folder + "/" + path).split(separator: "/").filter { $0 != "." }.joined(separator: "/")
    }

    /// A whole name as the script is to have it, in place of `range`. Nil
    /// for one that no one would write. `next` is what is after the cursor.
    public func written(_ name: String, isFolder: Bool, before next: Character? = nil) -> String? {
        guard !Macro.hasControlCharacters(name) else { return nil }
        var result = opensQuote ? quote.map(String.init) ?? "" : ""
        switch quote {
        case "'":
            guard !name.contains("'") else { return nil }
            result += name
        case "\"": result += ShellQuoting.escaped(name, "\\\"$`")
        default: result += ShellQuoting.escaped(name, " !\"#$&'()*;<=>?[\\]^`{|}~")
        }
        if isFolder { return result + "/" }
        guard let quote, !isClosed(before: next) else { return result }
        return result + String(quote)
    }

    /// Whether `next`, which is after the cursor, is the closing quote of
    /// the name. It is not written again then.
    public func isClosed(before next: Character?) -> Bool {
        quote.map { next == Character($0) } ?? false
    }

    /// A word without its quotes and backslashes; nil when the shell would
    /// make something else of it.
    private struct Read {
        /// All of it, and its part up to the last slash, as the shell reads them.
        var all = ""
        var folder = ""
        /// What is after that slash, as written and as read.
        var name = ""
        var typed = ""
        var hasSlash = false
        /// The quote it is in at the end, and right after that slash.
        var quote: Unicode.Scalar?
        var quoteAtName: Unicode.Scalar?

        init?(_ word: String) {
            guard !word.contains("{$") else { return nil }
            var rest = word.unicodeScalars[...]
            while let scalar = rest.popFirst() {
                var read: Unicode.Scalar? = scalar
                name.unicodeScalars.append(scalar)
                switch (quote, scalar) {
                case (nil, "'"), (nil, "\""):
                    quote = scalar
                    read = nil
                case ("'", "'"), ("\"", "\""):
                    quote = nil
                    read = nil
                case (nil, "\\"), ("\"", "\\"):
                    guard let next = rest.first else { return nil }
                    if quote == nil || "\\\"$`".unicodeScalars.contains(next) {
                        name.unicodeScalars.append(next)
                        read = rest.removeFirst()
                    }
                case (nil, "*"), (nil, "?"), (nil, "["), (nil, "{"), (nil, "$"), (nil, "`"), ("\"", "$"), ("\"", "`"): return nil
                default: break
                }
                guard let read else { continue }
                all.unicodeScalars.append(read)
                typed.unicodeScalars.append(read)
                if read == "/" {
                    (folder, name, typed, hasSlash, quoteAtName) = (all, "", "", true, quote)
                }
            }
        }
    }
}
