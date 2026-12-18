import ApplicationServices
import Testing
import PaperiCore
@testable import PaperiPlatform

@MainActor
struct WindowCacheTests {
    @Test func managedWindowSurvivesPruningUntilRemoval() throws {
        let manager = LiveManager(options: .init())
        let canvas = Rect(x: 0, y: 0, width: 1200, height: 800)
        manager.coordinator.updateDisplays([DisplaySpaceTopology(displayUUID: "D1", canvas: canvas,
            spaces: [.init(id: 1, isUserSpace: true)], activeSpaceID: 1)])
        manager.coordinator.addOwner(10)
        let inserted = try manager.coordinator.insertSingleton(windowID: 1, ownerPID: 10, spaceID: 1,
            classification: LiveManager.tiled)
        try #require(inserted)
        manager.pidForWindow[1] = 10
        manager.references[1] = AXUIElementCreateSystemWide()
        manager.displaced[1] = canvas

        manager.pruneWindowCache(levels: [:], livePIDs: [10])
        #expect(manager.pidForWindow[1] == 10)
        #expect(manager.references[1] != nil)
        #expect(manager.displaced[1] == canvas)

        manager.removeMembers([1])
        #expect(manager.pidForWindow[1] == nil)
        #expect(manager.references[1] == nil)
        #expect(manager.displaced[1] == nil)
    }

    @Test func pruningDropsTransientWindowsAcrossRepeatedCalls() {
        let manager = LiveManager(options: .init())
        let element = AXUIElementCreateSystemWide()
        manager.minimizes.minimizeNotified(2)
        manager.pidForWindow = [1: 10, 2: 10, 3: 20]
        manager.references = [1: element, 2: element, 3: element]
        for id in UInt32(4)...500 {
            manager.pidForWindow[id] = 10
            manager.references[id] = element
            manager.pruneWindowCache(levels: [1: 0, 3: 0], livePIDs: [10])
        }
        #expect(manager.pidForWindow == [1: 10, 2: 10])
        #expect(Set(manager.references.keys) == [1, 2])
        manager.minimizes.forget(2)
        manager.pruneWindowCache(levels: [1: 0], livePIDs: [10])
        #expect(manager.references[2] == nil)
        #expect(manager.pidForWindow[2] == nil)
    }
}
