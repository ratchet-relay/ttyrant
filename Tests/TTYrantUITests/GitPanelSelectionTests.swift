import Foundation
import Testing
@testable import TTYrantKit
@testable import TTYrantUI

@MainActor @Suite struct GitPanelSelectionTests {
    /// A panel with one staged file and three changed ones.
    private func panel() -> GitPanelModel {
        var status = GitStatus(root: "/repo", porcelain: Data())
        status.files = ["s.txt", "a.txt", "b.txt", "c.txt"].map { path in
            var file = GitFile(path: path)
            if path == "s.txt" { file.staged = .modified } else { file.unstaged = .modified }
            return file
        }
        let model = GitPanelModel()
        model.status = status
        return model
    }

    private func row(_ path: String, staged: Bool = false) -> GitRow { GitRow(path: path, staged: staged) }

    @Test func aPlainClickPicksOneRowAndShowsIt() {
        let model = panel()
        #expect(model.click(row("a.txt"), command: false, shift: false))
        #expect(model.selection == [row("a.txt")])
        #expect(model.files(actedOnFrom: row("a.txt")).map(\.path) == ["a.txt"])
        #expect(model.click(row("b.txt"), command: false, shift: false))
        #expect(model.selection == [row("b.txt")])
    }

    @Test func commandAddsAndTakesOutAndShiftPicksARange() {
        let model = panel()
        _ = model.click(row("a.txt"), command: false, shift: false)
        #expect(!model.click(row("c.txt"), command: true, shift: false))
        #expect(model.selection == [row("a.txt"), row("c.txt")])
        #expect(model.files(actedOnFrom: row("c.txt")).map(\.path) == ["a.txt", "c.txt"])
        // A row outside the picked ones acts for itself.
        #expect(model.files(actedOnFrom: row("b.txt")).map(\.path) == ["b.txt"])
        _ = model.click(row("c.txt"), command: true, shift: false)
        #expect(model.selection == [row("a.txt")])

        _ = model.click(row("a.txt"), command: false, shift: false)
        #expect(!model.click(row("c.txt"), command: false, shift: true))
        #expect(model.selection == [row("a.txt"), row("b.txt"), row("c.txt")])
    }

    @Test func aButtonActsOnlyOnItsOwnSideAndOnRowsStillThere() {
        let model = panel()
        // From the staged row down to the last changed one.
        _ = model.click(row("s.txt", staged: true), command: false, shift: false)
        _ = model.click(row("c.txt"), command: false, shift: true)
        #expect(model.selection.count == 4)
        #expect(model.files(actedOnFrom: row("s.txt", staged: true)).map(\.path) == ["s.txt"])
        #expect(model.files(actedOnFrom: row("b.txt")).map(\.path) == ["a.txt", "b.txt", "c.txt"])

        // A file that has since been committed is not staged again.
        model.status?.files.removeAll { $0.path == "c.txt" }
        #expect(model.files(actedOnFrom: row("b.txt")).map(\.path) == ["a.txt", "b.txt"])
    }
}

@MainActor @Suite struct GitPanelKeyboardTests {
    private func panel() -> GitPanelModel {
        var status = GitStatus(root: "/repo", porcelain: Data())
        status.files = ["s.txt", "a.txt", "b.txt", "c.txt"].map { path in
            var file = GitFile(path: path)
            if path == "s.txt" { file.staged = .modified } else { file.unstaged = .modified }
            return file
        }
        let model = GitPanelModel()
        model.status = status
        return model
    }

    private func row(_ path: String, staged: Bool = false) -> GitRow { GitRow(path: path, staged: staged) }

    @Test func arrowsStartAtAnEndAndStopAtTheEdges() {
        let model = panel()
        #expect(model.move(by: 1, extending: false) == row("s.txt", staged: true))
        #expect(model.move(by: -1, extending: false) == row("s.txt", staged: true))
        let other = panel()
        #expect(other.move(by: -1, extending: false) == row("c.txt"))
        #expect(other.move(by: 1, extending: false) == row("c.txt"))
        #expect(other.selection == [row("c.txt")])
    }

    @Test func arrowsFollowAClickAndShiftGrowsThePick() {
        let model = panel()
        _ = model.click(row("a.txt"), command: false, shift: false)
        #expect(model.move(by: 1, extending: false) == row("b.txt"))
        #expect(model.move(by: 1, extending: true) == nil)
        #expect(model.selection == [row("b.txt"), row("c.txt")])
        #expect(model.move(by: -1, extending: true) == nil)
        #expect(model.move(by: -1, extending: true) == nil)
        #expect(model.selection == [row("a.txt"), row("b.txt")])
        #expect(model.filesAtCursor?.files.map(\.path) == ["a.txt", "b.txt"])
        #expect(model.filesAtCursor?.staged == false)
    }

    @Test func theKeyboardActsOnTheCursorsSideOnly() {
        let model = panel()
        _ = model.click(row("s.txt", staged: true), command: false, shift: false)
        #expect(model.move(by: 1, extending: true) == nil)
        // The pick spans both sides; the cursor is on the unstaged one.
        #expect(model.filesAtCursor?.files.map(\.path) == ["a.txt"])
        #expect(model.filesAtCursor?.staged == false)
    }
}

@MainActor @Suite struct GitPanelKeyPressTests {
    private func panel() -> GitPanelModel {
        var status = GitStatus(root: "/repo", porcelain: Data())
        status.files = ["s.txt", "a.txt"].map { path in
            var file = GitFile(path: path)
            if path == "s.txt" { file.staged = .modified } else { file.unstaged = .modified }
            return file
        }
        let model = GitPanelModel()
        model.status = status
        return model
    }

    @Test func keysShowStageAndDiscard() {
        let model = panel()
        var shown: [String] = [], staged: [String] = [], unstaged: [String] = [], discarded: [String] = []
        model.onShowDiff = { file, _, _ in shown.append(file.path) }
        model.onStage = { staged += $0.map(\.path) }
        model.onUnstage = { unstaged += $0.map(\.path) }
        model.onDiscard = { discarded += $0.map(\.path) }

        #expect(!model.press(.space))
        #expect(model.press(.down))
        #expect(model.press(.down))
        #expect(shown == ["s.txt", "a.txt"])
        // Delete alone does nothing: it needs Command.
        #expect(!model.press(.delete))
        #expect(model.press(.delete, command: true))
        #expect(discarded == ["a.txt"])
        #expect(model.press(.space))
        #expect(staged == ["a.txt"])
        #expect(model.press(.up))
        // A staged change is unstaged, never discarded.
        #expect(!model.press(.delete, command: true))
        #expect(model.press(.space))
        #expect(unstaged == ["s.txt"])

        var returned = 0
        model.onReturnKeyboard = { returned += 1 }
        #expect(model.press(.escape))
        #expect(returned == 1)
    }
}
