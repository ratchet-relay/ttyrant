import Foundation
import Testing
@testable import TTYrantKit

@Suite struct SQLFileTests {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let text = "select 'né 🐘';\r\n\tselect 2;\n"

    init() throws { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }

    private func file(_ bytes: Data, _ name: String = "a.sql") throws -> URL {
        let url = folder.appendingPathComponent(name)
        try bytes.write(to: url)
        return url
    }

    @Test func everyEncodingIsReadAndWrittenBackTheSame() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let written: [(SQLFile.Encoding, Data)] = try [
            (.utf8, Data(text.utf8)), (.utf8WithMark, Data([0xEF, 0xBB, 0xBF]) + Data(text.utf8)),
            (.utf16LittleEndian, Data([0xFF, 0xFE]) + #require(text.data(using: .utf16LittleEndian))),
            (.utf16BigEndian, Data([0xFE, 0xFF]) + #require(text.data(using: .utf16BigEndian))),
        ]
        for (encoding, bytes) in written {
            let url = try file(bytes)
            let read = try SQLFile.read(url)
            #expect(read.file.encoding == encoding && Array(read.text.utf16) == Array(text.utf16))
            try read.file.write("x")
            #expect(try SQLFile.read(url).text == "x")
            try read.file.write(text)
            #expect(try Data(contentsOf: url) == bytes)
        }
        #expect(try SQLFile.read(file(Data())).text.isEmpty)
    }

    @Test func whatIsNotTextIsRefused() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let bad: [Data] = try [
            // Windows-1252, UTF-16 without its mark, half a character of it, half a pair, and UTF-32.
            Data([0x6E, 0xE9]), #require("select 1".data(using: .utf16LittleEndian)), Data([0xFF, 0xFE, 0x41]),
            Data([0xFF, 0xFE, 0x00, 0xD8]), Data([0xFF, 0xFE, 0, 0, 0x41, 0, 0, 0]),
        ]
        for bytes in bad {
            let url = try file(bytes)
            #expect(throws: SQLFile.Problem.notText) { try SQLFile.read(url) }
        }
        #expect(throws: SQLFile.Problem.notAFile) { try SQLFile.read(folder) }
        #expect(throws: (any Error).self) { try SQLFile.read(folder.appendingPathComponent("gone.sql")) }
    }

    @Test func aFileOverTheLimitIsRefusedAlsoThroughALink() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let exact = try file(Data(repeating: 0x61, count: 1_000_000))
        #expect(try SQLFile.read(exact, megabytes: 1).text.utf8.count == 1_000_000)
        let over = try file(Data(repeating: 0x61, count: 1_000_001), "b.sql")
        let link = folder.appendingPathComponent("link.sql")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: over)
        for url in [over, link] {
            #expect(throws: SQLFile.Problem.tooLarge(bytes: 1_000_001, megabytes: 1)) { try SQLFile.read(url, megabytes: 1) }
            #expect(throws: Never.self) { try SQLFile.read(url) }
        }
    }

    @Test func aFileInAFolderThatCannotBeChangedIsStillWritten() throws {
        let files = FileManager.default
        defer {
            try? files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
            try? files.removeItem(at: folder)
        }
        let url = try file(Data("a longer old text".utf8))
        try files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        let written = try SQLFile.read(url).file.write("new")
        #expect(try Data(contentsOf: url) == Data("new".utf8) && !written.hasChanged)
        #expect(try files.contentsOfDirectory(atPath: folder.path) == ["a.sql"])
    }

    @Test func aFolderInTheFilesPlaceIsNotReplaced() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = try file(Data("old".utf8))
        let opened = try SQLFile.read(url).file
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        let inside = url.appendingPathComponent("keep.sql")
        try Data("keep".utf8).write(to: inside)
        #expect(opened.hasChanged)
        #expect(throws: SQLFile.Problem.notAFile) { try opened.write("new") }
        #expect(try String(contentsOf: inside, encoding: .utf8) == "keep")
    }

    @Test func writingKeepsPermissionsAttributesAndLinks() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = FileManager.default
        let url = try file(Data("old".utf8))
        try files.setAttributes([.posixPermissions: 0o640], ofItemAtPath: url.path)
        setxattr(url.path, "com.example.note", "x", 1, 0, 0)
        let link = folder.appendingPathComponent("link.sql")
        try files.createSymbolicLink(at: link, withDestinationURL: url)
        try SQLFile.read(link).file.write("new")
        #expect(try String(contentsOf: url, encoding: .utf8) == "new")
        #expect(try files.attributesOfItem(atPath: link.path)[.type] as? FileAttributeType == .typeSymbolicLink)
        #expect(try files.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int == 0o640)
        #expect(getxattr(url.path, "com.example.note", nil, 0, 0, 0) == 1)

        // A link to nothing has its file made again, and stays a link.
        let far = folder.appendingPathComponent("far.sql")
        try files.createSymbolicLink(atPath: far.path, withDestinationPath: "link2.sql")
        try files.createSymbolicLink(atPath: folder.appendingPathComponent("link2.sql").path, withDestinationPath: "made.sql")
        try SQLFile(url: far, encoding: .utf8).write("again")
        #expect(try files.destinationOfSymbolicLink(atPath: far.path) == "link2.sql")
        #expect(try String(contentsOf: folder.appendingPathComponent("made.sql"), encoding: .utf8) == "again")
        let loop = folder.appendingPathComponent("loop.sql")
        try files.createSymbolicLink(atPath: loop.path, withDestinationPath: "loop.sql")
        #expect(throws: (any Error).self) { try SQLFile(url: loop, encoding: .utf8).write("x") }

        try files.setAttributes([.posixPermissions: 0o440], ofItemAtPath: url.path)
        #expect(throws: (any Error).self) { try SQLFile.read(url).file.write("no") }
        #expect(try String(contentsOf: url, encoding: .utf8) == "new")
    }
}
