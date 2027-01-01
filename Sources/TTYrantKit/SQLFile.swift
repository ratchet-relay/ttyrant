import Foundation

/// A file of SQL from anywhere on the disk, open in a query tab. Unlike a
/// `SavedQuery` it is the user's own, so writing it keeps its encoding and
/// its permissions.
public struct SQLFile: Hashable, Sendable {
    /// How its text is written. UTF-16 always starts with a byte order mark:
    /// without one it cannot be told from other things.
    public enum Encoding: String, Sendable {
        case utf8 = "utf-8"
        case utf8WithMark = "utf-8-bom"
        case utf16LittleEndian = "utf-16le"
        case utf16BigEndian = "utf-16be"

        fileprivate var mark: [UInt8] {
            switch self {
            case .utf8: []
            case .utf8WithMark: [0xEF, 0xBB, 0xBF]
            case .utf16LittleEndian: [0xFF, 0xFE]
            case .utf16BigEndian: [0xFE, 0xFF]
            }
        }

        fileprivate var ofText: String.Encoding {
            switch self {
            case .utf8, .utf8WithMark: .utf8
            case .utf16LittleEndian: .utf16LittleEndian
            case .utf16BigEndian: .utf16BigEndian
            }
        }

        fileprivate init(of data: Data) {
            self = [.utf8WithMark, .utf16LittleEndian, .utf16BigEndian].first { data.starts(with: $0.mark) } ?? .utf8
        }

        fileprivate func data(_ text: String) -> Data? {
            text.data(using: ofText).map { Data(mark) + $0 }
        }
    }

    public enum Problem: LocalizedError, Equatable {
        case notAFile
        case tooLarge(bytes: Int, megabytes: Int)
        case notText
        case cannotEncode

        public var errorDescription: String? {
            switch self {
            case .notAFile: "It is not a file."
            case .tooLarge(let bytes, let megabytes):
                "It is \(Int64(bytes).formatted(.byteCount(style: .file))), and files over \(megabytes.formatted()) MB are not opened. Change the limit in Settings, Databases."
            case .notText: "Its text is not UTF-8, or UTF-16 with a byte order mark."
            case .cannotEncode: "Its encoding cannot hold this text."
            }
        }
    }

    public let url: URL
    public let encoding: Encoding

    public init(url: URL, encoding: Encoding) {
        self.url = url
        self.encoding = encoding
    }

    public var name: String { url.lastPathComponent }
    public var exists: Bool { FileManager.default.fileExists(atPath: url.path) }

    /// Reads a file's text exactly as it is, or throws: what would not come
    /// out the same when written again is refused. `megabytes` are Finder's,
    /// of a million bytes; nil is for a file already open.
    public static func read(_ url: URL, megabytes: Int? = nil) throws -> (file: SQLFile, text: String) {
        // A link has a size of its own.
        let values = try url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        // Reading a pipe or a device may never end.
        guard values.isRegularFile == true else { throw Problem.notAFile }
        if let megabytes, let bytes = values.fileSize, bytes > megabytes * 1_000_000 {
            throw Problem.tooLarge(bytes: bytes, megabytes: megabytes)
        }
        let data = try Data(contentsOf: url)
        let encoding = Encoding(of: data)
        // UTF-16 without its mark can pass for UTF-8, with a NUL beside each letter.
        guard let text = String(data: data.dropFirst(encoding.mark.count), encoding: encoding.ofText),
            !text.utf8.contains(0), encoding.data(text) == data
        else { throw Problem.notText }
        return (SQLFile(url: url, encoding: encoding), text)
    }

    /// Writes it in one step over what is there, whose permissions and other
    /// attributes stay. Where a link leads is written, not the link.
    public func write(_ text: String) throws {
        guard let data = encoding.data(text) else { throw Problem.cannotEncode }
        let files = FileManager.default
        let target = url.resolvingSymlinksInPath()
        guard files.fileExists(atPath: target.path) else { return try data.write(to: target, options: .atomic) }
        // Putting a new file in its place would get around its being locked for writing.
        guard files.isWritableFile(atPath: target.path) else {
            throw CocoaError(.fileWriteNoPermission, userInfo: [NSFilePathErrorKey: target.path])
        }
        let folder = try files.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: target, create: true)
        defer { try? files.removeItem(at: folder) }
        let new = folder.appendingPathComponent(target.lastPathComponent)
        try data.write(to: new)
        _ = try files.replaceItemAt(target, withItemAt: new)
    }
}
