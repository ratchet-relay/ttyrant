import Foundation
import PluginKit
import Security
import Testing
@testable import github
@testable import jira
@testable import PluginHost

private final class Here {}

@Suite(.endsWhenStuck) struct BundledPluginTests {
    /// The program built for the app, with the manifest it ships with.
    @Test(arguments: BundledPlugins.ids) func answersTheGreetingAsItsManifestSays(_ id: String) async throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let built = Bundle(for: Here.self).bundleURL.deletingLastPathComponent()
        let plugin = try Plugin(folder: root.appendingPathComponent("Plugins/\(id)"), programFolder: built)
        let data = FileManager.default.temporaryDirectory.appendingPathComponent("bundled-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: data) }

        let connection = PluginConnection(plugin, dataFolder: data, appVersion: "0.0.0")
        defer { connection.stop() }
        let role = try #require(plugin.manifest.provides.keys.first)
        let unheard = PluginMethod(role: role, name: "no-such-method")
        #expect(
            await failure { try await connection.call(unheard) }
                == .refused(code: PluginMessage.methodNotFoundCode, message: "There is no method \(role)/no-such-method."))

        // The build of the app looks for this one, to put the app's version in its place.
        #expect(plugin.manifest.version == "0.0.0")
    }

    /// As in search and in links, from the manifest alone.
    @Test func gitHubsManifestFindsItsPullRequests() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Plugins/github")
        let manifest = try Plugin(folder: folder, programFolder: Bundle(for: Here.self).bundleURL.deletingLastPathComponent()).manifest
        let urls = PullURLs(manifest.pullPatterns)
        #expect(urls.find(in: "https://github.com/a/b.js/pull/12/files?w=1") == ["https://github.com/a/b.js/pull/12"])
        #expect(urls.find(in: "https://github.com/a/b/issues/12 https://example.com/a/b/pull/12").isEmpty)
        #expect(manifest.declares(nil, for: PullSource.role))
    }

    /// Its version is the app's, so the program has none of its own.
    @Test(arguments: BundledPlugins.ids) func answersWithTheVersionOfTheApp(_ id: String) throws {
        let program = Bundle(for: Here.self).bundleURL.deletingLastPathComponent().appendingPathComponent(id)
        let greeting = #"{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"api":1,"app":"4.5.6","dataFolder":"/tmp"}}"#
        let input = Pipe(), output = Pipe(), process = Process()
        process.executableURL = program
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        try input.fileHandleForWriting.write(contentsOf: Data((greeting + "\n").utf8))
        try input.fileHandleForWriting.close()
        let line = try #require(try output.fileHandleForReading.readToEnd())
        let answer = try #require(PluginMessage(line: line.prefix { $0 != UInt8(ascii: "\n") }))
        #expect(try answer.result?.decoded(as: PluginIntroduction.self) == .init(api: 1, id: id, version: "4.5.6"))
    }

    /// Seen for an intact app that ran out of file handles, but for the internal error.
    @Test(arguments: [100_024, errSecCSInternalError, errSecCSBadBundleFormat, errSecCSBadResource, errSecCSResourceDirectoryFailed, errSecCSInfoPlistFailed])
    func aCheckThatCouldNotBeDoneIsNotTakenForAChange(_ status: OSStatus) {
        guard case .unknown(let reason) = BundledPlugins.objection(to: status, hadRoom: false) else {
            Issue.record("It was judged.")
            return
        }
        #expect(!reason.contains("changed"))
    }

    @Test func onlyABadSignatureIsAChange() {
        #expect(BundledPlugins.objection(to: errSecSuccess, hadRoom: false) == nil)
        for status in [errSecCSBadResource, errSecCSUnsigned, errSecCSSignatureFailed, errSecCSBadBundleFormat] {
            guard case .unfit = BundledPlugins.objection(to: status, hadRoom: true) else {
                Issue.record("\(status) was let off.")
                continue
            }
        }
        // Too many open files, and no permission to read one.
        for status: OSStatus in [100_024, 100_013] {
            guard case .unknown = BundledPlugins.objection(to: status, hadRoom: true) else {
                Issue.record("\(status) was judged.")
                continue
            }
        }
    }

    /// More at once than Swift has threads: asked on those, they never end.
    @Test func manySignatureChecksAtOnceAllEnd() async throws {
        // An app with files beside its program: a lone program is checked without other threads.
        let app = FileManager.default.temporaryDirectory.appendingPathComponent("checked-\(UUID().uuidString).app")
        defer { try? FileManager.default.removeItem(at: app) }
        for folder in ["MacOS", "Resources"] {
            try FileManager.default.createDirectory(
                at: app.appendingPathComponent("Contents/\(folder)"), withIntermediateDirectories: true)
        }
        try FileManager.default.copyItem(
            at: URL(fileURLWithPath: "/usr/bin/true"), to: app.appendingPathComponent("Contents/MacOS/T"))
        try Data("a".utf8).write(to: app.appendingPathComponent("Contents/Resources/a.txt"))
        let info = ["CFBundleExecutable": "T", "CFBundleIdentifier": "com.example.t", "CFBundlePackageType": "APPL"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))
        #expect(try Tool.run("/usr/bin/codesign", ["--force", "--sign", "-", app.path], timeLimit: 15).status == 0)

        let problems = await withTaskGroup(of: PluginObjection?.self) { group in
            for _ in 0..<ProcessInfo.processInfo.activeProcessorCount * 4 {
                group.addTask {
                    var problem: PluginObjection?
                    for _ in 0..<50 where problem == nil {
                        problem = await BundledPlugins.ask { BundledPlugins.problem(in: app) }
                    }
                    return problem
                }
            }
            return await group.reduce(into: [PluginObjection]()) { if let problem = $1 { $0.append(problem) } }
        }
        #expect(problems.isEmpty)
    }

    /// The manifest shows the user a default, and the plugin goes by its own when it is given none.
    @Test func theDefaultsOfTheSettingsAreThoseOfThePlugins() throws {
        func defaults(_ id: String, but rest: Set<String> = []) throws -> JSON {
            let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().appendingPathComponent("Plugins/\(id)")
            let form = try #require(try Plugin(folder: folder).manifest.settings)
            #expect(form.fields.filter { $0.kind == .number }.allSatisfy { !$0.unit.isEmpty || $0.id == "hourlyLimit" })
            // All but those in `rest` only set the pace: they have nothing to do with who is signed in or what is found.
            #expect(form.paceFields == Set(form.groups.flatMap(\.items).map(\.id)).subtracting(rest) && !form.paceFields.isEmpty)
            return .object(form.handed([:]))
        }
        let gitHub = try defaults("github", but: ["cliFallback"]), jira = try defaults("jira")
        #expect(gitHub["cliFallback"] == true && GitHubSettings(gitHub).fallsBackToCLI)
        #expect(gitHub["runningSeconds"] == 30 && gitHub["ticketMinutes"] == 5 && gitHub["automatic"] == true)
        #expect(GitHubSettings(gitHub) == GitHubSettings([:]))
        #expect(jira["ticketMinutes"] == 5)
        #expect(Jira.pace(jira) == Jira.pace([:]) && Jira.limit(jira) == nil)
    }
}
