import Foundation
import PluginKit

/// An account the app is signed in to, which a plugin can ask for by this name.
public enum PluginAccount: String, CaseIterable, Sendable {
    case gitHub = "github"

    public var name: String {
        switch self {
        case .gitHub: "GitHub"
        }
    }
}

/// What a plugin can be to the app, by its name in `provides`.
public enum PluginRole: String, CaseIterable, Sendable {
    case tickets
    case pulls

    /// Whether it takes a running plugin. One that is only data does not.
    var needsProgram: Bool {
        switch self {
        case .tickets, .pulls: true
        }
    }
}

/// What a plugin says of itself in its `plugin.json`, read without starting it.
///
/// Fields this build does not know are ignored, so that a newer plugin works
/// in an older app.
public struct PluginManifest: Equatable, Sendable {
    /// Why a plugin cannot be used, in words for the user.
    public struct Problem: Error, Equatable, CustomStringConvertible {
        public var description: String
        /// What is wrong with the manifest, for the log: only the plugin's
        /// developer can put it right, so the user is not bothered with it.
        public var detail: String?

        init(_ description: String) { self.description = description }

        static func invalid(_ detail: String) -> Problem {
            var problem = Problem("It contains an invalid manifest file.")
            problem.detail = detail
            return problem
        }
    }

    public static let fileName = "plugin.json"

    /// Names its files too, so it is kept to lowercase letters, digits and hyphens.
    public var id: String
    public var name: String
    public var version: String
    /// What it is for, in a sentence or a few.
    public var description: String?
    /// Who made it, as they call themselves: nothing checks it.
    public var maker: String?
    /// A picture in the plugin's folder. Every plugin has to have one: a
    /// stand-in of the app's would say something of what the plugin does.
    public var logo: String
    /// A picture in the plugin's folder to stand for it at the size of text,
    /// where a logo is too small to make out: one shape, drawn in the color of
    /// the text around it. Without one, or with one that cannot be used, the
    /// app shows an icon of its own there.
    public var mark: String?
    /// The version of the plugin API it is written for.
    public var api: Int
    /// The program, or the script when there is an interpreter, in the plugin's folder.
    /// Nil for a plugin that is only data: nothing of it ever runs.
    public var program: String?
    /// The name of the program that runs the script, such as `node`.
    public var interpreter: String?
    /// The capabilities it has, by the role they belong to, such as `tickets`.
    public var provides: [String: Set<String>]
    /// What it wants to hear of as it happens. With any, it gets the context too.
    public var events: Set<PluginEvent.Name>
    /// Those it lists that this version of the app does not have.
    public var unknownEvents: [String]
    /// What its tickets look like, for a plugin that provides them.
    public var ticketPatterns: [TicketPattern]
    /// What the URLs of its pull requests look like, for a plugin that provides them.
    public var pullPatterns: [String]
    /// The commands that publish from a working tree to where its pull
    /// requests are, such as `gh pr create`: each a tool and the words that
    /// follow it at once. Data, as the patterns are, so no plugin has to run for it.
    public var pullCommands: [[String]]
    /// Where the app may open pages for it, and link to.
    public var pages: PluginPages
    /// The app's accounts it needs. Only for the plugins that come with the app.
    public var accounts: [PluginAccount]
    /// Nil when there is nothing to set.
    public var settings: PluginSettings?

