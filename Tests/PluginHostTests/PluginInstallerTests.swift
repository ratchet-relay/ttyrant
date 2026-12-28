import Foundation
import PluginKit
import Security
import Testing
@testable import PluginHost

@Suite(.endsWhenStuck) struct PluginInstallerTests {
    /// A folder to make plugins in, their archives, and where they are installed.
    private final class Bench {
        let root: URL
        var installer: PluginInstaller
        var source: URL { root.appendingPathComponent("source/plugin") }

        init(
            script: String? = nil, manifest: [String: JSON] = [:], in parent: URL = FileManager.default.temporaryDirectory
        ) throws {
            root = parent.appendingPathComponent("plugin-installer-\(UUID().uuidString)")
            installer = PluginInstaller(folders: PluginFolders(root: root.appendingPathComponent("state")))
            try make(script: script, manifest: manifest)
        }
        deinit { try? FileManager.default.removeItem(at: root) }

        func make(script: String? = nil, manifest: [String: JSON] = [:]) throws {
            try? FileManager.default.removeItem(at: source)
            _ = try Rig.makePlugin(
                in: root.appendingPathComponent("source"), script: script, manifest: manifest, hasOwnProgram: true)
        }

        func write(_ text: String, to name: String) throws {
            try Data(text.utf8).write(to: source.appendingPathComponent(name))
        }

        /// Zips the plugin's folder, or only what is in it.
        func archive(flat: Bool = false, name: String = "plugin.zip") throws -> URL {
            let file = root.appendingPathComponent(name)
            try? FileManager.default.removeItem(at: file)
            let zip = Process()
            zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
            zip.currentDirectoryURL = flat ? source : source.deletingLastPathComponent()
            zip.arguments = ["-qry", file.path, flat ? "." : "plugin"]
            try zip.run()
            zip.waitUntilExit()
            try #require(zip.terminationStatus == 0)
            return file
        }

        /// The same, with a path in it changed to one `zip` would not write. Both are of one length.
        func archive(renaming name: String, to evil: String) throws -> URL {
            try #require(name.utf8.count == evil.utf8.count)
            let file = try archive()
            var data = try Data(contentsOf: file)
            while let range = data.range(of: Data(name.utf8)) { data.replaceSubrange(range, with: Data(evil.utf8)) }
            try data.write(to: file)
            return file
        }

        func problem(_ archive: URL, taken: Set<String> = []) -> String? {
            do {
                installer.discard(try installer.examine(archive, taken: taken))
                return nil
            } catch {
                return (error as? PluginManifest.Problem)?.detail ?? "\(error)"
            }
        }

        var installed: URL { installer.folders.installed.appendingPathComponent("test-plugin") }
        var isTidy: Bool {
            ((try? FileManager.default.contentsOfDirectory(atPath: installer.folders.incoming.path)) ?? []).isEmpty
        }
    }

    private func codesign(_ arguments: String..., file: URL) throws {
        #expect(try Tool.run("/usr/bin/codesign", arguments + [file.path]).status == 0)
    }

    /// So that an update that only repairs a pattern is known to find more.
    @Test func whatTheInstalledOneCouldNotUseIsKnown() throws {
        func tickets(_ match: String) -> [String: JSON] {
            ["provides": ["tickets": ["patterns": [["label": "Keys", "match": .string(match), "in": ["prompt"]]]]]]
        }
        let bench = try Bench(manifest: tickets("[a-z]+"))
        let first = try bench.installer.examine(try bench.archive())
        #expect(first.formerManifest == nil)
        #expect(first.formerRefusals.isEmpty)
        #expect(first.refusals.keys.sorted() == [0])
        try bench.installer.install(first)

        try bench.make(manifest: tickets("KEY-[0-9]+"))
        let update = try bench.installer.examine(try bench.archive())
        #expect(update.refusals.isEmpty)
        #expect(update.formerRefusals.keys.sorted() == [0])
        #expect(update.formerManifest?.ticketPatterns.count == 1)
        bench.installer.discard(update)
    }

    // MARK: Archives

