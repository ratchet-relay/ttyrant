import AppKit
import Testing
import TTYrantKit
@testable import TTYrantUI

@MainActor
@Suite struct AppLinksTests {
    /// What the app was asked to do, in order.
    private final class Log {
        var lines: [String] = []
        var answer = AppLinks.Answer.cancel
        var isAsking = false
        var isActive = true
        var whileAsking: () -> Void = {}
    }

    private let log = Log()
    private let links: AppLinks
    private let folder = FileManager.default.temporaryDirectory.path

    init() {
        let log = log
        links = AppLinks(AppLinks.Actions(
            showSession: { log.lines.append("session \($0)") },
            showSettings: { log.lines.append("settings \($0 ?? "-")"); return $0 != "nothing" },
            showPullRequest: { log.lines.append("pr \($0)") },
            showTicket: { log.lines.append("ticket \($0)") },
            newTab: { log.lines.append("tab \($0) \($1 ?? "-") \($2)") },
            askToOpen: { log.lines.append("open? \($0)"); log.whileAsking(); return log.answer != .cancel },
            askToRun: { log.lines.append("run? \($0) in \($1)"); log.whileAsking(); return log.answer },
            refuse: { _ in log.lines.append("refused") },
            isAsking: { log.isAsking }, isActive: { log.isActive }, activate: {}))
    }

    private func open(_ texts: String...) async throws {
        links.open(texts.compactMap(URL.init(string:)))
        await waitUntil { !links.isBusy }
        #expect(!links.isBusy)
    }

    @Test func nothingStartsBeforeTheUserSaysSo() async throws {
        links.start()
        try await open("ttyrant://command?c=ls&d=\(folder)")
        try await open("ttyrant://open?path=\(folder)")
        let path = folder.hasSuffix("/") ? String(folder.dropLast()) : folder
        #expect(log.lines == ["run? ls in \(path)", "open? \(path)"])
        log.lines = []
        log.answer = .type
        try await open("ttyrant://command?c=ls&d=\(folder)")
        log.answer = .run
        try await open("ttyrant://command?c=ls&d=\(folder)")
        try await open("ttyrant://open?path=\(folder)")
        #expect(log.lines.filter { $0.hasPrefix("tab") } == ["tab \(path) ls false", "tab \(path) ls true", "tab \(path) - false"])
    }

    @Test func aBadLinkIsRefusedWithoutAsking() async throws {
        links.start()
        log.answer = .run
        for link in ["ttyrant://nothing", "ttyrant://command?c=ls%0Arm", "ttyrant://command?c=ls&d=/no/such/folder",
            "ttyrant://open?path=/net/server/share", "ttyrant://open?path=/no/such/folder"]
        {
            log.lines = []
            try await open(link)
            #expect(log.lines == ["refused"], "\(link)")
        }
    }

