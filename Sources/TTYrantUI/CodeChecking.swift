import AppKit

/// What a language finds wrong in a text.
struct CodeFinding: Equatable, Sendable {
    /// In UTF-16 units.
    var range: NSRange
    var message: String
    var severity = CodeProblem.Severity.error
}

@MainActor
protocol CodeChecker: AnyObject {
    /// All that is wrong in the text, or nil when that cannot be told.
    func check(_ text: String) async -> [CodeFinding]?
}

/// Has the language check an editor's text after a pause in typing, and marks
/// what it finds. A mark stays, and moves with the text, until the next check.
@MainActor
final class CodeChecking {
    static let source = "check"

    /// How long nothing is typed before the text is checked.
    var pause = Duration.milliseconds(500)
    private weak var view: CodeTextView?
    /// What was last checked, or is going to be.
    private var asked: (checker: ObjectIdentifier, version: Int)?
    private(set) var task: Task<Void, Never>?

    init(_ view: CodeTextView) { self.view = view }

    /// The text or its language may be another.
    func update() {
        guard let view else { return }
        guard let checker = view.language?.checker else {
            guard asked != nil else { return }
            task?.cancel()
            asked = nil
            return view.setProblems([], from: Self.source)
        }
        let version = view.version
        guard asked?.version != version || asked?.checker != ObjectIdentifier(checker) else { return }
        asked = (ObjectIdentifier(checker), version)
        task?.cancel()
        task = Task { [weak self, pause] in
            try? await Task.sleep(for: pause)
            guard !Task.isCancelled, let text = self?.view?.string else { return }
            let found = (await checker.check(text) ?? []).map {
                CodeProblem(range: $0.range, message: $0.message, severity: $0.severity, version: version, movesWithText: true)
            }
            // One for an older text is dropped by its version too.
            guard !Task.isCancelled else { return }
            self?.view?.setProblems(found, from: Self.source)
        }
    }
}
