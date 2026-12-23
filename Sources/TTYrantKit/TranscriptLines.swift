import Foundation

/// The lines of a transcript as it grows, a little more each time.
struct TranscriptLines: Sendable {
    let path: String
    private var offset: UInt64 = 0
    /// The end of the last read, short of a line's end.
    private var partial = Data()

    /// How much is read at once.
    static let chunk = 8 << 20

    /// Goes on from `offset`, where a line starts.
    init(path: String, from offset: UInt64 = 0) {
        self.path = path
        self.offset = offset
    }

    /// Where the whole lines read so far end: where to go on from later.
    var end: UInt64 { offset - UInt64(partial.count) }

    /// Whether the transcript is shorter than what was read of it: it was
    /// written over, so has to be read again from its start.
    var wasWrittenOver: Bool {
        guard let file = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? file.close() }
        return ((try? file.seekToEnd()) ?? 0) < offset
    }

    /// The whole lines in the next part of what the transcript has gained,
    /// or nil when there is no more.
    mutating func next() -> [Data]? {
        guard let file = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? file.close() }
        guard (try? file.seek(toOffset: offset)) != nil,
            let data = try? file.read(upToCount: Self.chunk), !data.isEmpty
        else { return nil }
        offset += UInt64(data.count)
        return lines(adding: data)
    }

    /// The whole lines once `data` goes on from the last part.
    mutating func lines(adding data: Data) -> [Data] {
        var bytes = partial
        bytes.append(data)
        guard let end = bytes.lastIndex(of: UInt8(ascii: "\n")) else {
            partial = bytes
            return []
        }
        partial = Data(bytes[bytes.index(after: end)...])
        return bytes[..<end].split(separator: UInt8(ascii: "\n")).map { Data($0) }
    }
}
