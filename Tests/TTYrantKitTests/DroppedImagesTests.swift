import Foundation
import Testing
@testable import TTYrantKit

@Suite struct DroppedImagesTests {
    private let files = FileManager.default

    /// A folder to hold the drops folder, so that a test can look beside it.
    private func parent() throws -> URL {
        let url = files.temporaryDirectory.appendingPathComponent("ttyrant-drops-\(UUID().uuidString)")
        try files.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func age(_ url: URL, by seconds: TimeInterval, before now: Date) throws {
        try files.setAttributes([.modificationDate: now.addingTimeInterval(-seconds)], ofItemAtPath: url.path)
    }

    @Test func imagesGoAfterSevenDaysAndNewerOnesStay() throws {
        let parent = try parent()
        defer { try? files.removeItem(at: parent) }
        let drops = parent.appendingPathComponent("drops")
        let now = Date()
        let old = try DroppedImages.save(png: Data("old".utf8), in: drops)
        let recent = try DroppedImages.save(png: Data("recent".utf8), in: drops)
        let new = try DroppedImages.save(png: Data("new".utf8), in: drops)
        try age(old, by: 7 * 24 * 3600 + 60, before: now)
        try age(recent, by: 7 * 24 * 3600 - 60, before: now)

        #expect(DroppedImages.sweep(in: drops, now: now) == [old.lastPathComponent])
        #expect(Set(try files.contentsOfDirectory(atPath: drops.path)) == [recent.lastPathComponent, new.lastPathComponent])
        #expect(try Data(contentsOf: new) == Data("new".utf8))
    }

    @Test func aMissingFolderIsNotAnErrorAndIsNotMade() throws {
        let parent = try parent()
        defer { try? files.removeItem(at: parent) }
        let drops = parent.appendingPathComponent("drops")
        #expect(DroppedImages.sweep(in: drops).isEmpty)
        #expect(!files.fileExists(atPath: drops.path))
    }

    /// Old files beside the folder, in a folder inside it and behind a link
    /// in it all stay.
    @Test func nothingOutsideTheFolderIsTouched() throws {
        let parent = try parent()
        defer { try? files.removeItem(at: parent) }
        let drops = parent.appendingPathComponent("drops")
        let inner = drops.appendingPathComponent("inner")
        try files.createDirectory(at: inner, withIntermediateDirectories: true)
        let beside = parent.appendingPathComponent("beside.png")
        let nested = inner.appendingPathComponent("nested.png")
        for url in [beside, nested] { try Data("x".utf8).write(to: url) }
        let link = drops.appendingPathComponent("link.png")
        try files.createSymbolicLink(at: link, withDestinationURL: beside)

        // Far enough ahead that everything, the link too, is old.
        let later = Date().addingTimeInterval(30 * 24 * 3600)
        #expect(DroppedImages.sweep(in: drops, now: later).isEmpty)
        for url in [beside, nested, link] { #expect(files.fileExists(atPath: url.path)) }
    }

    @Test func aFolderThatIsALinkIsNotFollowed() throws {
        let parent = try parent()
        defer { try? files.removeItem(at: parent) }
        let elsewhere = parent.appendingPathComponent("elsewhere")
        let image = try DroppedImages.save(png: Data("x".utf8), in: elsewhere)
        let drops = parent.appendingPathComponent("drops")
        try files.createSymbolicLink(at: drops, withDestinationURL: elsewhere)

        #expect(DroppedImages.sweep(in: drops, now: Date().addingTimeInterval(30 * 24 * 3600)).isEmpty)
        #expect(files.fileExists(atPath: image.path))
    }
}
