import AppKit
import Observation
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

/// The diff a tab's page shows: one file's change, in the index or in the
/// working tree.
@MainActor
@Observable
final class DiffPageModel {
    struct Subject: Equatable {
        var root: String
        var file: GitFile
        /// Whether it is the change in the index that is shown.
        var staged: Bool

        /// When the file's change has moved between the index and the working
        /// tree, as after staging it, the diff follows it there.
        mutating func follow(_ status: GitStatus) {
            guard status.root == root, let now = status.files.first(where: { $0.path == file.path }) else { return }
            file = now
            if staged, now.staged == nil, now.unstaged != nil { staged = false }
            if !staged, now.unstaged == nil, now.staged != nil { staged = true }
        }
    }

    private(set) var subject: Subject? {
        didSet {
            if let subject { sides[DiffPlace(root: subject.root, file: subject.file, staged: subject.staged)] = subject.staged }
            if subject?.file.path != oldValue?.file.path { highlight() }
        }
    }
    /// Nil until git has answered.
    private(set) var diff: GitDiff? {
        didSet { highlight() }
    }
    fileprivate(set) var look = DiffLook() {
        didSet {
            if look.colorsSyntax != oldValue.colorsSyntax { highlight() }
            if look.options != oldValue.options { load() }
        }
    }
    /// Each line's tokens by its id; empty when the file's language is not
    /// known, and the lines are drawn plain.
    private(set) var tokens: [Int: [CodeToken]] = [:]

    /// Which change of each file was on show last. Both are one place, and
    /// Back and Forward show the one that was read.
    @ObservationIgnored private var sides: [DiffPlace: Bool] = [:]
    /// How many views show it. Moved to another dock, the page may have a new
    /// one before the old one is gone.
    @ObservationIgnored private var views = 0
    /// Counts the times git was asked: only the last answer is shown.
    @ObservationIgnored private var asked = 0
    @ObservationIgnored private var isLoading = false

    /// Notes which of a file's changes the user asked for, to be shown next.
    func choose(_ place: DiffPlace) { sides[place] = place.staged }

    func show(_ place: DiffPlace, in status: GitStatus?) {
        var new = Subject(root: place.root, file: place.file, staged: sides[place] ?? place.staged)
        if let status { new.follow(status) }
        if subject?.root != new.root || subject?.file.path != new.file.path || subject?.staged != new.staged { diff = nil }
        subject = new
        load()
    }

    /// The repository changed. Out of sight, the diff is read again once it is seen.
    func follow(_ status: GitStatus) {
        guard var new = subject, new.root == status.root else { return }
        new.follow(status)
        if subject != new { subject = new }
        if views > 0 { load() }
    }

    func appeared() {
        views += 1
        if !isLoading { load() }
    }

    func disappeared() { views -= 1 }

    private func load() {
        guard let subject else { return }
        asked += 1
        isLoading = true
        let (question, options) = (asked, look.options)
        Task.detached(priority: .userInitiated) { [weak self] in
            let diff = GitDiff.load(subject.file, staged: subject.staged, options: options, in: subject.root) ?? GitDiff()
            await self?.loaded(diff, for: question)
        }
    }

    private func loaded(_ new: GitDiff, for question: Int) {
        guard question == asked else { return }
        isLoading = false
        if diff != new { diff = new }
    }