    @Test(arguments: [false, true]) func installsFromAFolderInTheArchiveOrItsTop(flat: Bool) throws {
        let bench = try Bench(script: "exit 0")
        try FileManager.default.createDirectory(
            at: bench.root.appendingPathComponent("source/__MACOSX"), withIntermediateDirectories: true)
        // Brackets mean something to `unzip`.
        let package = try bench.installer.examine(try bench.archive(flat: flat, name: "plugin [1] *.zip"))
        #expect(package.plugin.manifest.id == "test-plugin")
        #expect(package.installed == nil && package.developer == nil)
        #expect(!FileManager.default.fileExists(atPath: bench.installed.path))
        try bench.installer.install(package)
        #expect(try Plugin(folder: bench.installed).manifest.version == "1.0.0")
        #expect(bench.isTidy)
    }

    @Test(arguments: [("plugin/aaaaaaa", "../../../evil"), ("plugin/aaaaaaaa", "/tmp/ttyrant-evi")])
    func refusesAnArchiveThatWritesOutsideItsFolder(name: String, evil: String) throws {
        let bench = try Bench(script: "exit 0")
        let evil = evil.padding(toLength: name.count, withPad: "x", startingAt: 0)
        try bench.write("x", to: String(name.dropFirst("plugin/".count)))
        #expect(bench.problem(try bench.archive(renaming: name, to: evil)) == "The archive tries to write outside its own folder.")
        #expect(bench.isTidy)
        #expect(!FileManager.default.fileExists(atPath: evil))
    }

