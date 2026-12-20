import AppKit
import Observation
import SwiftUI
import TTYrantKit

/// What the Diff panel shows: one file's change, in the index or in the
/// working tree. The window controller fills it when a file is clicked in
/// the Git panel and again whenever the repository changes.
@MainActor
@Observable
final class DiffPanelModel {
    struct Subject: Equatable {
        var root: String
        var file: GitFile
        /// Whether it is the change in the index that is shown.
        var staged: Bool
    }

    var subject: Subject?
    /// Nil until git has answered.
    var diff: GitDiff?
    var font = NSFont.systemFont(ofSize: 13)

    @ObservationIgnored var onHide: () -> Void = {}
    /// Stages the change on show, or unstages it.
    @ObservationIgnored var onToggleStaged: (Subject) -> Void = { _ in }
}

struct DiffPanelView: View {
    let model: DiffPanelModel

    /// The panel as an AppKit view, sized by the dock and not by its contents.
    @MainActor
    static func hosted(_ model: DiffPanelModel) -> NSView {
        let view = NSHostingView(rootView: DiffPanelView(model: model))
        view.sizingOptions = []
        return view
    }

    private var font: Font { Font(model.font as CTFont) }
    private var codeFont: Font { .system(size: max(10, model.font.pointSize - 1), design: .monospaced) }

    var body: some View {
        VStack(spacing: 0) {
            header
            if let subject = model.subject {
                if let diff = model.diff {
                    if diff.lines.isEmpty {
                        message(subject.staged ? "Nothing staged in this file." : "No changes in this file.")
                    } else {
                        lines(diff)
                    }
                } else {
                    message("Loading…")
                }
            } else {
                message("Click a file in the Git panel to see its changes.")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .ignoresSafeArea()
    }

    private var header: some View {
        HStack(spacing: 6) {
            if let subject = model.subject {
                Text((subject.file.path as NSString).lastPathComponent)
                    .font(font.weight(.semibold))
                    .foregroundStyle(Color.ink(0.88))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .layoutPriority(1)
                    .help(subject.file.path)
                Text(subject.staged ? "Staged" : "Working tree")
                    .font(font)
                    .foregroundStyle(Color.ink(0.5))
                    .lineLimit(1)
                if let diff = model.diff {
                    if diff.added > 0 {
                        Text("+\(diff.added)").foregroundStyle(DiffColors.added).fixedSize()
                    }
                    if diff.deleted > 0 {
                        Text("−\(diff.deleted)").foregroundStyle(DiffColors.deleted).fixedSize()
                    }
                }
                Spacer(minLength: 4)
                PanelHeaderButton(
                    symbol: subject.staged ? "minus.circle" : "plus.circle",
                    help: subject.staged ? "Unstage This File" : "Stage This File",
                    action: { model.onToggleStaged(subject) })
            } else {
                Text("Diff")
                    .font(font.weight(.semibold))
                    .foregroundStyle(Color.ink(0.88))
                Spacer()
            }
            PanelHeaderButton(symbol: "minus", help: "Hide", action: model.onHide)
        }
        .font(font)
        .monospacedDigit()
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .frame(height: 40)
    }

    private func message(_ text: String) -> some View {
        Text(text)
            .font(font)
            .multilineTextAlignment(.center)
            .foregroundStyle(Color.ink(0.5))
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func lines(_ diff: GitDiff) -> some View {
        // Wide enough for the largest line number on show.
        let largest = diff.lines.reduce(0) { max($0, $1.old ?? 0, $1.new ?? 0) }
        let digits = CGFloat(max(2, String(largest).count))
        let numberWidth = digits * (max(10, model.font.pointSize - 1) * 0.62) + 4
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(diff.lines) { line in
                    DiffLineRow(line: line, numberWidth: numberWidth)
                }
            }
            .font(codeFont)
            .padding(.bottom, 10)
        }
    }
}

enum DiffColors {
    @MainActor static var added: Color { Color.hue(red: 0.55, green: 0.76, blue: 0.56) }
    @MainActor static var deleted: Color { Color.hue(red: 0.86, green: 0.50, blue: 0.50) }
    @MainActor static var hunk: Color { Color.hue(red: 0.55, green: 0.70, blue: 0.90) }
}

private struct DiffLineRow: View {
    let line: GitDiff.Line
    let numberWidth: CGFloat

    private var sign: String {
        switch line.kind {
        case .added: "+"
        case .deleted: "−"
        default: " "
        }
    }

    private var tint: Color {
        switch line.kind {
        case .added: DiffColors.added
        case .deleted: DiffColors.deleted
        default: .clear
        }
    }

    var body: some View {
        switch line.kind {
        case .hunk:
            Text(line.text)
                .foregroundStyle(DiffColors.hunk)
                .lineLimit(1)
                .truncationMode(.tail)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(DiffColors.hunk.opacity(0.10))
        case .note:
            Text(line.text)
                .italic()
                .foregroundStyle(Color.ink(0.5))
                .padding(.horizontal, 10)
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
                    .frame(width: 16)
                // A long line wraps: the dock is narrow, and scrolling
                // sideways to read one line hides the rest.
                Text(line.text.isEmpty ? " " : line.text)
                    .foregroundStyle(Color.ink(line.kind == .context ? 0.7 : 0.9))
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .foregroundStyle(Color.ink(0.4))
            .padding(.leading, 6)
            .padding(.trailing, 8)
            .padding(.vertical, 1)
            .background(tint.opacity(line.kind == .context ? 0 : 0.14))
        }
    }
}