    private func highlight() {
        guard look.colorsSyntax, let diff, let path = subject?.file.path, let language = CodeLanguage.forPath(path) else {
            if !tokens.isEmpty { tokens = [:] }
            return
        }
        tokens = diff.tokens(in: language)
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

/// The colors code is drawn in, from the theme's sixteen colors, so a diff
/// follows the theme as the terminal does.
struct CodeColors: Equatable {
    var keyword: Color
    var typeName: Color
    var string: Color
    var number: Color
    var comment: Color

    /// The sixteen are made for the terminal's background. On a surface that is
    /// light when that one is dark, or the other way around, they are moved as
    /// far as it takes to read there.
    init(_ appearance: Appearance, on surface: ThemeSurface = .center) {
        let palette = appearance.ansiHexes
        let colors = appearance.colors
        let background = colors.background(of: surface)
        let isTurnedOver = background.isLight != colors.background(of: .center).isLight
        let ink = background.isLight ? RGB(red: 0, green: 0, blue: 0) : RGB(red: 255, green: 255, blue: 255)
        func color(_ index: Int, _ fallback: NSColor) -> Color {
            guard palette.indices.contains(index), let own = RGB(hex: palette[index]) else { return Color(nsColor: fallback) }
            let shown = isTurnedOver ? own.readable(on: background, toward: ink) : own
            return Color(nsColor: NSColor(hex: shown.hex) ?? fallback)
        }
        keyword = color(13, .systemPurple)
        typeName = color(14, .systemCyan)
        string = color(2, .systemGreen)
        number = color(3, .systemYellow)
        comment = color(8, .systemGray)
    }

    func color(_ kind: CodeToken.Kind) -> Color {
        switch kind {
        case .keyword: keyword
        case .typeName: typeName
        case .string: string
        case .number: number
        case .comment: comment
        // Not in a diff, whose tokenizer does not tell these.
        case .command: typeName
        case .quotedName: string
        case .parameter, .variable, .option: number
        }
    }
}

/// Beside the file's name: whether its change is staged, its size, and the button that stages it.
struct DiffButtons: View {
    let diffs: TabDiffs
    let model: DiffPageModel

    var body: some View {
        if let subject = model.subject {
            Group {
                if subject.staged { Text("Staged").foregroundStyle(Color.part(.faintText)).fixedSize() }
                if let diff = model.diff {
                    if diff.added > 0 {
                        Text("+\(diff.added)").foregroundStyle(Color.part(.added)).fixedSize()
                    }
                    if diff.deleted > 0 {
                        Text("−\(diff.deleted)").foregroundStyle(Color.part(.deleted)).fixedSize()
                    }
                }
            }
            .monospacedDigit()
            // Git is asked in the repository on show, which a pinned agent's may not be.
            if diffs.status()?.root == subject.root {
                IconButton(
                    icon: subject.staged ? .subtractCircle : .addCircle,
                    help: subject.staged ? "Unstage This File" : "Stage This File",
                    action: { diffs.onToggleStaged(subject) })
            }
        }
    }
}

struct DiffPageView: View {
    let model: DiffPageModel

    private var font: Font { Font(model.look.font as CTFont) }
    private var codeFont: Font { Font(model.look.codeFont as CTFont) }

    var body: some View {
        // Always there, so that it is known when it is on screen.
        ZStack {
            if let subject = model.subject {
                if let diff = model.diff {
                    if diff.lines.isEmpty {
                        message(subject.staged ? "Nothing staged in this file." : "No changes in this file.")
                    } else {
                        // Another file starts at its top; an update stays where it is.
                        lines(diff).id(subject.file.path)
                    }
                } else {
                    message("Loading…")
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onAppear { model.appeared() }
        .onDisappear { model.disappeared() }
    }

    private func message(_ text: String) -> some View {
        Text(text)
            .font(font)
            .multilineTextAlignment(.center)
            .foregroundStyle(Color.part(.faintText))
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func lines(_ diff: GitDiff) -> some View {
        // Wide enough for the largest line number on show.
        let largest = diff.lines.reduce(0) { max($0, $1.old ?? 0, $1.new ?? 0) }
        let digits = CGFloat(max(2, String(largest).count))
        let digitWidth = ("0" as NSString).size(withAttributes: [.font: model.look.codeFont]).width
        let numberWidth = digits * digitWidth + 4
        return GeometryReader { geometry in
            ScrollView(model.look.wraps ? .vertical : [.vertical, .horizontal]) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(diff.lines) { line in
                        DiffLineRow(
                            line: line, tokens: model.tokens[line.id], colors: model.look.codeColors,
                            numberWidth: numberWidth, wraps: model.look.wraps)
                    }
                }
                // Rows shorter than the widest still fill the panel.
                .frame(minWidth: geometry.size.width, alignment: .leading)
                .font(codeFont)
                .padding(.bottom, 10)
            }
        }
    }
}

struct DiffLineRow: View {
    @Environment(\.surface) private var surface
    let line: GitDiff.Line
    /// Nil draws the text plain, in one color.
    let tokens: [CodeToken]?
    let colors: CodeColors
    let numberWidth: CGFloat
    let wraps: Bool

    // What is beside the text of a line of code, but for its numbers, and on
    // each side of a note. `DiffHeights` and `DiffRowView` count on them.
    static let besideCode = leading + signWidth + trailing
    static let notePadding: CGFloat = 10
    static let leading: CGFloat = 6
    static let signWidth: CGFloat = 16
    static let trailing: CGFloat = 8

    private var sign: String {
        switch line.kind {
        case .added: "+"
        case .deleted: "−"
        default: " "
        }
    }

    private var tint: Color {
        switch line.kind {
        case .added: Color.part(.added, on: surface)
        case .deleted: Color.part(.deleted, on: surface)
        default: .clear
        }
    }

    /// The line's text, its tokens colored; the rest takes the row's color.
    private var code: AttributedString {
        guard !line.text.isEmpty else { return AttributedString(" ") }
        guard let tokens, !tokens.isEmpty else { return AttributedString(line.text) }
        let text = line.text
        let length = text.utf16.count
        var result = AttributedString()
        var position = 0
        func piece(_ start: Int, _ end: Int) -> AttributedString {
            let from = String.Index(utf16Offset: start, in: text)
            let to = String.Index(utf16Offset: end, in: text)
            return AttributedString(String(text[from..<to]))
        }
        for token in tokens {
            let start = max(token.range.location, position)
            let end = min(token.range.location + token.range.length, length)
            guard start < end else { continue }
            if start > position { result += piece(position, start) }
            var colored = piece(start, end)
            colored.foregroundColor = colors.color(token.kind)
            result += colored
            position = end
        }
        if position < length { result += piece(position, length) }
        return result
    }

    var body: some View {
        switch line.kind {
        case .hunk:
            Text(line.text)
                .foregroundStyle(Color.part(.hunk, on: surface))
                .lineLimit(1)
                .truncationMode(.tail)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.part(.hunk, on: surface).opacity(0.10))
        case .note:
            Text(line.text)
                .italic()
                .foregroundStyle(Color.part(.faintText, on: surface))
                .padding(.horizontal, Self.notePadding)
                .padding(.vertical, 3)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .context, .added, .deleted:
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                Text(line.old.map(String.init) ?? "")
                    .frame(width: numberWidth, alignment: .trailing)
                Text(line.new.map(String.init) ?? "")
                    .frame(width: numberWidth, alignment: .trailing)
                Text(sign)
                    .foregroundStyle(tint)
                    .frame(width: Self.signWidth)
                // By default a long line wraps: the dock is narrow, and
                // scrolling sideways to read one line hides the rest.
                Text(code)
                    .foregroundStyle(Color.part(line.kind == .context ? .secondaryText : .text, on: surface))
                    .lineLimit(wraps ? nil : 1)
                    .fixedSize(horizontal: !wraps, vertical: true)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .foregroundStyle(Color.part(.faintText, on: surface))
            .padding(.leading, Self.leading)
            .padding(.trailing, Self.trailing)
            .padding(.vertical, 1)
            .background(tint.opacity(line.kind == .context ? 0 : 0.14))
        }
    }
}