    /// Not in the temporary folder, whose path is itself through a link: there
    /// a link that is not resolved seems to lead out, whatever the check does.
    @Test func refusesALinkThatLeadsOutAndTakesOneThatStaysIn() throws {
        let caches = try #require(FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first)
        let bench = try Bench(script: "exit 0", in: caches)
        let link = bench.source.appendingPathComponent("link")
        func problem(linkingTo target: String) throws -> String? {
            try? FileManager.default.removeItem(at: link)
            try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: target)
            return bench.problem(try bench.archive())
        }
        #expect(try problem(linkingTo: "program") == nil)
        // The last leads back in by the name of the folder in the archive, which is not the one it is installed as.
        for target in ["..", "../beside", "../other-plugin/program", "nothere", "../plugin/program"] {
            #expect(
                try problem(linkingTo: target) == "The archive has a link to something that is not in its own folder, link.",
                "\(target)")
        }
        // On some versions of macOS `unzip` refuses these, and does not name them.
        for target in ["/etc", "/missing"] {
            #expect(
                try problem(linkingTo: target)?.hasPrefix("The archive has a link to something that is not in its own folder") == true,
                "\(target)")
        }
        #expect(bench.isTidy)
    }

    /// A link to a folder outside, and then a file to put through it.
    @Test func writesNothingThroughALink() throws {
        let bench = try Bench(script: "exit 0")
        let outside = bench.root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: bench.source.appendingPathComponent("aa").path, withDestinationPath: outside.path)
        try FileManager.default.createDirectory(at: bench.source.appendingPathComponent("ab"), withIntermediateDirectories: true)
        try bench.write("x", to: "ab/evil")
        #expect(bench.problem(try bench.archive(renaming: "plugin/ab/", to: "plugin/aa/")) != nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
        #expect(bench.isTidy)
    }

    @Test func saysWhatIsWrongWithAnArchive() throws {
        let bench = try Bench(script: "exit 0")
        let text = bench.root.appendingPathComponent("text.zip")
        try Data("not a zip".utf8).write(to: text)
        #expect(bench.problem(text) == "It is not a zip archive, or it is damaged.")
        let archive = try bench.archive()
        #expect(bench.problem(archive, taken: ["test-plugin"])?.contains("already has a plugin with the id test-plugin") == true)
        try bench.make(script: "exit 0", manifest: ["interpreter": "no-such-interpreter"])
        #expect(bench.problem(try bench.archive()) == "It needs no-such-interpreter, which was not found on this Mac.")
        try FileManager.default.removeItem(at: bench.source.appendingPathComponent("plugin.json"))
        #expect(bench.problem(try bench.archive()) == "There is no plugin.json at the top of the archive or in its only folder.")
        #expect(bench.isTidy)
    }

    @Test func installsAPluginThatIsOnlyDataAndStillChecksWhatIsInIt() throws {
        let bench = try Bench(script: "")
        let data: [String: JSON] = ["program": .null, "interpreter": .null, "provides": [:]]
        try bench.make(manifest: data)
        // One left in the archive has to be signed too, but says nothing of the rest.
        let program = bench.source.appendingPathComponent("program")
        try codesign("--force", "--sign", "-", file: program)
        bench.installer.signer = { _ in PluginDeveloper(name: "Dana", team: "D") }
        bench.installer.isNotarized = { _ in true }
        let package = try bench.installer.examine(try bench.archive())
        #expect(package.developer == nil)
        try bench.installer.install(package)
        #expect(try Plugin(folder: bench.installed).manifest.program == nil)
        try bench.installer.remove("test-plugin")
        #expect(!FileManager.default.fileExists(atPath: bench.installed.path))

        bench.installer.signer = PluginSignature.developer
        try codesign("--remove-signature", file: program)
        #expect(bench.problem(try bench.archive())?.contains("“program”, without a code signature") == true)
        #expect(bench.isTidy)
    }

    // MARK: Signatures

    @Test func takesAnAdHocSignatureWithoutAMark() throws {
        let bench = try Bench()
        try codesign("--force", "--sign", "-", file: bench.source.appendingPathComponent("program"))
        let package = try bench.installer.examine(try bench.archive())
        #expect(package.developer == nil)
        bench.installer.discard(package)
        #expect(bench.isTidy)
    }

    @Test func refusesAnUnsignedProgramWhereverItIs() throws {
        let bench = try Bench()
        let library = bench.source.appendingPathComponent("deep/.hidden")
        try FileManager.default.createDirectory(at: library.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: bench.source.appendingPathComponent("program"), to: library)
        try codesign("--remove-signature", file: library)
        #expect(bench.problem(try bench.archive())?.contains("“.hidden”, without a code signature") == true)
    }

    @Test func refusesAProgramChangedSinceItWasSigned() throws {
        let bench = try Bench()
        let program = bench.source.appendingPathComponent("program")
        try codesign("--force", "--sign", "-", file: program)
        var data = try Data(contentsOf: program)
        let range = try #require(data.range(of: Data("initialize".utf8)))
        data[range.lowerBound] ^= 1
        try data.write(to: program)
        #expect(bench.problem(try bench.archive())?.contains("“program”, that was changed after") == true)
    }

    /// The codes were seen for intact code when the app ran out of file handles, but for the internal error.
    @Test(arguments: [100_024, errSecCSInternalError, errSecCSUnsigned, errSecCSSignatureFailed, errSecCSReqFailed])
    func aCheckWithoutRoomSaysNothingOfTheProgram(_ status: OSStatus) {
        #expect(PluginSignature.problem(status, hadRoom: false) == .unchecked)
        #expect(throws: PluginSignature.Problem.unchecked) { try PluginSignature.isDeveloperID(status, hadRoom: false) }
    }

    @Test func tellsWhatIsWrongWithASignatureFromACheckThatFailed() throws {
        #expect(PluginSignature.problem(errSecSuccess, hadRoom: false) == nil)
        #expect(PluginSignature.problem(errSecCSUnsigned, hadRoom: true) == .unsigned)
        #expect(PluginSignature.problem(errSecCSSignatureFailed, hadRoom: true) == .altered)
        #expect(PluginSignature.problem(100_024, hadRoom: true) == .unchecked)
        for status in [errSecCSSignatureUntrusted, errSecCSRevokedNotarization, OSStatus(CSSMERR_TP_CERT_REVOKED)] {
            #expect(PluginSignature.problem(status, hadRoom: true) == .untrusted)
            #expect(PluginSignature.problem(status, hadRoom: false) == .unchecked)
        }

        #expect(try PluginSignature.isDeveloperID(errSecSuccess, hadRoom: false))
        #expect(try !PluginSignature.isDeveloperID(errSecCSReqFailed, hadRoom: true))
        #expect(throws: PluginSignature.Problem.unchecked) { try PluginSignature.isDeveloperID(100_024, hadRoom: true) }

        #expect(try PluginSignature.isNotarized(status: 0))
        #expect(try !PluginSignature.isNotarized(status: 3))
        // It was not started, or was stopped for taking too long.
        for status in [nil, SIGTERM] {
            #expect(throws: PluginSignature.Problem.unchecked) { try PluginSignature.isNotarized(status: status) }
        }
    }

    @Test func installsNothingThatCouldNotBeChecked() throws {
        let bench = try Bench()
        let archive = try bench.archive()
        func expectUnchecked() {
            let problem = bench.problem(archive)
            #expect(problem?.contains("could not check the signature of a file in it, “program”") == true)
            #expect(problem?.contains("changed") == false)
            #expect(bench.isTidy)
        }
        bench.installer.signer = { _ in throw PluginSignature.Problem.unchecked }
        expectUnchecked()
        // Not a plugin without the badge: it is Dana's, and would stay without.
        bench.installer.signer = { _ in PluginDeveloper(name: "Dana", team: "D") }
        bench.installer.isNotarized = { _ in throw PluginSignature.Problem.unchecked }
        expectUnchecked()
    }

    @Test func refusesAProgramWithASignatureThatIsNotTrusted() throws {
        let bench = try Bench()
        bench.installer.signer = { _ in throw PluginSignature.Problem.untrusted }
        let problem = bench.problem(try bench.archive())
        #expect(problem?.contains("“program”, with a signature that macOS does not trust") == true)
        #expect(bench.isTidy)
    }

    @Test func aFileThatCannotBeReadIsNotTakenForOneThatIsNoProgram() throws {
        let bench = try Bench()
        let program = bench.source.appendingPathComponent("program")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: program.path)
        #expect(throws: PluginSignature.Problem.unchecked) { try PluginSignature.isNative(program) }
    }

    @Test func namesTheDeveloperOnlyWhenAllOfItIsTheirsAndNotarized() throws {
        let dana = PluginDeveloper(name: "Dana", team: "D")
        let bench = try Bench()
        try FileManager.default.copyItem(
            at: bench.source.appendingPathComponent("program"), to: bench.source.appendingPathComponent("library"))
        let archive = try bench.archive()
        func developer(_ archive: URL) throws -> PluginDeveloper? {
            let package = try bench.installer.examine(archive)
            defer { bench.installer.discard(package) }
            return package.developer
        }
        bench.installer.signer = { _ in dana }
        bench.installer.isNotarized = { _ in true }
        #expect(try developer(archive) == dana)
        bench.installer.isNotarized = { $0.lastPathComponent != "library" }
        #expect(try developer(archive) == nil)
        bench.installer.isNotarized = { _ in true }
        bench.installer.signer = { $0.lastPathComponent == "library" ? PluginDeveloper(name: "Eve", team: "E") : dana }
        #expect(try developer(archive) == nil)
        bench.installer.signer = { $0.lastPathComponent == "library" ? nil : dana }
        #expect(try developer(archive) == nil)

        // The library is Dana's, but that says nothing of the script.
        bench.installer.signer = { _ in dana }
        try bench.make(script: "exit 0")
        try FileManager.default.copyItem(
            at: Bundle(for: Bench.self).bundleURL.deletingLastPathComponent().appendingPathComponent("test-plugin"),
            to: bench.source.appendingPathComponent("library"))
        #expect(try developer(try bench.archive()) == nil)
    }

    /// Needs a program that Apple notarized, such as the `gh` of GitHub's own
    /// download. There is none on every Mac, so its path has to be given.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["TTYRANT_NOTARIZED_PROGRAM"] != nil))
    func namesTheDeveloperOfANotarizedProgram() throws {
        let notarized = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["TTYRANT_NOTARIZED_PROGRAM"]))
        let bench = try Bench()
        let program = bench.source.appendingPathComponent("program")
        try FileManager.default.removeItem(at: program)
        try FileManager.default.copyItem(at: notarized, to: program)
        let developer = try #require(try bench.installer.examine(try bench.archive()).developer)
        #expect(!developer.name.isEmpty && !developer.name.contains("Developer ID") && !developer.name.contains("("))
        #expect(developer.team.count == 10)
    }

    @Test func knowsNativeProgramsByTheirContent() throws {
        let bench = try Bench()
        #expect(try PluginSignature.isNative(bench.source.appendingPathComponent("program")))
        #expect(try PluginSignature.isNative(URL(fileURLWithPath: "/usr/bin/true")))
        #expect(try !PluginSignature.isNative(bench.source.appendingPathComponent("plugin.json")))
        let file = bench.source.appendingPathComponent("file")
        for (bytes, isNative) in [
            ([0xca, 0xfe, 0xba, 0xbe, 0, 0, 0, 2], true),
            // A Java class.
            ([0xca, 0xfe, 0xba, 0xbe, 0, 0, 0, 65], false),
            // A library, and an object file.
            ([0xcf, 0xfa, 0xed, 0xfe, 0, 0, 0, 0, 0, 0, 0, 0, 6], true),
            ([0xcf, 0xfa, 0xed, 0xfe, 0, 0, 0, 0, 0, 0, 0, 0, 1], false),
        ] as [([UInt8], Bool)] {
            try Data(bytes + Array(repeating: 0, count: 32 - bytes.count)).write(to: file)
            #expect(try PluginSignature.isNative(file) == isNative)
        }
    }

    // MARK: Installing

    @Test func anUpdateReplacesAllOfTheOldOneAndWarnsOfAnotherDeveloper() throws {
        let dana = PluginDeveloper(name: "Dana", team: "D")
        let bench = try Bench()
        bench.installer.signer = { _ in dana }
        bench.installer.isNotarized = { _ in true }
        try bench.write("old", to: "old-file")
        try bench.installer.install(try bench.installer.examine(try bench.archive()))
        #expect(PluginInstaller.developer(of: bench.installed) == dana)

        try bench.make(manifest: ["version": "2.0.0"])
        // One that says for itself who made it.
        try bench.write(#"{"developer": {"name": "Dana", "team": "D"}}"#, to: PluginInstaller.receiptName)
        let archive = try bench.archive()
        let same = try bench.installer.examine(archive)
        #expect(same.installed == .init(version: "1.0.0", developer: dana))
        #expect(same.formerDeveloper == nil)
        bench.installer.discard(same)

        bench.installer.signer = { _ in nil }
        let other = try bench.installer.examine(archive)
        #expect(other.formerDeveloper == dana)
        try bench.installer.install(other)
        #expect(try Plugin(folder: bench.installed).manifest.version == "2.0.0")
        #expect(PluginInstaller.developer(of: bench.installed) == nil)
        #expect(!FileManager.default.fileExists(atPath: bench.installed.appendingPathComponent("old-file").path))
        #expect(bench.isTidy)
    }

    @Test func theMarkOfADownloadGoesOnlyOnceTheUserAgreed() throws {
        let bench = try Bench(script: "exit 0")
        let archive = try bench.archive()
        let mark = Data("0083;66000000;Safari;".utf8)
        #expect(mark.withUnsafeBytes { setxattr(archive.path, "com.apple.quarantine", $0.baseAddress, $0.count, 0, 0) } == 0)
        func isMarked(_ folder: URL) -> Bool {
            getxattr(folder.appendingPathComponent("program").path, "com.apple.quarantine", nil, 0, 0, 0) > 0
        }
        let package = try bench.installer.examine(archive)
        #expect(isMarked(package.plugin.folder))
        try bench.installer.install(package)
        #expect(!isMarked(bench.installed))
    }

    @Test func removesItsDataAndLogsToo() throws {
        let bench = try Bench(script: "exit 0")
        try bench.installer.install(try bench.installer.examine(try bench.archive()))
        let folders = bench.installer.folders
        for folder in [folders.data("test-plugin"), folders.data("other"), folders.log("test-plugin").deletingLastPathComponent()] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try Data("x".utf8).write(to: folders.log("test-plugin"))
        try bench.installer.remove("test-plugin")
        for gone in [bench.installed, folders.data("test-plugin"), folders.log("test-plugin")] {
            #expect(!FileManager.default.fileExists(atPath: gone.path))
        }
        #expect(FileManager.default.fileExists(atPath: folders.data("other").path))
    }
}
