import AppKit
import SwiftUI
import TTYrantKit

/// What a script's editor completes from. Each is asked for when it is needed.
@MainActor
struct BashContext {
    /// What `{$` can be followed by, in a macro's script.
    var arguments: () -> [MacroArgument] = { [] }
    /// The programs and variables of the user's shell. Without it, only what
    /// the script and bash have is offered.
    var shellNames: () -> ShellNames? = { nil }
    /// Where `~` is.
    var home: () -> String = { NSHomeDirectory() }
}

extension LanguageKey where Context == BashContext {
    static var bash: LanguageKey { .init("bash") }
}

extension EditorLanguage {
    /// Bash: it completes commands, variables, a macro's arguments and paths.
    /// Tab asks for them and writes the only one, and Return is always a new line.
    static func bash(_ context: BashContext) -> EditorLanguage {
        EditorLanguage(
            id: LanguageKey.bash.id, syntax: .byText(BashSyntax()), completer: BashCompleter(context),
            checker: BashChecker(context), blocks: bashBlocks, tabAsks: true, fillsInOnlyOne: true)
    }

    /// Bash's words, which count where a command goes: there they are
    /// keywords. `{` and `}` are brackets. The patterns of a `case` are not
    /// here.
    private static var bashBlocks: CodeBlocks {
        CodeBlocks(
            words: ["then", "do", "in"].map { .init(text: $0, opens: true) }
                + [.init(text: "else", opens: true, closes: true)]
                + ["fi", "done", "esac", "elif"].map { .init(text: $0, closes: true) },
            // As `BashText.ends` has it: `done=1` and `fi.sh` are words of their own.
            ends: " \t;&|<>()")
    }
}

/// A script in an editor, for whoever has the editor: it gives the editor
/// bash, and holds what bash completes from. Where bash is not registered,
/// the script is plain text.
@MainActor
final class BashEditing {
    let editor: CodeTextView
    /// Where `~` is; tests have their own.
    var home = NSHomeDirectory()
    /// What `{$` can be followed by.
    var arguments: [MacroArgument] = []
    /// The programs and variables of the user's shell. Without it, only what
    /// the script and bash have is offered.
    var shellNames: ShellNames?
    /// What reads the folders that paths are completed from.
    var folder: FolderListing? { (editor.language?.completer as? BashCompleter)?.folder }

    init(_ editor: CodeTextView = CodeTextView(), languages: EditorLanguages = .standard) {
        self.editor = editor
        editor.language = languages.language(.bash, BashContext(
            arguments: { [weak self] in self?.arguments ?? [] }, shellNames: { [weak self] in self?.shellNames },
            home: { [weak self] in self?.home ?? NSHomeDirectory() }))
    }
}

@MainActor
extension CodeEditor.Language {
    /// A bash script, which completes the macro's arguments after `{$`.
    static func bash(arguments: [MacroArgument] = [], languages: EditorLanguages = .standard) -> Self {
        .init(
            make: { view in
                let bash = BashEditing(view, languages: languages)
                bash.shellNames = .standard
                return bash
            },
            update: { ($0 as? BashEditing)?.arguments = arguments })
    }
}

/// Marks what the bash that will run the script does not take. Where that one
/// is not known, nothing is: another version takes other scripts.
@MainActor
final class BashChecker: CodeChecker {
    private let context: BashContext

    init(_ context: BashContext) { self.context = context }

    func check(_ text: String) async -> [CodeFinding]? {
        guard let bash = await bash(for: text) else { return nil }
        let found = await withCheckedContinuation { said in
            DispatchQueue.global(qos: .userInitiated).async { said.resume(returning: BashCheck.problems(in: text, bash: bash)) }
        }
        return found?.map { CodeFinding(range: $0.range, message: $0.message, severity: $0.isWarning ? .warning : .error) }
    }

    /// The bash that runs a script, where it is one to trust. A script can
    /// name any file, and may be someone else's: looking at it is not to run that.
    private func bash(for script: String) async -> String? {
        switch BashCheck.interpreter(of: script) {
        case nil: return nil
        case .at("/bin/bash"): return "/bin/bash"
        case .at(let path): return await context.shellNames()?.places(of: "bash").first { $0 == path }
        case .inPath: return await context.shellNames()?.places(of: "bash").first
        }
    }
}

@MainActor
final class BashCompleter: CodeCompleter {
    private let context: BashContext
    let folder = FolderListing()

    init(_ context: BashContext) { self.context = context }

    // Asking the shell takes a while: it starts before anything is typed.
    func prepare() { context.shellNames()?.refresh() }

    /// Where the word starts that a list was asked for. The list stays asked
    /// for while that word is written, and not for the next one.
    private var askedAt: Int?

