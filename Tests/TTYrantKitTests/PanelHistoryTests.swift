import Foundation
import Testing
@testable import TTYrantKit

@Suite struct PanelHistoryTests {
    /// Panels that go where they are told, but for places that are gone.
    private final class Panels {
        var at: [String: String] = [:]
        var gone: Set<String> = []
        var offShow: Set<String> = []
        func go(_ panel: String, _ place: String, _ shown: [DockPlace: String]?) -> PanelStep {
            guard !offShow.contains(panel) else { return .notOnShow }
            guard !gone.contains(place), at[panel] != place else { return .gone }
            at[panel] = place
            return .went
        }
    }

    private func visited(_ places: [(String, String)]) -> (PanelHistory<String>, Panels) {
        var history = PanelHistory<String>()
        let panels = Panels()
        for (panel, place) in places {
            history.visit(place, in: panel)
            panels.at[panel] = place
        }
        return (history, panels)
    }

    private static let rows = ["A", "B", "C", "D", "E"].map { ("tree", $0) }

    @Test func goesBackToTheFirstPlaceAndForwardAgain() {
        var (history, panels) = visited(Self.rows)
        var seen: [String?] = []
        while history.goBack(panels.go) { seen.append(panels.at["tree"]) }
        #expect(seen == ["D", "C", "B", "A"])
        #expect(!history.canGoBack && history.canGoForward)
        seen = []
        while history.goForward(panels.go) { seen.append(panels.at["tree"]) }
        #expect(seen == ["B", "C", "D", "E"])
        #expect(history.canGoBack && !history.canGoForward)
    }

    /// Five rows, then a ticket over an agent: each press changes something.
    @Test func coversAllPanelsInTheOrderTheyMoved() {
        var (history, panels) = visited([("agent", "detail")] + Self.rows + [("agent", "ticket")])
        var seen: [[String?]] = []
        for _ in 0..<4 {
            let went = history.goBack(panels.go)
            #expect(went)
            seen.append([panels.at["tree"], panels.at["agent"]])
        }
        #expect(seen == [["E", "detail"], ["D", "detail"], ["C", "detail"], ["B", "detail"]])
        while history.goForward(panels.go) {}
        #expect(panels.at == ["tree": "E", "agent": "ticket"])
    }

    @Test func goingSomewhereNewDropsWhatWasAhead() {
        var (history, panels) = visited(Self.rows)
        for _ in 0..<3 { history.goBack(panels.go) }
        history.visit("F", in: "tree")
        panels.at["tree"] = "F"
        #expect(!history.canGoForward)
        #expect(history.moves.map(\.to) == ["B", "F"])
        history.goBack(panels.go)
        #expect(panels.at["tree"] == "B")
    }

    @Test func goingWhereItIsChangesNothing() {
        var (history, panels) = visited(Self.rows)
        history.goBack(panels.go)
        history.visit("D", in: "tree")
        #expect(history.canGoForward)
        #expect(history.moves.count == 4)
    }

    @Test func passesOverPlacesThatAreGone() {
        var (history, panels) = visited(Self.rows)
        panels.gone = ["C", "D"]
        history.goBack(panels.go)
        #expect(panels.at["tree"] == "B")
        history.goForward(panels.go)
        #expect(panels.at["tree"] == "E")
        panels.gone = ["A", "B", "C", "D"]
        let before = history.position
        let went = history.goBack(panels.go)
        #expect(!went)
        #expect(history.position == before)
    }

    @Test func keepsTheLatestMovesOnly() {
        var history = PanelHistory<Int>()
        for place in 0...(PanelHistory<Int>.limit + 5) { history.visit(place, in: "tree") }
        #expect(history.moves.count == PanelHistory<Int>.limit)
        #expect(history.position == history.moves.count)
        #expect(history.moves.first?.from == 5)
    }

    @Test func theBracketsAreForTheHistoryAndWithControlForPanes() {
        let bindings = Keybindings().bindings
        #expect(bindings[KeyChord("cmd+[")!] == .action(.goBack))
        #expect(bindings[KeyChord("cmd+]")!] == .action(.goForward))
        #expect(bindings[KeyChord("ctrl+cmd+[")!] == .action(.focusPreviousPane))
        #expect(bindings[KeyChord("ctrl+cmd+]")!] == .action(.focusNextPane))
    }

