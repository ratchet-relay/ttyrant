import AppKit
import SwiftUI
import TTYrantKit

/// A file's change as a page: which file, and which of its changes was asked for.
struct DiffPlace: Hashable {
    let root: String
    let file: GitFile
    /// Whether it is the change in the index that is shown.
    let staged: Bool

    // A file is one place: staging it moves its change, not the page.
    static func == (one: DiffPlace, other: DiffPlace) -> Bool { one.root == other.root && one.file.path == other.file.path }
    func hash(into hasher: inout Hasher) {
        hasher.combine(root)
        hasher.combine(file.path)
    }
}

/// How diffs are drawn and asked for, from the settings.
struct DiffLook {
    var font = NSFont.systemFont(ofSize: 13)
    /// The font of the diff's lines.
    var codeFont = NSFont(name: "Monaco", size: 12) ?? .monospacedSystemFont(ofSize: 12, weight: .regular)
    var codeColors = CodeColors(Appearance())
    /// Whether a long line wraps, or runs on to be scrolled to.
    var wraps = true
    /// Whether code is colored by its language.
    var colorsSyntax = true
    var options = GitDiff.Options()
}

extension DiffLook {
    @MainActor init(_ appearance: Appearance) {
        font = appearance.appFont
        codeFont = appearance.diffFont
        codeColors = CodeColors(appearance, on: .panel)
        wraps = appearance.diffWraps
        colorsSyntax = appearance.diffColorsSyntax
        options = GitDiff.Options(
            contextLines: appearance.diffContextLines, ignoresWhitespace: appearance.diffIgnoresWhitespace)
    }
}

/// The diffs read in a window's viewer, one for each tab.
@MainActor
final class TabDiffs {
    private var models: [String: DiffPageModel] = [:]
    private var look = DiffLook()
    /// The repository the Git panel shows. Read from observable state.
    var status: () -> GitStatus? = { nil }
    /// Stages the change on show, or unstages it.
    var onToggleStaged: (DiffPageModel.Subject) -> Void = { _ in }

    /// How many diffs are kept, on show or not.
    var count: Int { models.count }

    func model(for tab: String) -> DiffPageModel {
        if let model = models[tab] { return model }
        let model = DiffPageModel()
        model.look = look
        models[tab] = model
        return model
    }

    /// The page of a file's change, to be opened now.
    func page(_ place: DiffPlace, for tab: String) -> PanelPage {
        model(for: tab).choose(place)
        // The model is looked up each time: it may have been dropped since.
        return PanelPage(
            id: place, title: { (place.file.path as NSString).lastPathComponent }, help: place.file.path,
            isThere: { [weak self] in self?.hasChange(at: place) ?? false },
            onOpen: { [weak self] in
                guard let self else { return }
                model(for: tab).show(place, in: status())
            }
        ) {
            IconView(.plusMinus)
        } buttons: { [weak self] in
            if let self { DiffButtons(diffs: self, model: self.model(for: tab)) }
        } content: { [weak self] in
            if let self { DiffPageView(model: self.model(for: tab)) }
        }
    }

    /// Whether a file still has a change, as far as is known: that of a
    /// repository that is not on show is not.
    private func hasChange(at place: DiffPlace) -> Bool {
        guard let status = status(), status.root == place.root else { return true }
        return status.files.contains { $0.path == place.file.path }
    }

    /// The file a tab's page shows, and which of its changes.
    func shown(on page: PanelPage?, over tab: String?) -> (path: String, staged: Bool)? {
        guard page?.id.base is DiffPlace, let tab, let subject = models[tab]?.subject, subject.root == status()?.root
        else { return nil }
        return (subject.file.path, subject.staged)
    }

    func apply(_ appearance: Appearance) {
        look = DiffLook(appearance)
        for model in models.values { model.look = look }
    }

    func follow(_ status: GitStatus) { models.values.forEach { $0.follow(status) } }

    /// Drops the diffs of tabs that are gone.
    func keep(where isThere: (String) -> Bool) { models = models.filter { isThere($0.key) } }
}
