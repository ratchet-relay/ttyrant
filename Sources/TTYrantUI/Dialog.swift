import AppKit
import SwiftUI

/// The widths a dialog comes in.
enum DialogWidth: CGFloat {
    case standard = 440
    /// For one that shows code.
    case code = 640
    /// For the part beside a sidebar.
    case besideSidebar = 540
}

/// How what a dialog did went.
enum DialogOutcome: Equatable {
    case success(String)
    case failure(String)
}

/// The dialog that makes or edits something: a title, the fields, how it went
/// and the buttons. Return is the main button and Escape is Cancel.
struct Dialog<Fields: View, Extras: View>: View {
    let title: String
    /// Where the thing goes.
    var place: String?
    var width = DialogWidth.standard
    /// The least height of the fields and the outcome together, for one whose
    /// pages or outcome would change its size as they come and go.
    var minHeight: CGFloat?
    var outcome: DialogOutcome?
    /// What it is doing. The fields are locked meanwhile.
    var progress: String?
    /// What the main button does.
    let action: String
    var canAct = true
    var canCancel = true
    let act: () -> Void
    let cancel: () -> Void
    @ViewBuilder let fields: Fields
    /// Buttons other than the main one and Cancel.
    @ViewBuilder let extras: Extras

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                if let place { Text(place).foregroundStyle(.secondary) }
            }
            VStack(alignment: .leading, spacing: 14) {
                fields.disabled(progress != nil)
                if minHeight != nil { Spacer(minLength: 0) }
                if let outcome { OutcomeText(outcome: outcome) }
            }
            .frame(minHeight: minHeight)
            HStack {
                extras.disabled(progress != nil)
                if let progress {
                    ProgressView().controlSize(.small)
                    Text(progress).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel", action: cancel)
                    .keyboardShortcut(.cancelAction)
                    .disabled(!canCancel)
                Button(action, action: act)
                    .accentButton()
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canAct)
            }
        }
        .padding(20)
        .frame(width: width.rawValue)
    }
}

extension Dialog where Extras == EmptyView {
    /// One with no other buttons.
    init(
        title: String, place: String? = nil, width: DialogWidth = .standard, outcome: DialogOutcome? = nil,
        progress: String? = nil, action: String, canAct: Bool = true, canCancel: Bool = true, act: @escaping () -> Void,
        cancel: @escaping () -> Void, @ViewBuilder fields: () -> Fields
    ) {
        self.init(
            title: title, place: place, width: width, outcome: outcome, progress: progress, action: action, canAct: canAct,
            canCancel: canCancel, act: act, cancel: cancel, fields: fields, extras: { EmptyView() })
    }
}

private struct OutcomeText: View {
    let outcome: DialogOutcome

    var body: some View {
        Group {
            switch outcome {
            case .success(let text): Label(text, icon: .checkmarkCircleFilled).foregroundStyle(Color.dialogPart(.success))
            case .failure(let text): Label(text, icon: .error).foregroundStyle(Color.dialogPart(.failure))
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .textSelection(.enabled)
    }
}

/// A dialog's `DialogRow`s, with their labels in one column.
struct DialogFields<Rows: View>: View {
    @ViewBuilder let rows: Rows

    var body: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 10) { rows }
            .textFieldStyle(.roundedBorder)
    }
}

/// A field beside its label, with what is wrong with it below.
struct DialogRow<Field: View>: View {
    let label: String
    var problem: String?
    @ViewBuilder let field: Field

    var body: some View {
        GridRow {
            Text(label).gridColumnAlignment(.trailing)
            VStack(alignment: .leading, spacing: 4) {
                field
                ProblemText(problem)
            }
            // The whole column: else wrapped text is measured too narrow, and
            // the dialog comes out taller than what is in it.
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// What a dialog says about a field or a page.
struct DialogNote: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// What is wrong with a field, under it.
struct ProblemText: View {
    let problem: String?

    init(_ problem: String?) { self.problem = problem }

    var body: some View {
        if let problem {
            Text(problem).font(.callout).foregroundStyle(Color.dialogPart(.failure))
        }
    }
}

/// A dialog on a window. It is there until `close`, which what it shows calls.
@MainActor
final class DialogSheet {
    private weak var parent: NSWindow?
    private var sheet: NSWindow?

    /// Nil, with a beep, when the window has a sheet already.
    static func show(_ dialog: some View, titled title: String, on parent: NSWindow?) -> DialogSheet? {
        guard let parent, parent.attachedSheet == nil else {
            NSSound.beep()
            return nil
        }
        return DialogSheet(dialog, titled: title, on: parent)
    }

    /// Holds everything but the sheet until it is answered. Replaced in tests:
    /// ending a modal loop there ends the test run too, as if it had passed.
    static var wait: (_ sheet: NSWindow, _ isAnswered: () -> Bool) -> Void = { sheet, _ in NSApp.runModal(for: sheet) }

    /// Shows a dialog and waits for its answer, for a caller that cannot go
    /// on without one, such as a closing window. The rest of the app waits
    /// too. Nil when it was called off, or could not be shown.
    static func ask<Answer>(
        titled title: String, on parent: NSWindow?, dialog: (_ answer: @escaping (Answer?) -> Void) -> some View
    ) -> Answer? {
        // On one in the Dock it would wait unseen.
        if let parent, parent.isMiniaturized { parent.deminiaturize(nil) }
        var answer: Answer?
        var isAnswered = false
        let content = dialog {
            answer = $0
            isAnswered = true
            if NSApp.modalWindow != nil { NSApp.stopModal() }
        }
        guard let shown = show(content, titled: title, on: parent), let sheet = shown.sheet else { return nil }
        defer { shown.close() }
        wait(sheet) { isAnswered }
        return answer
    }

    private init(_ dialog: some View, titled title: String, on parent: NSWindow) {
        let content = NSHostingController(rootView: dialog.themedDialog())
        // Else it leaves room for the title bar, which a sheet does not show.
        content.safeAreaRegions = []
        let sheet = NSWindow(contentViewController: content)
        sheet.styleMask = [.titled, .fullSizeContentView]
        sheet.titlebarAppearsTransparent = true
        sheet.titleVisibility = .hidden
        sheet.title = title
        self.sheet = sheet
        self.parent = parent
        parent.beginSheet(sheet)
    }

    func close() {
        guard let sheet else { return }
        self.sheet = nil
        parent?.endSheet(sheet)
        if sheet.isVisible { sheet.orderOut(nil) }
    }
}
