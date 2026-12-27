import Foundation
import PluginKit
import Testing
@testable import PluginHost

@Suite(.endsWhenStuck) struct PluginManifestTests {
    private func manifest(_ changes: [String: JSON?] = [:]) throws -> PluginManifest {
        var fields: [String: JSON] = [
            "id": "github-issues", "name": "GitHub Issues", "version": "1.0.0", "api": 1, "program": "github-issues",
            "logo": "logo.svg",
            "provides": ["tickets": ["capabilities": ["search"]]],
        ]
        for (key, value) in changes { fields[key] = value }
        return try PluginManifest(JSONEncoder().encode(fields))
    }

    private func problem(_ changes: [String: JSON?]) -> String? {
        do {
            _ = try manifest(changes)
            return nil
        } catch {
            return (error as? PluginManifest.Problem)?.detail ?? "\(error)"
        }
    }

    @Test func readsWhatAPluginDeclares() throws {
        let manifest = try manifest()
        #expect(manifest.id == "github-issues")
        #expect(manifest.interpreter == nil)
        #expect(manifest.declares(nil, for: "tickets"))
        #expect(manifest.declares("search", for: "tickets"))
        #expect(!manifest.declares("comments.add", for: "tickets"))
        #expect(!manifest.declares(nil, for: "database"))
    }

    @Test func saysWhatItIsForAndWhoMadeIt() throws {
        let plain = try manifest()
        #expect(plain.description == nil && plain.maker == nil)
        let full = try manifest(["description": " Finds issues. ", "maker": "Dana"])
        #expect(full.description == "Finds issues.")
        #expect(full.maker == "Dana")
    }

    /// A mark is for looks only: one that cannot be used does not stop the plugin.
    @Test(arguments: ["mark.svg", "gone.svg", "../outside.svg", nil]) func aMarkIsReadWhenThereIsOne(_ name: String?) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("plugin-mark-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        var plugin = try Rig.makePlugin(in: root, script: "")
        let mark = Data("mark".utf8)
        try mark.write(to: plugin.folder.appendingPathComponent("mark.svg"))
        try mark.write(to: plugin.folder.deletingLastPathComponent().appendingPathComponent("outside.svg"))
        plugin.manifest.mark = name
        #expect(plugin.mark() == (name == "mark.svg" ? mark : nil))
        #expect(plugin.logo() != nil)
    }

    @Test func readsALogoOnlyFromThePluginsFolder() throws {
        // Its folder goes with it.
        let rig = try Rig()
        defer { withExtendedLifetime(rig) {} }
        var plugin = rig.connection.plugin
        let folder = plugin.folder
        #expect(plugin.logo() != nil)
        let logo = Data("logo".utf8)
        try logo.write(to: folder.appendingPathComponent("logo.png"))
        plugin.manifest.logo = "logo.png"
        #expect(plugin.logo() == logo)

        let outside = folder.deletingLastPathComponent().appendingPathComponent("outside-\(UUID().uuidString).png")
        try logo.write(to: outside)
        defer { try? FileManager.default.removeItem(at: outside) }
        try FileManager.default.createSymbolicLink(
            at: folder.appendingPathComponent("link.png"), withDestinationURL: outside)
        try Data(count: Plugin.largestLogo + 1).write(to: folder.appendingPathComponent("huge.png"))
        for name in ["../\(outside.lastPathComponent)", "link.png", "huge.png", "missing.png", "."] {
            plugin.manifest.logo = name
            #expect(plugin.logo() == nil, "\(name)")
        }
    }

    @Test func ignoresWhatItDoesNotKnow() throws {
        let manifest = try manifest([
            "homepage": "https://example.com",
            "provides": ["tickets": ["capabilities": ["search", "teleport", 4], "patterns": []], "weather": "sunny"],
        ])
        #expect(manifest.provides == ["tickets": ["search", "teleport"], "weather": []])
    }