    @Test func whatIsNotThereIsRefused() async throws {
        links.start()
        try await open("ttyrant://settings/nothing")
        try await open("ttyrant://settings/git")
        try await open("ttyrant://session/6f9619ff-8b86-d011-b42d-00c04fc964ff")
        #expect(log.lines == [
            "settings nothing", "refused", "settings git", "session 6f9619ff-8b86-d011-b42d-00c04fc964ff",
        ])
    }

    @Test func aFolderThatGoesWhileAskingIsNotEntered() async throws {
        links.start()
        let gone = folder + "/ttyrant-link-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: gone, withIntermediateDirectories: true)
        log.answer = .run
        log.whileAsking = { try? FileManager.default.removeItem(atPath: gone) }
        try await open("ttyrant://command?c=ls&d=\(gone)")
        #expect(log.lines.count == 2 && log.lines.last == "refused")
    }

    @Test func ofSeveralLinksOnlyTheFirstOpens() async throws {
        links.start()
        let links = links
        // One that comes while the dialog of another is open.
        log.whileAsking = { links.open([URL(string: "ttyrant://settings/git")!]) }
        try await open("ttyrant://command?c=one", "ttyrant://command?c=two", "ttyrant://settings")
        try await Task.sleep(for: .milliseconds(100))
        #expect(log.lines == ["run? one in \(NSHomeDirectory())"])
        // Under a dialog of the app's own.
        log.lines = []
        log.isAsking = true
        try await open("ttyrant://settings/git")
        #expect(log.lines.isEmpty)
    }

    @Test func aLinkThatStartsTheAppWaitsForItsWindows() async throws {
        try await open("ttyrant://settings/git")
        try await open("ttyrant://settings/agents")
        #expect(log.lines.isEmpty)
        links.start()
        await waitUntil { !links.isBusy }
        #expect(log.lines == ["settings git"])
    }

    @Test func aTicketLinkOpensAlsoWhenItStartsTheApp() async throws {
        try await open("ttyrant://ticket?key=o/r%2349")
        #expect(log.lines.isEmpty)
        links.start()
        await waitUntil { !links.isBusy }
        try await open("ttyrant://ticket?key=PROJ-123", "ttyrant://ticket?key=PROJ-124")
        #expect(log.lines == ["ticket o/r#49", "ticket PROJ-123"])
    }

    @Test func aLinkOpensEvenWhenTheAppStaysBehind() async throws {
        links.start()
        log.isActive = false
        try await open("ttyrant://settings/git")
        #expect(log.lines == ["settings git"])
    }

    private func key(_ characters: String, _ code: UInt16, in window: NSWindow) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
    }

    @Test func returnAndEscapeCancel() throws {
        let alert = LinkDialog.alert("Run?", detail: "", text: "ls", note: "In /tmp", buttons: ["Type It in a New Tab", "Run"])
        #expect(alert.buttons.map(\.title) == ["Cancel", "Type It in a New Tab", "Run"])
        #expect(alert.buttons.map(\.keyEquivalent) == ["\r", "", ""])
        @MainActor final class Clicks: NSObject {
            var titles: [String] = []
            @objc func clicked(_ sender: NSButton) { titles.append(sender.title) }
        }
        let clicks = Clicks()
        for button in alert.buttons {
            button.target = clicks
            button.action = #selector(Clicks.clicked)
        }
        #expect(alert.window.performKeyEquivalent(with: try key("\u{1b}", 53, in: alert.window)))
        #expect(alert.window.performKeyEquivalent(with: try key("\r", 36, in: alert.window)))
        #expect(clicks.titles == ["Cancel", "Cancel"])
    }

    @Test func aLongCommandScrollsAndIsAllThere() throws {
        let long = (0..<400).map { "word\($0)" }.joined(separator: " ")
        let view = LinkTextView(text: long, note: "In /tmp", cancel: NSButton())
        let text = try #require(view.scroll.documentView as? NSTextView)
        #expect(text.string == long)
        #expect(view.scroll.frame.height == LinkTextView.maxHeight)
        #expect(text.frame.height > LinkTextView.maxHeight)
        #expect(text.frame.width <= view.scroll.contentSize.width)
        let short = LinkTextView(text: "ls", note: nil, cancel: NSButton())
        #expect(short.frame.height < 50)
    }

    @Test(arguments: [false, true])
    func aCommandIsOnlyTypedUnlessItIsToRun(runs: Bool) async throws {
        let made = FileManager.default.temporaryDirectory.appendingPathComponent("ttyrant-typed-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: made) }
        let pane = TerminalPane(
            id: PaneID(), directory: folder, appearance: Appearance(), startupCommand: "touch \(made)", runsStartupCommand: runs)
        defer { pane.terminate() }
        func isMade() -> Bool { FileManager.default.fileExists(atPath: made) }
        func isTyped() -> Bool {
            pane.engine.lineReader()().contains { $0.text.contains(made.suffix(12)) }
        }
        await waitUntil { runs ? isMade() : isTyped() }
        if !runs {
            #expect(isTyped())
            try await Task.sleep(for: .milliseconds(500))
        }
        #expect(isMade() == runs)
    }

    @Test func settingsPagesAreFoundByTheirId() {
        #expect(SettingsSection.named("plugins") == .plugins)
        #expect(SettingsSection.named("keybindings") == .keybindings)
        #expect(SettingsSection.named("nothing") == nil)
    }
}
