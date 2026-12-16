import Testing
@testable import PaperiPlatform

struct NeighbourRaiseTests {
    // Window 4 is parked. Windows 1 and 2 belong to the same app.
    private func raises(_ order: [UInt32]) -> [UInt32] {
        LiveManager.neighbourRaises(order: order, target: 1, pid: 10,
                                    neighbours: [2, 3], owners: [1: 10, 2: 10, 3: 20, 4: 30])
    }

    @Test func neverRaisesSiblingOrReassertsTarget() {
        #expect(raises([1, 4, 2, 3]) == [3])
        #expect(raises([1, 3, 4, 2]).isEmpty)
    }

    @Test func abandonsRepairWhenAnotherWindowWinsFocus() {
        #expect(raises([2, 1, 4, 3]).isEmpty)
        #expect(raises([3, 1, 4, 2]).isEmpty)
    }

    @Test func leavesCorrectStackAlone() {
        #expect(raises([1, 2, 3, 4]).isEmpty)
        #expect(raises([1, 2, 3]).isEmpty)
    }
}