    @Test func aBindingOfTheUsersOwnStays() {
        let bindings = Keybindings(userJSON: Data(#"{"cmd+[": "pane.focusPrevious"}"#.utf8))
        #expect(bindings.bindings[KeyChord("cmd+[")!] == .action(.focusPreviousPane))
        #expect(bindings.chord(for: .goBack) == nil)
    }

    @Test func aMoveStraightBackIsTheLastOneUndone() {
        var history = PanelHistory<String>()
        history.move(from: "detail", to: "ticket", in: "agent")
        history.move(from: "ticket", to: "detail", in: "agent")
        #expect(!history.canGoBack && history.canGoForward)
        // After a move elsewhere it is one of its own.
        history.move(from: "detail", to: "ticket", in: "agent")
        history.visit("A", in: "tree")
        history.visit("B", in: "tree")
        history.move(from: "ticket", to: "detail", in: "agent")
        #expect(history.position == 3 && !history.canGoForward)
        #expect(history.moves.last == .init(panel: "agent", from: "ticket", to: "detail"))
        history.move(from: "detail", to: "detail", in: "agent")
        #expect(history.moves.count == 3)
    }

    /// What is not on show keeps its moves on the side they are on.
    @Test func movesOfWhatIsNotOnShowWait() {
        var (history, panels) = visited([("a", "detail"), ("a", "ticket"), ("b", "detail"), ("b", "ticket")])
        panels.offShow = ["b"]
        history.goBack(panels.go)
        #expect(panels.at == ["a": "detail", "b": "ticket"])
        #expect(history.canGoBack && history.canGoForward)
        let went = history.goBack(panels.go)
        #expect(!went)
        panels.offShow = ["a"]
        history.goBack(panels.go)
        #expect(panels.at["b"] == "detail" && !history.canGoBack)
        // Forward too: the first one waits ahead.
        panels.offShow = ["b"]
        history.goForward(panels.go)
        #expect(panels.at == ["a": "ticket", "b": "detail"])
        #expect(history.canGoBack && history.canGoForward)
        panels.offShow = []
        history.goForward(panels.go)
        #expect(panels.at["b"] == "ticket" && !history.canGoForward)
    }

    @Test func aMoveNotedBehindLeavesWhatIsAhead() {
        var (history, panels) = visited([("a", "1"), ("a", "2"), ("a", "3")])
        history.goBack(panels.go)
        #expect(panels.at["a"] == "2" && history.canGoForward)
        history.noteBehind(from: "x", to: "y", in: "b")
        panels.at["b"] = "y"
        #expect(history.canGoForward && history.moves.count == 3)
        // It is undone first.
        history.goBack(panels.go)
        #expect(panels.at == ["a": "2", "b": "x"])
        history.goForward(panels.go)
        history.goForward(panels.go)
        #expect(panels.at == ["a": "3", "b": "y"] && !history.canGoForward)
        // Nothing is noted of a move that goes nowhere, and the oldest go first.
        history.noteBehind(from: "y", to: "y", in: "b")
        #expect(history.moves.count == 3)
        for index in 0..<PanelHistory<String>.limit { history.noteBehind(from: "\(index)", to: "\(index + 1)", in: "c") }
        #expect(history.moves.count == PanelHistory<String>.limit && history.position == history.moves.count)
    }

    @Test func forgetsTheMovesOfWhatIsGone() {
        var (history, panels) = visited([("a", "1"), ("a", "2"), ("b", "1"), ("b", "2"), ("a", "3")])
        history.goBack(panels.go)
        history.forget { $0.panel == "b" }
        #expect(history.moves.map(\.to) == ["2", "3"] && history.position == 1)
        history.forget { $0.panel == "a" }
        #expect(!history.canGoBack && !history.canGoForward)
    }

    // MARK: The panels on show

    @Test func eachPlaceKeepsThePanelsItWasLeftWith() {
        var history = PanelHistory<String>()
        let agents = [DockPlace(.left): "agents"], tree = [DockPlace(.left): "tree"], both = agents.merging([DockPlace(.left, .lower): "tree"]) { $1 }
        history.visit("A", in: "panes")
        history.visit("B", in: "panes", showing: agents)
        history.visit("C", in: "panes", showing: tree)
        var seen: [PanelHistory<String>.ShownPanels?] = []
        func back(from shown: PanelHistory<String>.ShownPanels) {
            history.leave(showing: shown)
            history.goBack { seen.append($2); return .went }
        }
        func forward(from shown: PanelHistory<String>.ShownPanels) {
            history.leave(showing: shown)
            history.goForward { seen.append($2); return .went }
        }
        back(from: both)
        // B is left with other panels than the first time.
        back(from: [:])
        forward(from: agents)
        forward(from: [:])
        #expect(seen == [tree, agents, [:], both])
    }

    // MARK: Steps, and places that are gone

    @Test func aStepIsUndoneFirstAndKeepsWhatIsAhead() {
        var (history, panels) = visited([("tree", "A"), ("tree", "B"), ("tree", "C")])
        history.goBack(panels.go)
        history.step(to: "X", in: "tree")
        panels.at["tree"] = "X"
        history.goForward(panels.go)
        #expect(panels.at["tree"] == "C" && !history.canGoForward)
        var seen: [String?] = []
        while history.goBack(panels.go) { seen.append(panels.at["tree"]) }
        #expect(seen == ["X", "B", "A"])
        // A step to what was ahead is that move made.
        history.step(to: "B", in: "tree")
        panels.at["tree"] = "B"
        #expect(history.moves.map(\.to) == ["B", "X", "C"] && history.position == 1)
    }

    /// Each of A, B and C gone, with the panel at each of them, and D what shows instead.
    @Test(arguments: ["A", "B", "C"], [0, 1, 2]) func aPlaceGoneLeavesTheOthersInOrder(_ gone: String, _ at: Int) {
        var (history, panels) = visited([("tree", "A"), ("other", "1"), ("tree", "B"), ("other", "2"), ("tree", "C")])
        let places = ["A", "B", "C"]
        while panels.at["tree"] != places[at] { history.goBack(panels.go) }
        let now = places[at] == gone ? "D" : places[at]
        history.forget(placesIn: "tree", nowAt: now) { $0 == gone }
        panels.at["tree"] = now
        #expect(history.place(in: "tree") == now)
        let expected = places.enumerated().compactMap { $1 != gone ? $1 : $0 == at ? "D" : nil }
        while history.goForward(panels.go) {}
        #expect(!history.canGoForward)
        var seen = [panels.at["tree"]]
        while history.goBack(panels.go) {
            if seen.last != panels.at["tree"] { seen.append(panels.at["tree"]) }
        }
        #expect(seen == expected.reversed() && !history.canGoBack)
    }
}
