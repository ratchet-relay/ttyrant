import Testing
import TTYrantKit
@testable import TTYrantUI

@Suite struct WorkspaceTileTests {
    @Test func aTileWithNoSymbolShowsTheWorkspacesNumberOrFirstLetter() {
        #expect(WorkspaceTile.mark(of: "Workspace 1") == "1")
        #expect(WorkspaceTile.mark(of: "Workspace 12") == "12")
        #expect(WorkspaceTile.mark(of: "ratchet server") == "R")
        #expect(WorkspaceTile.mark(of: "~/projects") == "P")
        #expect(WorkspaceTile.mark(of: "Workspace") == "W")
        #expect(WorkspaceTile.mark(of: "") == "•")
    }
}

@Suite struct PanelTitleTests {
    @Test func aPathIsWrittenFromHome() {
        #expect(TerminalWindowController.fromHome("/Users/w", home: "/Users/w") == "~")
        #expect(TerminalWindowController.fromHome("/Users/w/projects/x", home: "/Users/w") == "~/projects/x")
        #expect(TerminalWindowController.fromHome("/Users/wfitch", home: "/Users/w") == "/Users/wfitch")
        #expect(TerminalWindowController.fromHome("/tmp", home: "/Users/w") == "/tmp")
    }
}

@MainActor @Suite struct WorkspaceActivityTests {
    private func line(_ item: WorkspacesPanelModel.Item) -> String { String(Summary.activity(of: item).characters) }

    @Test func saysWhatGoesOnTheMostPressingFirst() {
        var item = WorkspacesPanelModel.Item(id: WorkspaceID(), title: "w")
        item.working = 2
        item.blocked = 1
        item.programs = ["ssh", "npm", "vim", "top"]
        #expect(line(item) == "Claude needs you · 2 Claudes working · running ssh, npm, vim +1")
        item = WorkspacesPanelModel.Item(id: WorkspaceID(), title: "w")
        item.done = 1
        #expect(line(item) == "Claude finished")
    }

    @Test func sshSaysItsHosts() {
        var item = WorkspacesPanelModel.Item(id: WorkspaceID(), title: "w")
        item.hosts = ["prod-db-1"]
        #expect(line(item) == "ssh prod-db-1")
        item.programs = ["vim"]
        item.hosts = ["a", "b", "c", "d"]
        #expect(line(item) == "running vim · ssh a, b, c +1")
    }

    @Test func withNothingGoingOnItSaysSoTheSameWayEachTime() {
        let item = WorkspacesPanelModel.Item(id: WorkspaceID(), title: "w")
        #expect(Summary.quiet.contains(line(item)))
        #expect(line(item) == line(item))
    }
}