    public init(_ data: Data) throws {
        let fields: File
        do {
            fields = try JSONDecoder().decode(File.self, from: data)
        } catch DecodingError.keyNotFound(let key, _) {
            throw key.stringValue == "logo" ? Self.noIcon : .invalid("It has no \"\(key.stringValue)\".")
        } catch DecodingError.typeMismatch(_, let context), DecodingError.valueNotFound(_, let context) {
            let field = context.codingPath.map(\.stringValue).joined(separator: ".")
            throw Problem.invalid("It has the wrong kind of value for \"\(field)\".")
        } catch {
            throw Problem.invalid("TTYrant cannot read it.")
        }
        // First, as the rest may be right for the version it was made for.
        if fields.api > PluginAPI.supported.upperBound { throw Self.needsNewerApp }
        if fields.api < PluginAPI.supported.lowerBound { throw Problem("It was made for an older version of TTYrant.") }
        id = fields.id
        name = fields.name
        version = fields.version
        description = Self.text(fields.description)
        maker = Self.text(fields.maker)
        guard let logo = Self.text(fields.logo) else { throw Self.noIcon }
        self.logo = logo
        mark = Self.text(fields.mark)
        api = fields.api
        program = fields.program
        // Before the rest is looked at, which may be right for a newer version.
        if program == nil { try Self.checkRolesWithoutProgram(fields.provides ?? [:]) }
        interpreter = fields.interpreter
        events = Set((fields.events ?? []).compactMap(PluginEvent.Name.init))
        unknownEvents = (fields.events ?? []).filter { PluginEvent.Name(rawValue: $0) == nil }
        provides = (fields.provides ?? [:]).mapValues { role in
            guard case .array(let names) = role["capabilities"] else { return [] }
            return Set(names.compactMap(\.text))
        }
        accounts = try (fields.accounts ?? []).map {
            guard let account = PluginAccount(rawValue: $0) else {
                throw Problem("It needs an account this version of TTYrant does not have: \($0).")
            }
            return account
        }
        do {
            ticketPatterns = try TicketPattern.read(fields.provides?[PluginRole.tickets.rawValue]?["patterns"])
            pullPatterns = try PullURLs.read(fields.provides?[PluginRole.pulls.rawValue]?["patterns"])
            pullCommands = try Self.commands(fields.provides?[PluginRole.pulls.rawValue]?["commands"])
            pages = try PluginPages.read(fields.pages)
            settings = try fields.settings.map(PluginSettings.init)
            try check()
        } catch let problem as Problem {
            throw Problem.invalid(problem.description)
        }
    }

    /// Why it cannot be used, for one that did not come with the app and asks
    /// for an account. The token can write to all of the user's code, and
    /// nothing limits what a plugin does with it.
    ///
    /// Nor may it add one: the Accounts page does not say yet whose it is.
    public var accountProblem: Problem? {
        if let account = accounts.first {
            return Problem("It asks for your \(account.name) account, which only the plugins that come with TTYrant can use.")
        }
        return settings?.account.map { _ in
            Problem("It adds an account, which only the plugins that come with TTYrant can do.")
        }
    }

    private static let needsNewerApp = Problem("It needs a newer version of TTYrant.")
    private static let noIcon = Problem.invalid("It has no icon, which goes in \"logo\".")

    private struct File: Decodable {
        var id: String
        var name: String
        var version: String
        var description: String?
        var maker: String?
        var logo: String
        var mark: String?
        var api: Int
        var program: String?
        var interpreter: String?
        var provides: [String: JSON]?
        var accounts: [String]?
        var events: [String]?
        var pages: JSON?
        var settings: JSON?
    }

    /// The commands in a manifest: a list of lists of words, the tool first.
    private static func commands(_ json: JSON?) throws -> [[String]] {
        guard let json else { return [] }
        guard case .array(let entries) = json else {
            throw Problem("The \"commands\" of its pull requests are not a list.")
        }
        return try entries.map { entry in
            guard case .array(let words) = entry, !words.isEmpty, words.count <= 8,
                case let texts = words.compactMap(\.text), texts.count == words.count,
                texts.allSatisfy({ !$0.isEmpty && !$0.contains(where: \.isWhitespace) })
            else {
                throw Problem("Each of the \"commands\" of its pull requests is a list of words, such as [\"gh\", \"pr\", \"create\"].")
            }
            return texts
        }
    }

    /// Nil for a field that is there and says nothing.
    private static func text(_ field: String?) -> String? {
        let text = field?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? nil : text
    }

    private static func checkRolesWithoutProgram(_ provides: [String: JSON]) throws {
        for role in PluginRole.allCases where role.needsProgram && provides[role.rawValue] != nil {
            throw Problem.invalid("It names no program, which its \"\(role.rawValue)\" need.")
        }
        // Whether such a role needs a program is for a version that knows it to say.
        guard provides.keys.allSatisfy({ PluginRole(rawValue: $0) != nil }) else { throw needsNewerApp }
    }

    private func check() throws {
        guard !id.isEmpty, id.count <= 64, id.first != "-",
            id.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 })
        else { throw Problem("Its id may have only lowercase letters, digits and hyphens.") }
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Problem("It has no name.") }
        if let program {
            guard !program.isEmpty else { throw Problem("Its program has no name.") }
        } else {
            guard settings?.asksPlugin != true else {
                throw Problem("It names no program, which the status and buttons in its settings need.")
            }
            guard interpreter == nil else { throw Problem("It names an interpreter, but no program.") }
            guard accounts.isEmpty else { throw Problem("It asks for an account, but names no program to use it.") }
            guard events.isEmpty, unknownEvents.isEmpty else {
                throw Problem("It lists events, but names no program to send them to.")
            }
        }
        if let interpreter, interpreter.isEmpty || interpreter.contains("/") {
            throw Problem("Its interpreter has to be a name, such as node, not a path.")
        }
    }

    /// Whether it can be asked for this. A nil capability is what every
    /// plugin with the role must do.
    public func declares(_ capability: String?, for role: String) -> Bool {
        if role == PluginSettings.role { return settings?.asksPlugin ?? false }
        guard let declared = provides[role] else { return false }
        return capability.map(declared.contains) ?? true
    }
}

