import Foundation

/// A web search for text selected in a terminal.
public enum WebSearch {
    /// More than this is no search, and may be more than was meant to leave the Mac.
    static let longest = 300

    public static func url(for selection: String) -> URL? {
        let words = selection.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !words.isEmpty, words.count <= longest else { return nil }
        // A plus in a query stands for a space unless it is escaped.
        let plain = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        return words.addingPercentEncoding(withAllowedCharacters: plain)
            .flatMap { URL(string: "https://www.google.com/search?q=\($0)") }
    }
}
