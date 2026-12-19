import AppKit
import TTYrantKit

/// The strip along the bottom of a window. It shows the directory of the
/// pane that has the keyboard; a click opens that directory in Finder.
@MainActor
final class StatusBarView: NSView {
    static let height: CGFloat = 24
    private static let inset: CGFloat = 10
    private static let textColor = NSColor(calibratedWhite: 0.62, alpha: 1)

    var onOpenDirectory: (() -> Void)?
    private let pathButton = NSButton(title: "", target: nil, action: nil)

    override init(frame: NSRect) {
        super.init(frame: frame)
        pathButton.isBordered = false
        pathButton.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .regular))
        pathButton.imagePosition = .imageLeading
        pathButton.imageHugsTitle = true
        pathButton.contentTintColor = Self.textColor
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
        pathButton.attributedTitle = NSAttributedString(
            string: text,
            attributes: [.foregroundColor: Self.textColor, .font: NSFont.systemFont(ofSize: 11)])
        pathButton.setAccessibilityLabel("Directory: \(text)")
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
        TabBarView.barColor.setFill()
        bounds.fill()
    }
}
