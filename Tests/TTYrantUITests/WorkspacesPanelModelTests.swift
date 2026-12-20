import CoreGraphics
import Testing
import TTYrantKit
@testable import TTYrantUI

@MainActor struct WorkspacesPanelModelTests {
    private func model() -> (WorkspacesPanelModel, [WorkspaceID]) {
        let model = WorkspacesPanelModel()
        let ids = [WorkspaceID(), WorkspaceID(), WorkspaceID()]
        model.items = ids.enumerated().map { .init(id: $1, title: "W\($0)") }
        // Three sections stacked 50 points tall from y = 40.
        for (index, id) in ids.enumerated() {
            model.sectionFrames[id] = CGRect(x: 8, y: 40 + CGFloat(index) * 50, width: 240, height: 50)
        }
        return (model, ids)
    }

    @Test func aPointFindsTheWorkspaceWhosePartHoldsIt() {
        let (model, ids) = model()
        #expect(model.workspace(at: CGPoint(x: 20, y: 45)) == ids[0])
        #expect(model.workspace(at: CGPoint(x: 20, y: 185)) == ids[2])
        #expect(model.workspace(at: CGPoint(x: 20, y: 20)) == nil)
        #expect(model.workspace(at: CGPoint(x: 20, y: 400)) == nil)
    }

    @Test func aDraggedWorkspaceLandsBetweenTheMiddlesOfTheOthers() {
        let (model, ids) = model()
        #expect(model.insertionIndex(forWorkspaceAt: 0, moving: ids[2]) == 0)
        #expect(model.insertionIndex(forWorkspaceAt: 80, moving: ids[2]) == 1)
        #expect(model.insertionIndex(forWorkspaceAt: 500, moving: ids[0]) == 2)
        // Held over its own place, the first stays first.
        #expect(model.insertionIndex(forWorkspaceAt: 60, moving: ids[0]) == 0)
    }
}
