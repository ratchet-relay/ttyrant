import Foundation

/// Cuts a stream of bytes into lines, holding no more than `limit` bytes of
/// one that has not ended.
public struct LineSplitter: Sendable {
    public struct TooLong: Error {}

    private let limit: Int
    private var rest = Data()

    public init(limit: Int) {
        self.limit = limit
    }

    /// The lines that `bytes` ends, without their line breaks.
    public mutating func add(_ bytes: Data) throws -> [Data] {
        var lines: [Data] = []
        var start = bytes.startIndex
        // Only the new bytes are searched: the rest is known to have no end in it.
        while let end = bytes[start...].firstIndex(of: UInt8(ascii: "\n")) {
            guard rest.count + (end - start) <= limit else { throw TooLong() }
            lines.append(rest + bytes[start..<end])
            rest = Data()
            start = end + 1
        }
        rest.append(bytes[start...])
        guard rest.count <= limit else { throw TooLong() }
        return lines
    }
}
