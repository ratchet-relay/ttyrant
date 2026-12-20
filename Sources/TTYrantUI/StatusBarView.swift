import AppKit
import UniformTypeIdentifiers
import TTYrantKit

/// The strip along the bottom of a window. It shows the directory of the
/// pane that has the keyboard, and the git branch there; a click on the
/// directory opens it in Finder, one on the branch shows the Git panel.
@MainActor
final class StatusBarView: NSView {
    static let height: CGFloat = 30
    /// Where the text starts: level with the left side of the dock's panel,
    /// past the strip of panel buttons.
    static let leadingInset = DockAreaView.stripWidth
    private static let trailingInset: CGFloat = 10
    private static let spacing: CGFloat = 16
    private static var textColor: NSColor { NSColor.ink(0.72, alpha: 1) }

    var onOpenDirectory: (() -> Void)?
    var onShowGit: (() -> Void)?
    var font = NSFont.systemFont(ofSize: 13) {
        didSet {
            guard font != oldValue else { return }
            setTitle(pathButton.title, of: pathButton)
            setTitle(branchButton.title, of: branchButton)
        }
    }
    private let pathButton = NSButton(title: "", target: nil, action: nil)
    private let branchButton = NSButton(title: "", target: nil, action: nil)
    private let agentLabel = NSTextField(labelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        // The system's own folder icon, the blue one Finder shows.
        let folder = NSWorkspace.shared.icon(for: .folder)
        folder.size = NSSize(width: 16, height: 16)
        pathButton.image = folder
        // A long path keeps its end, the part that says where you are.
        pathButton.cell?.lineBreakMode = .byTruncatingHead
        pathButton.toolTip = "Open in Finder"
        pathButton.action = #selector(openDirectory)

        branchButton.image = NSImage(systemSymbolName: "arrow.triangle.branch", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .regular))
        branchButton.contentTintColor = Self.textColor
        branchButton.cell?.lineBreakMode = .byTruncatingMiddle
        branchButton.toolTip = "Show Git"
        branchButton.action = #selector(showGit)

        for button in [pathButton, branchButton] {
            button.isBordered = false
            button.imagePosition = .imageLeading
            button.imageHugsTitle = true
            button.target = self
            button.isHidden = true
            addSubview(button)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    /// Shows the active pane's agent at the right end: its model and how
    /// full its context is. Nothing when the pane runs no agent.
    func show(agent text: String?) {
        guard (text ?? "") != agentLabel.stringValue || agentLabel.superview == nil else { return }
        if agentLabel.superview == nil {
            agentLabel.textColor = Self.textColor
            agentLabel.lineBreakMode = .byTruncatingTail
            addSubview(agentLabel)
        }
        agentLabel.font = font
        agentLabel.stringValue = text ?? ""
        agentLabel.isHidden = text == nil
        needsLayout = true
    }

    var shownAgent: String? { agentLabel.isHidden || agentLabel.superview == nil ? nil : agentLabel.stringValue }

    /// Shows a directory, or nothing when there is none to show.
    func show(directory: String?) {
        if pathButton.isHidden != (directory == nil) {
            pathButton.isHidden = directory == nil
            needsLayout = true
        }
        guard let directory else { return }
        let text = PathDisplay.abbreviated(directory, home: NSHomeDirectory())
        guard text != pathButton.title else { return }
        setTitle(text, of: pathButton)
        pathButton.setAccessibilityLabel("Directory: \(text)")
    }

    /// Shows the git branch, or nothing outside a repository.
    func show(branch: String?) {
        if branchButton.isHidden != (branch == nil) {
            branchButton.isHidden = branch == nil
            needsLayout = true
        }
        guard let branch, branch != branchButton.title else { return }
        setTitle(branch, of: branchButton)
        branchButton.setAccessibilityLabel("Branch: \(branch)")
    }

    /// Colors the text again, as a light theme turns it dark.
    func paintChrome() {
        branchButton.contentTintColor = Self.textColor
        agentLabel.textColor = Self.textColor
        for button in [pathButton, branchButton] where !button.title.isEmpty {
            setTitle(button.title, of: button)
        }
        needsDisplay = true
    }

    private func setTitle(_ text: String, of button: NSButton) {
        button.attributedTitle = NSAttributedString(
            string: text, attributes: [.foregroundColor: Self.textColor, .font: font])
        needsLayout = true
    }

    /// The path on show, as the user reads it.
    var shownPath: String? { pathButton.isHidden ? nil : pathButton.title }
    /// The branch on show.
    var shownBranch: String? { branchButton.isHidden ? nil : branchButton.title }
    /// Where the path starts, for the tests.
    var pathFrame: NSRect { pathButton.frame }

    @objc private func openDirectory() { onOpenDirectory?() }
    @objc private func showGit() { onShowGit?() }

    override func layout() {
        super.layout()
        var x = Self.leadingInset
        var end = bounds.width - Self.trailingInset
        // The agent keeps the right end, up to a third of the bar.
        if agentLabel.superview != nil, !agentLabel.isHidden {
            agentLabel.font = font
            let size = agentLabel.fittingSize
            let width = min(size.width, max(0, (end - x) / 3))
            agentLabel.frame = NSRect(
                x: end - width, y: ((bounds.height - size.height) / 2).rounded(), width: width, height: size.height)
            end -= width + Self.spacing
        }
        // The branch is short and keeps its room; the path gets the rest.
        let branchSize = branchButton.isHidden ? .zero : branchButton.fittingSize
        let branchWidth = min(branchSize.width, max(0, (end - x) / 2))
        if !pathButton.isHidden {
            let fitting = pathButton.fittingSize
            let room = end - x - (branchButton.isHidden ? 0 : branchWidth + Self.spacing)
            let width = min(fitting.width, max(0, room))
            pathButton.frame = NSRect(
                x: x, y: ((bounds.height - fitting.height) / 2).rounded(), width: width, height: fitting.height)
            x += width + Self.spacing
        }
        if !branchButton.isHidden {
            branchButton.frame = NSRect(
                x: x, y: ((bounds.height - branchSize.height) / 2).rounded(), width: branchWidth,
                height: branchSize.height)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        // Part of the window's frame, which is the selected tab's color.
        ChromeColors.shared.tab.setFill()
        bounds.fill()
    }
}
