import AppKit
import DatabaseDriver
import TTYrantKit

/// A tab that shows the statement an object in a database was made with, to
/// read and copy. It is on no connection: the text is what the database gave
/// when the tab was opened.
@MainActor
final class DDLPane: NSObject, Pane {
    static let kind = "ddl"

    /// The object's name.
    private let name: String
    /// Whose SQL it is, for its colors.
    private let driver: String
    private let padded = PaddedView()
    private let sql = SQLEditing()
    private var text: CodeTextView { sql.editor }

    var onTitleChange: (() -> Void)?
    var onDirectoryChange: (() -> Void)?
    var onClose: (() -> Void)?

    init(name: String, ddl: String, driver: String, connections: ConnectionStore?, appearance: Appearance) {
        self.name = name
        self.driver = driver
        super.init()
        let scroll = NSScrollView()
        text.fill(scroll, isToRead: true)
        text.textContainerInset = NSSize(width: PaddedView.padding + 2, height: 4)
        text.isEditable = false
        text.string = ddl
        sql.dialect = (connections?.registry ?? Drivers.registry).driver(driver)?.dialect
        padded.contentInset = 0
        padded.content = scroll
        apply(appearance)
    }

    /// A tab as it was saved, with the text it had.
    convenience init?(settings: [String: String], connections: ConnectionStore?, appearance: Appearance) {
        guard let name = settings["name"], let ddl = settings["text"], let driver = settings["driver"] else { return nil }
        self.init(name: name, ddl: ddl, driver: driver, connections: connections, appearance: appearance)
    }

    var view: NSView { padded }
    var keyView: NSView { text }
    var showsFocus: Bool {
        get { padded.showsFocus }
        set { padded.showsFocus = newValue }
    }
    var title: String { "\(name) · DDL" }
    var currentDirectory: String? { nil }
    var isBusy: Bool { false }
    var busyWith: String? { nil }
    var savedKind: String? { Self.kind }
    var savedSettings: [String: String]? { ["name": name, "text": text.string, "driver": driver] }

    func apply(_ appearance: Appearance) {
        padded.edgeColor = appearance.backgroundColor
        text.apply(appearance)
    }

    func viewDidAttach() {}
    func terminate() {}
    func releaseOwner() {
        onTitleChange = nil
        onDirectoryChange = nil
        onClose = nil
    }
}