/// A plugin on disk: its folder and what its manifest says.
public struct Plugin: Equatable, Sendable {
    public var manifest: PluginManifest
    public var folder: URL
    /// Where its program is, when not in its folder: a development build
    /// has the bundled ones beside its own.
    var programFolder: URL?

    public init(folder: URL, programFolder: URL? = nil) throws {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(PluginManifest.fileName)) else {
            throw PluginManifest.Problem("Its folder has no \(PluginManifest.fileName).")
        }
        self.folder = folder
        self.programFolder = programFolder
        manifest = try PluginManifest(data)
        guard picture(manifest.logo) != nil else {
            throw PluginManifest.Problem.invalid("Its icon, \(manifest.logo), is missing, too large or not in its own folder.")
        }
    }

    static let largestLogo = 1 << 20

    /// The logo's file, as it is; nil when there is none that can be used.
    /// Only ever from the plugin's own folder. Not for the main thread.
    public func logo() -> Data? {
        picture(manifest.logo).flatMap { try? Data(contentsOf: $0) }
    }

    /// The mark's file, as `logo()` gives the logo's.
    public func mark() -> Data? {
        manifest.mark.flatMap(picture).flatMap { try? Data(contentsOf: $0) }
    }

    private func picture(_ name: String) -> URL? {
        let file = folder.appendingPathComponent(name).resolvingSymlinksInPath()
        guard file.path.hasPrefix(folder.resolvingSymlinksInPath().path + "/"),
            let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
            values.isRegularFile == true, let size = values.fileSize, size <= Self.largestLogo
        else { return nil }
        return file
    }

    /// The program to start and its arguments.
    func command(interpreters: PluginInterpreters) throws -> [String] {
        guard let name = manifest.program else { throw PluginManifest.Problem("It has no program to start.") }
        let folder = programFolder ?? folder
        let root = folder.resolvingSymlinksInPath().path
        let program = folder.appendingPathComponent(name).resolvingSymlinksInPath().path
        guard program.hasPrefix(root + "/") else { throw PluginManifest.Problem.invalid("Its program is not in its own folder.") }
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: program, isDirectory: &isFolder), !isFolder.boolValue else {
            throw PluginManifest.Problem.invalid("Its program, \(name), is missing.")
        }
        if let wanted = manifest.interpreter {
            guard let interpreter = interpreters.find(wanted) else {
                throw PluginManifest.Problem("It needs \(wanted), which was not found on this Mac.")
            }
            return [interpreter, program]
        }
        guard FileManager.default.isExecutableFile(atPath: program) else {
            throw PluginManifest.Problem.invalid("Its program, \(name), is not marked as executable.")
        }
        return [program]
    }
}

/// Finds the programs that run plugins written as scripts. None is ever installed.
public struct PluginInterpreters: Sendable {
    /// The folders to look in, in order.
    public var places: [String]

    public init(places: [String]) {
        self.places = places
    }

    /// An app started from the Dock has no `PATH` of the user's to look in.
    public static let standard = PluginInterpreters(
        places: ["/opt/homebrew/bin", "/usr/local/bin"]
            + (ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin").split(separator: ":").map(String.init))

    public func find(_ name: String) -> String? {
        places.map { $0 + "/" + name }.first {
            FileManager.default.isExecutableFile(atPath: $0) && (!Self.isStandIn($0) || Self.hasDeveloperTools)
        }
    }

    /// Whether it is one of macOS's stand-ins, such as `/usr/bin/python3`:
    /// without Apple's developer tools those only ask to install them. All
    /// are one file, which `/usr/bin/git` is too.
    static func isStandIn(_ path: String) -> Bool {
        guard path.hasPrefix("/usr/bin/") else { return false }
        var known = stat()
        var asked = stat()
        return stat("/usr/bin/git", &known) == 0 && stat(path, &asked) == 0
            && known.st_ino == asked.st_ino && known.st_dev == asked.st_dev
    }

    private static var hasDeveloperTools: Bool {
        ["/var/db/xcode_select_link", "/Library/Developer/CommandLineTools", "/Applications/Xcode.app"]
            .contains { FileManager.default.fileExists(atPath: $0) }
    }
}
