import Foundation

/// Text made safe to stand as one word on a shell's command line.
public enum ShellQuote {
    /// A path with a backslash before every character a shell would read
    /// as something else, the way Terminal names a dropped file. A path of
    /// plain characters comes back as it is.
    public static func escaped(_ path: String) -> String {
        var result = ""
        for character in path {
            let plain = character.isLetter || character.isNumber || "/._-+,:@%=~".contains(character)
            // A line break cannot be escaped with a backslash: that joins lines.
            if character == "\n" {
                result += "'\n'"
            } else {
                if !plain { result.append("\\") }
                result.append(character)
            }
        }
        // A leading tilde would be taken for a home directory.
        return result.hasPrefix("~") ? "\\" + result : result
    }
}
