import AppKit
import TTYrantKit

/// What a tab holds, as the window sees it: a view with a title that can be
/// split, moved between windows, saved and closed. A terminal is one kind.
/// The window asks nothing here that only a terminal could answer; what is
/// a terminal's alone (its shell, its agent) it asks of `TerminalPane`.
@MainActor
protocol Pane: AnyObject {
    /// The whole pane, as it sits in a split.
    var view: NSView { get }
    /// The view inside it that takes the keyboard.
    var keyView: NSView { get }
    var title: String { get }
    /// Whether the pane is marked as the one the keyboard goes to.
    var showsFocus: Bool { get set }
    /// The directory the pane is in, for one that is in any: the status bar,
    /// the Git panel and a new tab start from it.
    var currentDirectory: String? { get }
    /// True while closing the pane would cut something short, so the user is asked first.
    var isBusy: Bool { get }
    /// What keeps it busy, in a few words for a question before closing.
    var busyWith: String? { get }
    /// How saved state names the kind of pane, nil for a terminal: files
    /// written before there were other kinds say nothing.
    var savedKind: String? { get }
    /// What the pane needs to come back as it was, nil for a terminal.
    var savedSettings: [String: String]? { get }

    var onTitleChange: (() -> Void)? { get set }
    var onDirectoryChange: (() -> Void)? { get set }
    /// The pane is finished and asks to be closed.
    var onClose: (() -> Void)? { get set }

    func apply(_ appearance: Appearance)
    /// Called each time `view` has been put into a window.
    func viewDidAttach()
    /// Ends what runs in the pane. The window has let go of it.
    func terminate()
    /// Drops every callback: the pane is leaving its window for another.
    func releaseOwner()
}
