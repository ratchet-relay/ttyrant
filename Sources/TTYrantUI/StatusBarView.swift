import AppKit
import UniformTypeIdentifiers
import TTYrantKit

/// The strip along the bottom of a window. It shows the directory of the
/// pane that has the keyboard; a click opens that directory in Finder.
@MainActor
final class StatusBarView: NSView {
    static let height: CGFloat = 30
    private static let inset: CGFloat = 10
    private static let textColor = NSColor(calibratedWhite: 0.72, alpha: 1)

    var onOpenDirectory: (() -> Void)?
    var font = NSFont.systemFont(ofSize: 13) {
        didSet {
            guard font != oldValue else { return }
            setTitle(pathButton.title)
        }
    }
    private let pathButton = NSButton(title: "", target: nil, action: nil)

    override init(frame: NSRect) {
        super.init(frame: frame)
        pathButton.isBordered = false
        // The system's own folder icon, the blue one Finder shows.
        let folder = NSWorkspace.shared.icon(for: .folder)
        folder.size = NSSize(width: 16, height: 16)
        pathButton.image = folder
        pathButton.imagePosition = .imageLeading
        pathButton.imageHugsTitle = true
        // A long path keeps its end, the part that says where you are.
        pathButton.cell?.lineBreakMode = .byTruncatingHead
        pathButton.toolTip = "Open in Finder"
        pathButton.target = self
        pathButton.action = #selector(openDirectory)
        pathButton.isHidden = true
        addSubview(pathButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    /// Shows a directory, or nothing when there is none to show.
    func show(directory: String?) {
        pathButton.isHidden = directory == nil
        guard let directory else { return }
        let text = PathDisplay.abbreviated(directory, home: NSHomeDirectory())
        guard text != pathButton.title else { return }
        setTitle(text)
        pathButton.setAccessibilityLabel("Directory: \(text)")
    }

    private func setTitle(_ text: String) {
        pathButton.attributedTitle = NSAttributedString(
            string: text, attributes: [.foregroundColor: Self.textColor, .font: font])
        needsLayout = true
    }

    /// The path on show, as the user reads it.
    var shownPath: String? { pathButton.isHidden ? nil : pathButton.title }

    @objc private func openDirectory() { onOpenDirectory?() }

    override func layout() {
        super.layout()
        let fitting = pathButton.fittingSize
        let width = min(fitting.width, max(0, bounds.width - 2 * Self.inset))
        pathButton.frame = NSRect(
            x: Self.inset, y: ((bounds.height - fitting.height) / 2).rounded(), width: width, height: fitting.height)
    }

    override func draw(_ dirtyRect: NSRect) {
        // Part of the window's frame, which is the selected tab's color.
        TabBarView.tabColor.setFill()
        bounds.fill()
    }
}
