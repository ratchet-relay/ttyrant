import AppKit
import SwiftTermEngine
import TerminalEngine

/// One terminal: an engine drawing the screen and the shell behind it.
@MainActor
final class TerminalPane: NSObject, TerminalEngineDelegate {
    let engine: any TerminalEngine
    private var process: PTYProcess?
    private var reportedDirectory: String?

    private(set) var title = "Shell"
    var onTitleChange: (() -> Void)?
    var onExit: ((TerminalPane) -> Void)?
    var onNotification: ((_ title: String, _ body: String) -> Void)?

    var view: NSView { engine.view }

    init(directory: String?) {
        // The one line that picks the emulator.
        engine = SwiftTermEngine()
        super.init()
        engine.delegate = self
        start(directory: directory)
    }

    private func start(directory: String?) {
        var environment = ProcessInfo.processInfo.environment
        environment["TERM"] = "xterm-256color"
        environment["COLORTERM"] = "truecolor"
        environment["TERM_PROGRAM"] = "ttyrant"
        if environment["LANG"] == nil { environment["LANG"] = "en_US.UTF-8" }

        let shell = environment["SHELL"] ?? "/bin/zsh"
        let launch = PTYProcess.Launch(
            executable: shell,
            arguments: ["-l"],  // a login shell
            environment: environment,
            directory: directory ?? NSHomeDirectory())
        do {
            process = try PTYProcess(
                launch,
                onOutput: { [weak self] bytes in
                    MainActor.assumeIsolated { self?.engine.feed(bytes) }
                },
                onExit: { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.onExit?(self)
                    }
                })
        } catch {
            engine.feed(Array("Could not start \(shell): \(error)\r\n".utf8)[...])
        }
    }

    /// Where the shell is now: what it reported, or what the kernel says.
    var currentDirectory: String? {
        reportedDirectory ?? process?.currentDirectory
    }

    /// True while a command is running in the shell.
    var hasForegroundJob: Bool { process?.hasForegroundJob ?? false }

    func send(text: String) {
        process?.write(Array(text.utf8)[...])
    }

    func clear() {
        engine.clear()
        // Form feed makes the shell, or a full-screen program, draw itself again.
        process?.write([0x0c])
    }

    func terminate() {
        process?.terminate()
    }

    // MARK: TerminalEngineDelegate

    func terminalEngine(_ engine: any TerminalEngine, send bytes: ArraySlice<UInt8>) {
        process?.write(bytes)
    }

    func terminalEngine(_ engine: any TerminalEngine, didResizeTo columns: Int, rows: Int) {
        process?.resize(columns: columns, rows: rows)
    }

    func terminalEngine(_ engine: any TerminalEngine, didChangeTitle title: String) {
        self.title = title.isEmpty ? "Shell" : title
        onTitleChange?()
    }

    func terminalEngine(_ engine: any TerminalEngine, didChangeDirectory directory: String?) {
        guard let directory else {
            reportedDirectory = nil
            return
        }
        reportedDirectory = directory.hasPrefix("file://") ? URL(string: directory)?.path : directory
    }

    func terminalEngine(_ engine: any TerminalEngine, didPostNotification title: String, body: String) {
        onNotification?(title, body)
    }

    func terminalEngineDidRingBell(_ engine: any TerminalEngine) {
        NSSound.beep()
    }
}