    @Test func saysWhatIsWrong() {
        #expect(problem(["version": nil]) == "It has no \"version\".")
        #expect(problem(["program": ""]) == "Its program has no name.")
        #expect(problem(["api": "1"]) == "It has the wrong kind of value for \"api\".")
        for logo: JSON? in [nil, "", " "] {
            #expect(problem(["logo": logo]) == "It has no icon, which goes in \"logo\".")
        }
        #expect("\(PluginManifest.Problem.invalid("x"))" == "It contains an invalid manifest file.")
        #expect(throws: PluginManifest.Problem.invalid("TTYrant cannot read it.")) { try PluginManifest(Data("{oops".utf8)) }
        #expect(problem(["api": 2]) == "It needs a newer version of TTYrant.")
        #expect(problem(["api": 0]) == "It was made for an older version of TTYrant.")
        #expect(problem(["interpreter": "/usr/bin/env"]) != nil)
        for id: JSON in ["", "../evil", "GitHub", "a b", "-a", "é"] { #expect(problem(["id": id]) != nil) }
    }

    @Test func needsNoProgramWhenItIsOnlyData() throws {
        let plain = try manifest(["program": nil, "provides": nil])
        #expect(plain.program == nil)
        #expect(try manifest(["program": nil, "provides": [:]]).program == nil)
        let field: JSON = ["id": "size", "label": "Size", "type": "text"]
        #expect(try manifest(["program": nil, "provides": nil, "settings": ["fields": [field]]]).settings?.fields.count == 1)
    }

    @Test func needsAProgramForWhatOnlyARunningPluginCanDo() {
        #expect(problem(["program": nil]) == "It names no program, which its \"tickets\" need.")
        // Whatever else it has that is not known.
        #expect(
            problem(["program": nil, "provides": ["tickets": [:], "weather": [:]]])
                == "It names no program, which its \"tickets\" need.")
        for type: JSON in ["status", "button"] {
            let item: JSON = ["id": "account", "label": "Account", "type": type]
            #expect(
                problem(["program": nil, "provides": nil, "settings": ["fields": [item]]])
                    == "It names no program, which the status and buttons in its settings need.")
        }
        #expect(
            problem(["program": nil, "provides": nil, "interpreter": "node"]) == "It names an interpreter, but no program.")
        #expect(
            problem(["program": nil, "provides": nil, "accounts": ["github"]])
                == "It asks for an account, but names no program to use it.")
    }

    @Test func aRoleThatIsNotKnownNeedsANewerAppOnlyWithoutAProgram() throws {
        #expect(try manifest(["provides": ["weather": [:]]]).declares(nil, for: "weather"))
        // Also when the rest makes no sense to this version.
        for settings: JSON? in [nil, "later"] {
            #expect(throws: PluginManifest.Problem("It needs a newer version of TTYrant.")) {
                try manifest(["program": nil, "provides": ["weather": [:]], "settings": settings])
            }
        }
    }

    @Test func readsWhatPullRequestsLookLike() throws {
        #expect(try manifest().pullPatterns == [])
        let match = "https://example\\.com/pull/[0-9]+"
        #expect(try manifest(["provides": ["pulls": ["patterns": [["match": .string(match)]]]]]).pullPatterns == [match])
        #expect(problem(["provides": ["pulls": ["patterns": "x"]]]) != nil)
        #expect(problem(["provides": ["pulls": ["patterns": [["match": "("]]]]]) != nil)
        #expect(problem(["provides": ["pulls": ["patterns": [[:]]]]]) != nil)
        #expect(problem(["program": nil, "provides": ["pulls": [:]]]) == "It names no program, which its \"pulls\" need.")
        let urls = PullURLs([match, "https://other\\.example/[a-z]+", "("])
        #expect(
            urls.find(in: "see https://other.example/x, https://example.com/pull/12/files and https://example.com/pull/12")
                == ["https://other.example/x", "https://example.com/pull/12"])
        #expect(urls.find(in: "https://example.com/issues/12").isEmpty)
        // Too slow to wait for: it finds nothing, and holds nothing up.
        #expect(PullURLs(["(a+)+$"]).find(in: String(repeating: "a", count: 40) + "b").isEmpty)
    }

    private func patterns(_ patterns: JSON) -> [String: JSON?] {
        ["provides": ["tickets": ["capabilities": [], "patterns": patterns]]]
    }

    @Test func readsWhatTicketsLookLike() throws {
        #expect(try manifest().ticketPatterns == [])
        let manifest = try manifest(patterns([
            ["label": "Keys", "match": "{project}-[0-9]+", "in": ["prompt", "dream"]],
            ["label": "Dreams", "match": "z+", "in": ["dream"]],
        ]))
        #expect(manifest.ticketPatterns == [.init(label: "Keys", expression: "{project}-[0-9]+", places: [.prompt])])
    }

    @Test func saysWhatIsWrongWithATicketPattern() {
        #expect(problem(patterns("x")) == "The \"patterns\" of its tickets are not a list.")
        #expect(problem(patterns([["match": "x", "in": ["prompt"]]])) == "One of its ticket patterns has no label.")
        #expect(problem(patterns([["label": "Keys", "in": ["prompt"]]])) == "Its ticket pattern \"Keys\" has no \"match\".")
        #expect(
            problem(patterns([["label": "Keys", "match": "x"]]))
                == "Its ticket pattern \"Keys\" does not say where to look.")
        #expect(
            problem(patterns([["label": "Keys", "match": "(", "in": ["prompt"]]]))
                == "Its ticket pattern \"Keys\" is not a valid regular expression.")
    }

    @Test func theProgramHasToBeInThePluginsFolder() throws {
        for program: JSON in ["../../../../../../bin/sh", "missing", "."] {
            let rig = try Rig(script: "", manifest: ["program": program])
            #expect(throws: PluginManifest.Problem.self) {
                try rig.connection.plugin.command(interpreters: .standard)
            }
        }
        let rig = try Rig(script: "")
        #expect(throws: Never.self) { try rig.connection.plugin.command(interpreters: .standard) }
        let link = rig.connection.plugin.folder.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "/bin/sh")
        var plugin = rig.connection.plugin
        plugin.manifest.program = "link"
        #expect(throws: PluginManifest.Problem.self) { try plugin.command(interpreters: .standard) }
    }

    @Test func findsInterpreters() {
        #expect(PluginInterpreters(places: ["/nowhere", "/bin"]).find("sh") == "/bin/sh")
        #expect(PluginInterpreters(places: ["/bin"]).find("no-such-program") == nil)
        #expect(!PluginInterpreters.isStandIn("/bin/sh"))
        #expect(!PluginInterpreters.isStandIn("/usr/bin/true"))
        #expect(PluginInterpreters.isStandIn("/usr/bin/python3"))
    }
}

@Suite(.endsWhenStuck) struct LineSplitterTests {
    @Test func cutsLinesHoweverTheyArrive() throws {
        var splitter = LineSplitter(limit: 10)
        #expect(try splitter.add(Data("on".utf8)) == [])
        #expect(try splitter.add(Data("e\ntwo\n\nthr".utf8)) == [Data("one".utf8), Data("two".utf8), Data()])
        #expect(try splitter.add(Data("ee\n".utf8)) == [Data("three".utf8)])
    }

    @Test func refusesALineThatIsTooLong() throws {
        var splitter = LineSplitter(limit: 4)
        #expect(try splitter.add(Data("four".utf8)) == [])
        #expect(throws: LineSplitter.TooLong.self) { try splitter.add(Data("5".utf8)) }
        var other = LineSplitter(limit: 4)
        #expect(throws: LineSplitter.TooLong.self) { try other.add(Data("12345\n".utf8)) }
    }
}