    func complete(_ request: CodeRequest, later: @escaping @MainActor (CodeAnswer) -> Void) -> CodeAnswer {
        if let name = BashName.at(request.cursor, in: request.text) {
            askedAt = nil
            let answer = answer(for: name, isAsked: request.asks)
            // The list is there before the shell has answered, and gets what it says.
            context.shellNames()?.refresh(for: self) { [weak self] in
                guard let self else { return }
                later(self.answer(for: name, isAsked: false))
            }
            return answer
        }
        guard !MacroPlaceholder.isBeingWritten(at: request.cursor, of: request.text),
            let path = BashPath.at(request.cursor, in: request.text, home: context.home())
        else {
            askedAt = nil
            return .notHere
        }
        let isAsked = request.asks || (request.isAsked && request.isListOpen && askedAt == path.range.location)
        askedAt = isAsked ? path.range.location : nil
        guard isAsked || !path.isPlainWord else { return .notHere }
        // The folder just read answers at once, as with each key typed.
        let first = First()
        folder.read(path.directory) { [weak self] entries in
            guard let self else { return }
            let answer = self.answer(for: path, among: entries, in: request, isAsked: isAsked)
            if first.isGiven { later(answer) } else { first.answer = answer }
        }
        first.isGiven = true
        return first.answer ?? .pending
    }

    /// What reading a folder came to, when that was before `complete` returned.
    private final class First {
        var answer: CodeAnswer?
        var isGiven = false
    }

    /// A name written out already is listed too, which says that there is one.
    private func answer(for name: BashName, isAsked: Bool) -> CodeAnswer {
        let shell = context.shellNames()
        let found = name.items(programs: shell?.programs ?? [], exported: shell?.exported ?? [], arguments: context.arguments())
        let items = found.prefix(CodeCompletions.limit).map(CodeCompletions.Item.init)
        // Asked for with nothing to add, Tab is a tab.
        guard let first = items.first else { return isAsked ? .notHere : .nothing }
        if isAsked, items.count == 1, first.text == name.typed { return .notHere }
        return .found(CodeCompletions(range: name.range, typed: name.typed, items: items, matchesCase: true))
    }

    private func answer(
        for path: BashPath, among entries: [FolderListing.Entry], in request: CodeRequest, isAsked: Bool
    ) -> CodeAnswer {
        let text = request.text as NSString
        let next = request.cursor < text.length ? text.substring(with: NSRange(location: request.cursor, length: 1)).first : nil
        let items = entries.lazy.filter { entry in
            entry.name.range(of: path.typed, options: [.anchored, .caseInsensitive]) != nil || path.typed.isEmpty
        }.filter { entry in
            (entry.isFolder || !path.takesOnlyFolders) && (!entry.name.hasPrefix(".") || path.typed.hasPrefix("."))
        }.compactMap { entry in
            path.written(entry.name, isFolder: entry.isFolder, before: next).map {
                // After a folder, the list goes on with what is in it.
                CodeCompletions.Item(
                    title: entry.name + (entry.isFolder ? "/" : ""), text: $0,
                    caretPast: !entry.isFolder && path.isClosed(before: next) ? 1 : 0,
                    icon: entry.isFolder ? CodeIcon(icon: .folderSolid, tint: .token(.keyword)) : CodeIcon(icon: .document, tint: .faint),
                    continues: true)
            }
        }.prefix(CodeCompletions.limit)
        let written = text.substring(with: path.range)
        // A word that is no path: Tab is a tab.
        guard let first = items.first else { return request.asks && path.isPlainWord ? .notHere : .nothing }
        // One written out already has nothing to add.
        if items.count == 1, first.text == written, !isAsked { return .nothing }
        return .found(CodeCompletions(range: path.range, typed: written, items: Array(items), matchesCase: true))
    }
}

extension CodeCompletions.Item {
    init(_ item: BashName.Item) {
        self.init(title: item.name, detail: item.detail, text: item.written, caretPast: item.passes)
        switch item.kind {
        case .function: icon = CodeIcon(icon: .function, tint: .color(.systemMint))
        case .builtin: color = .keyword
        case .program: icon = CodeIcon(icon: .terminalFilled, tint: .faint)
        case .variable: icon = CodeIcon(icon: .circle, tint: .token(.number))
        case .argument: icon = CodeIcon(icon: .braces, tint: .token(.parameter))
        }
    }
}

/// Reads folders off the main thread: one on a network can take long.
@MainActor
final class FolderListing {
    struct Entry: Equatable, Sendable {
        var name: String
        var isFolder: Bool
    }

    private var last: (path: String, entries: [Entry], at: ContinuousClock.Instant)?
    /// The folder being read, and what is to have it: only the last to ask.
    private var reading: [String: (@MainActor ([Entry]) -> Void)] = [:]
    /// False once everyone who asked has been answered.
    var isReading: Bool { !reading.isEmpty }

    /// Answers at once for the folder just read, as with each key typed. One
    /// that cannot be read is empty.
    func read(_ path: String, then: @escaping @MainActor ([Entry]) -> Void) {
        if let last, last.path == path, last.at.duration(to: .now) < .seconds(5) { return then(last.entries) }
        let isReading = reading[path] != nil
        reading[path] = then
        guard !isReading else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let entries = Self.entries(in: path)
            DispatchQueue.main.async {
                guard let self else { return }
                self.last = (path, entries, .now)
                self.reading.removeValue(forKey: path)?(entries)
            }
        }
    }

    nonisolated static func entries(in path: String) -> [Entry] {
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        let found = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])) ?? []
        return found.map { url in
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            var isFolder = values?.isDirectory ?? false
            if values?.isSymbolicLink == true {
                isFolder = (try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            }
            return Entry(name: url.lastPathComponent, isFolder: isFolder)
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}
