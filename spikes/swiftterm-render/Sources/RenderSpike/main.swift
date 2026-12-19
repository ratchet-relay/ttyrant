import AppKit
import SwiftTerm

// Throwaway spike. Set SPIKE_METAL=0 to compare against the CoreGraphics renderer.
final class AppDelegate: NSObject, NSApplicationDelegate, LocalProcessTerminalViewDelegate {
    private var window: NSWindow!
    private var term: LocalProcessTerminalView!
    private var renderer = "CoreGraphics"

    func applicationDidFinishLaunching(_ notification: Notification) {
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1100, height: 700),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.center()

        term = LocalProcessTerminalView(frame: window.contentView!.bounds)
        term.autoresizingMask = [.width, .height]
        term.processDelegate = self
        window.contentView!.addSubview(term)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(term)

        if ProcessInfo.processInfo.environment["SPIKE_METAL"] != "0" {
            do {
                try term.setUseMetal(true)
                renderer = "Metal"
            } catch {
                FileHandle.standardError.write(Data("Metal unavailable: \(error)\n".utf8))
            }
        }
        window.title = "render spike (\(renderer))"

        // SwiftTerm's default environment leaves PATH out, so inherit ours.
        var env = ProcessInfo.processInfo.environment
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        if env["LANG"] == nil { env["LANG"] = "en_US.UTF-8" }
        if let shim = env["SPIKE_SHIM_DIR"] {
            env["PATH"] = shim + ":" + (env["PATH"] ?? "")
        }
        let shell = env["SHELL"] ?? "/bin/zsh"
        term.startProcess(
            executable: shell,
            args: ["-l"],
            environment: env.map { "\($0.key)=\($0.value)" },
            currentDirectory: FileManager.default.homeDirectoryForCurrentUser.path
        )
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {
        window.subtitle = "\(newCols)x\(newRows)"
    }

    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {
        window.title = "\(title) (\(renderer))"
    }

    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

    // OSC 777 and OSC 9 land here. The hook spike uses them as its channel back to the app.
    func notificationPosted(source: LocalProcessTerminalView, title: String, body: String) {
        window.subtitle = "OSC: \(title) | \(body)"
        FileHandle.standardError.write(Data("OSC notification title=[\(title)] body=[\(body)]\n".utf8))
    }

    func processTerminated(source: TerminalView, exitCode: Int32?) {
        NSApp.terminate(nil)
    }
}

private func makeMenu() -> NSMenu {
    let main = NSMenu()

    let appItem = NSMenuItem()
    let appMenu = NSMenu()
    appMenu.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    appItem.submenu = appMenu
    main.addItem(appItem)

    let editItem = NSMenuItem()
    let editMenu = NSMenu(title: "Edit")
    editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
    editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
    editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
    editItem.submenu = editMenu
    main.addItem(editItem)

    return main
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.regular)
    app.mainMenu = makeMenu()
    app.run()
}
