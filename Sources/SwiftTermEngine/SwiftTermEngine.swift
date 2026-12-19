import AppKit
import QuartzCore
import SwiftTerm
import TerminalEngine

/// `TerminalEngine` on top of SwiftTerm. This file is the only place in the
/// app that knows SwiftTerm exists.
@MainActor
public final class SwiftTermEngine: NSObject, TerminalEngine {
    public weak var delegate: (any TerminalEngineDelegate)?
    private let terminalView: TerminalView

    public var view: NSView { terminalView }

    public override init() {
        terminalView = TerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 500), font: nil)
        super.init()
        terminalView.terminalDelegate = self
    }

    public func feed(_ bytes: ArraySlice<UInt8>) {
        terminalView.feed(byteArray: bytes)
    }

    public func viewDidAttach() {
        guard terminalView.window != nil else { return }
        // Falls back to CoreGraphics drawing by itself when Metal is not available.
        try? terminalView.setUseMetal(true)
        keepStaleFramesUnscaled()
    }

    /// Until the renderer draws at a new size, Core Animation shows the last
    /// frame stretched to fit, which makes the text balloon for an instant
    /// when a pane is resized. Pin that frame to the top left corner instead.
    private func keepStaleFramesUnscaled() {
        for subview in terminalView.subviews {
            guard let layer = subview.layer as? CAMetalLayer else { continue }
            // Gravity names are in the layer's own space, which may be flipped.
            layer.contentsGravity = layer.contentsAreFlipped() ? .bottomLeft : .topLeft
        }
    }

    public func clear() {
        // Home, erase the screen, erase the scrollback.
        terminalView.feed(text: "\u{1b}[H\u{1b}[2J\u{1b}[3J")
    }

    public func copySelection() { terminalView.copy(self) }
    public func paste() { terminalView.paste(self) }
    public func selectAll() { terminalView.selectAll() }
}

extension SwiftTermEngine: TerminalViewDelegate {
    public func send(source: TerminalView, data: ArraySlice<UInt8>) {
        delegate?.terminalEngine(self, send: data)
    }

    public func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        delegate?.terminalEngine(self, didResizeTo: newCols, rows: newRows)
    }

    public func setTerminalTitle(source: TerminalView, title: String) {
        delegate?.terminalEngine(self, didChangeTitle: title)
    }

    public func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        delegate?.terminalEngine(self, didChangeDirectory: directory)
    }

    public func notification(source: TerminalView, title: String, body: String) {
        delegate?.terminalEngine(self, didPostNotification: title, body: body)
    }

    public func bell(source: TerminalView) {
        delegate?.terminalEngineDidRingBell(self)
    }

    public func clipboardCopy(source: TerminalView, content: Data) {
        guard let text = String(data: content, encoding: .utf8) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    public func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        if let url = URL(string: link) { NSWorkspace.shared.open(url) }
    }

    public func scrolled(source: TerminalView, position: Double) {}
    public func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    public func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
    public func progressReport(source: TerminalView, report: Terminal.ProgressReport) {}
}
