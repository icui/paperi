import ApplicationServices
import CoreGraphics
import Testing
import PaperiCore
@testable import PaperiPlatform

@MainActor struct LiveReconciliationTests {
    @Test func menuSearchFocusDoesNotRaiseDocumentWindow() {
        #expect(!LiveReconciliation.shouldRecoverWindowFocus(focusedWindow: nil, hasFocusedControl: true))
        #expect(LiveReconciliation.shouldRecoverWindowFocus(focusedWindow: nil, hasFocusedControl: false))
        #expect(!LiveReconciliation.shouldRecoverWindowFocus(focusedWindow: 42, hasFocusedControl: false))
        #expect(!LiveReconciliation.shouldRecoverWindowFocus(focusedWindow: 42, hasFocusedControl: true))
    }

    @Test func recoverySurvivesSlowActivation() {
        for result: AXError in [.cannotComplete, .failure, .noValue, .success] {
            #expect(LiveReconciliation.shouldRaiseAfterPlacement(
                target: 42, result: result, focusedWindow: nil, mouseDown: false, stillFrontmost: true))
        }
    }

    @Test func recoveryRespectsNewWindowSelection() {
        #expect(LiveReconciliation.shouldRaiseAfterPlacement(
            target: 42, result: .success, focusedWindow: 42, mouseDown: false, stillFrontmost: true))
        #expect(!LiveReconciliation.shouldRaiseAfterPlacement(
            target: 42, result: .success, focusedWindow: 43, mouseDown: false, stillFrontmost: true))
    }

    @Test func clickOrAppSwitchCancelsRecoveryEvenOnTimeout() {
        #expect(!LiveReconciliation.shouldRaiseAfterPlacement(
            target: 42, result: .cannotComplete, focusedWindow: nil, mouseDown: true, stillFrontmost: true))
        #expect(!LiveReconciliation.shouldRaiseAfterPlacement(
            target: 42, result: .cannotComplete, focusedWindow: nil, mouseDown: false, stillFrontmost: false))
    }

    @Test func lateMinimizeDoesNotCancelSurvivorReflow() {
        #expect(!LiveReconciliation.presentationInterruptsMotion(isMinimize: true, managedOwner: true, affectsStrip: false))
        #expect(LiveReconciliation.presentationInterruptsMotion(isMinimize: true, managedOwner: true, affectsStrip: true))
        #expect(LiveReconciliation.presentationInterruptsMotion(isMinimize: true, managedOwner: true, affectsStrip: nil))
        #expect(LiveReconciliation.presentationInterruptsMotion(isMinimize: false, managedOwner: true, affectsStrip: false))
        #expect(!LiveReconciliation.presentationInterruptsMotion(isMinimize: false, managedOwner: false, affectsStrip: false))
    }

    @Test func removalAnimationSurvivesRefreshesWhileMouseIsHeld() {
        let before = Layout(columns: [Column(slots: [Slot(id: "1", members: [1], activeMember: 1)], width: 400)], focused: "1")
        var pending = PendingReflows()
        pending.record(spaces: [1, 2], layouts: [1: before, 2: before])
        // A subsequent survey already sees the removal. It must not erase
        // the baseline needed to animate when the button is released.
        pending.record(spaces: [1], layouts: [1: Layout()])
        #expect(pending.layouts[1] == before)
        pending.complete(spaces: [1])
        #expect(pending.layouts[1] == nil)
        #expect(pending.layouts[2] == before)
        pending.complete(spaces: [2])
        #expect(pending.layouts.isEmpty)
    }

    @Test func snapshotDepthKeepsNearestEdgesAboveParkedWindows() {
        let canvas = Rect(x: 10, y: 0, width: 1000, height: 800)
        func depth(_ x: Double, width: Double = 500) -> Double {
            LiveReconciliation.snapshotDepth(Rect(x: x, y: 0, width: width, height: 800), canvas: canvas)
        }
        #expect(depth(-489) > depth(-499))
        #expect(depth(1009) > depth(1019))
        #expect(depth(1000) > depth(1009))
        #expect(depth(-480) > depth(-489))
        // Width must not let a farther parked column cover its neighbour.
        #expect(depth(-989, width: 1000) == depth(-489))
        // Order follows motion on both sides, with no visibility cutoff.
        for step in 0...10 {
            #expect(depth(1009 - Double(step)) > depth(1019))
            #expect(depth(-489 + Double(step)) > depth(-499))
        }
    }

    @Test func trailingCloseAlignsNeighborRightOnlyWithColumnToItsLeft() {
        let canvas = Rect(x: 10, y: 30, width: 1000, height: 800)
        let columns = (1...4).map { id in
            Column(slots: [Slot(id: "\(id)", members: [UInt32(id)], activeMember: UInt32(id))], width: 400)
        }
        let previous = Layout(columns: columns, focused: "4", offset: -816)
        let current = Layout(columns: Array(columns.prefix(3)), focused: "3", offset: -816)
        let offset = LiveReconciliation.offsetAfterTrailingClose(previous: previous, current: current, canvas: canvas, gap: 8)
        #expect(offset == -216)
        var aligned = current
        aligned.offset = offset!
        #expect((try? aligned.reveal(in: canvas, gap: 8)) == false)
        #expect(LiveReconciliation.offsetAfterTrailingClose(
            previous: Layout(columns: Array(columns.prefix(2)), focused: "2"),
            current: Layout(columns: [columns[0]], focused: "1"), canvas: canvas, gap: 8) == nil)
        #expect(LiveReconciliation.offsetAfterTrailingClose(
            previous: previous, current: previous, canvas: canvas, gap: 8) == nil)
        #expect(LiveReconciliation.offsetAfterTrailingClose(
            previous: Layout(columns: columns, focused: "2"), current: current, canvas: canvas, gap: 8) == nil)
        // Removing one row of a stack leaves the trailing column in place.
        var stacked = previous
        stacked.columns[3].slots.append(Slot(id: "5", members: [5], activeMember: 5))
        stacked.columns[3].weights.append(1)
        var survivingStack = stacked
        survivingStack.columns[3].slots.removeFirst()
        survivingStack.columns[3].weights.removeFirst()
        survivingStack.focused = "5"
        #expect(LiveReconciliation.offsetAfterTrailingClose(previous: stacked,
            current: survivingStack, canvas: canvas, gap: 8) == nil)
    }

    @Test func longStripCapturesOnlyWindowsThatCanEnterView() {
        let canvas = Rect(x: 8, y: 38, width: 1424, height: 886)
        var starts: [UInt32: Rect] = [:]
        var ends: [UInt32: Rect] = [:]
        // A 30-window strip, most parked at the right edge of the screen.
        for id in UInt32(1)...30 {
            starts[id] = Rect(x: 1439, y: 38, width: 1000, height: 886)
            ends[id] = starts[id]
        }
        starts[1] = Rect(x: 8, y: 38, width: 1000, height: 886)
        ends[1] = Rect(x: -999, y: 38, width: 1000, height: 886)
        ends[2] = Rect(x: 8, y: 38, width: 1000, height: 886)
        #expect(LiveReconciliation.swipeCaptureIDs(starts: starts, destinations: [ends], canvas: canvas) == [1, 2])
    }

    @Test func capturesWindowsCrossingCanvasBetweenOffscreenEndpoints() {
        let canvas = Rect(x: 0, y: 0, width: 1000, height: 800)
        let starts: [UInt32: Rect] = [1: Rect(x: -600, y: 0, width: 500, height: 800)]
        let ends: [UInt32: Rect] = [1: Rect(x: 1100, y: 0, width: 500, height: 800)]
        #expect(LiveReconciliation.swipeCaptureIDs(starts: starts, destinations: [ends], canvas: canvas) == [1])
    }

    @Test func animationAcceptsTerminalRoundingButRejectsResizing() {
        let target = Rect(x: 8, y: 38, width: 720, height: 886)
        #expect(LiveReconciliation.animationSizeMatches(Rect(x: 1439, y: 38, width: 720, height: 889), target))
        #expect(!LiveReconciliation.animationSizeMatches(Rect(x: 8, y: 38, width: 720, height: 900), target))
        #expect(!LiveReconciliation.animationSizeMatches(Rect(x: 8, y: 38, width: 730, height: 886), target))
    }

    @Test func edgeBounceReturnsToLayoutWithoutResizing() {
        let frame = Rect(x: 100, y: 40, width: 700, height: 800)
        for direction in [Direction.left, .right, .up, .down] {
            #expect(LiveReconciliation.edgeBounce(frame, toward: direction, progress: 0) == frame)
            #expect(LiveReconciliation.edgeBounce(frame, toward: direction, progress: 1) == frame)
            let peak = LiveReconciliation.edgeBounce(frame, toward: direction, progress: 0.5)
            #expect(peak.width == frame.width && peak.height == frame.height)
            switch direction {
            case .left: #expect(peak.x == 124 && peak.y == 40)
            case .right: #expect(peak.x == 76 && peak.y == 40)
            case .up: #expect(peak.x == 100 && peak.y == 64)
            case .down: #expect(peak.x == 100 && peak.y == 16)
            }
        }
    }

    @Test func bouncingStripPreservesWindowSpacingAndIsBounded() {
        let left = Rect(x: 8, y: 40, width: 600, height: 800)
        let right = Rect(x: 616, y: 40, width: 800, height: 800)
        for progress in [0.0, 0.1, 0.25, 0.5, 0.75, 0.9, 1.0] {
            let a = LiveReconciliation.edgeBounce(left, toward: .right, progress: progress)
            let b = LiveReconciliation.edgeBounce(right, toward: .right, progress: progress)
            #expect(abs((b.x - a.x) - (right.x - left.x)) < 0.001)
            #expect(a.x <= left.x && a.x >= left.x - 24)
        }
    }

    @Test func swipeInterpolationClampsAndPreservesSizes() {
        let start = Rect(x: -200, y: 40, width: 500, height: 700)
        let end = Rect(x: 300, y: 60, width: 800, height: 900)
        #expect(LiveReconciliation.interpolate([1: start], [1: end], progress: 0.5)[1]
                == Rect(x: 50, y: 50, width: 500, height: 700))
        #expect(LiveReconciliation.interpolate([1: start], [1: end], progress: -3)[1] == start)
        #expect(LiveReconciliation.interpolate([1: start], [1: end], progress: .nan)[1] == start)
        #expect(LiveReconciliation.interpolate([1: start], [:], progress: 1)[1] == start)
        #expect(LiveReconciliation.interpolate([1: start], [1: end], progress: 3)[1]?.x == 300)
    }

    @Test func swipeInterpolationMovesEveryImageAtTheStripSpeed() {
        // Strip scrolls 600 pt left. Window 2 leaves view into the left tuck;
        // window 3 enters from the right tuck; window 4 stays tucked.
        let canvas = Rect(x: 0, y: 0, width: 1000, height: 800)
        let starts: [UInt32: Rect] = [1: Rect(x: 700, y: 0, width: 500, height: 800),
                                      2: Rect(x: 100, y: 0, width: 300, height: 800),
                                      3: Rect(x: 999, y: 0, width: 500, height: 800),
                                      4: Rect(x: -499, y: 0, width: 500, height: 800)]
        let ends: [UInt32: Rect] = [1: Rect(x: 100, y: 0, width: 500, height: 800),
                                    2: Rect(x: -299, y: 0, width: 300, height: 800),
                                    3: Rect(x: 600, y: 0, width: 500, height: 800),
                                    4: Rect(x: -499, y: 0, width: 500, height: 800)]
        var previous = starts
        for step in 1...10 {
            let frames = LiveReconciliation.interpolate(starts, ends, progress: Double(step) / 10, canvas: canvas)
            for (wid, frame) in frames {
                let moved = previous[wid]!.x - frame.x
                // No image ever outruns the strip (60 pt per step) or moves backwards.
                #expect(moved >= -0.001 && moved <= 60.001)
            }
            previous = frames
        }
        #expect(previous == ends)
        // Leaving: moves with the strip from the start, then holds at the tuck.
        let half = LiveReconciliation.interpolate(starts, ends, progress: 0.5, canvas: canvas)
        #expect(abs(half[1]!.x - 400) < 0.001 && abs(half[2]!.x - -200) < 0.001)
        // Entering: holds at the tuck, then moves with the strip into place.
        #expect(abs(half[3]!.x - 900) < 0.001 && half[4]?.x == -499)
        #expect(LiveReconciliation.interpolate(starts, ends, progress: 0.3, canvas: canvas)[3]?.x == 999)
        let late = LiveReconciliation.interpolate(starts, ends, progress: 0.9, canvas: canvas)
        #expect(abs((late[3]!.x - ends[3]!.x) - (late[1]!.x - ends[1]!.x)) < 0.001)
    }

    @Test func handoffNeedsCompleteStableObservationsAndReportsClamping() {
        let target = Rect(x: -500, y: 40, width: 600, height: 700)
        let actual = Rect(x: -490, y: 40, width: 600, height: 700)
        #expect(!LiveReconciliation.handoff(previous: [:], current: [1: actual], targets: [1: target]).settled)
        let result = LiveReconciliation.handoff(previous: [1: actual], current: [1: actual], targets: [1: target])
        #expect(result.settled)
        #expect(result.landing[1] == actual)
        #expect(result.maxDeviation == 10)
        #expect(!LiveReconciliation.handoff(previous: [1: actual], current: [:], targets: [1: target]).settled)
        var resized = actual; resized.width += 10
        #expect(!LiveReconciliation.handoff(previous: [1: actual], current: [1: resized], targets: [1: target]).settled)
        // Terminal rounds height to whole text rows; landing keeps the observed size.
        let rounded = Rect(x: -500, y: 40, width: 600, height: 703)
        let roundedResult = LiveReconciliation.handoff(previous: [1: rounded], current: [1: rounded], targets: [1: target])
        #expect(roundedResult.settled)
        #expect(roundedResult.landing[1] == rounded)
        #expect(roundedResult.maxDeviation == 0)
    }

    @Test func swipeCommandRejectsInvalidTravelAndVerticalDirections() {
        #expect(LiveCommand.validate(["swipe", "right"]) == nil)
        #expect(LiveCommand.validate(["swipe", "left", "0.3"]) == nil)
        #expect(LiveCommand.validate(["swipe", "up"]) == nil)
        #expect(LiveCommand.validate(["swipe", "down", "0.6"]) == nil)
        for args in [["swipe"], ["swipe", "sideways"], ["swipe", "left", "nan"],
                     ["swipe", "right", "0"], ["swipe", "right", "2"]] {
            #expect(LiveCommand.validate(args) != nil)
        }
    }

    let canvas = Rect(x: 8, y: 33, width: 1424, height: 851)
    var eligible: Classification { WindowPolicy.classify(WindowFacts(bundleID: "test", role: "AXWindow",
        subrole: "AXStandardWindow", isRoot: true, movable: true, resizable: true, level: 0)) }

    @Test func focusTargetsIncludeOrdinaryWindowsAndTuckedEdges() throws {
        let layout = Layout(columns: (1...5).map { id in
            Column(slots: [Slot(id: "slot\(id)", members: [UInt32(id)], activeMember: UInt32(id))], width: 600)
        })
        let placements = try layout.placements(in: canvas, gap: 8)
        let targets = LiveReconciliation.focusTargets(placements, canvas: canvas, screenInset: 8)
        let tucked = LiveReconciliation.tuck(LiveReconciliation.edgeItems(placements), canvas: canvas, screenInset: 8)
        #expect(targets.count == placements.count)
        #expect(targets[1] == placements[0].frame)
        #expect(targets[2] == placements[1].frame)
        for placement in placements { #expect(targets[placement.windowID] == (tucked[placement.windowID] ?? placement.frame)) }
        #expect(!tucked.isEmpty)
    }

    @Test func destroyedMembersLeaveContainersInPlace() {
        let slots = [Slot(id: "a", members: [1, 2, 3], activeMember: 2), Slot(id: "b", members: [4], activeMember: 4)]
        #expect(LiveReconciliation.partitions(removing: [2], from: slots) ==
                [.init(members: [1, 3], active: 1), .init(members: [4], active: 4)])
        #expect(LiveReconciliation.partitions(removing: [4], from: slots) == [.init(members: [1, 2, 3], active: 2)])
        #expect(LiveReconciliation.identityPartitions(slots, excluding: [3]) == [.init(members: [4], active: 4)])
    }

    @Test func multiAppSessionKeepsOtherAppsDuringTabReconciliation() throws {
        let coordinator = DisplaySpaceCoordinator(ownerPIDs: [10], displays: [
            DisplaySpaceTopology(displayUUID: "Main", canvas: canvas, spaces: [.init(id: 7, isUserSpace: true)], activeSpaceID: 7)
        ])
        coordinator.addOwner(20)
        #expect(try coordinator.insertSingleton(windowID: 1, ownerPID: 10, spaceID: 7, classification: eligible))
        #expect(try coordinator.insertSingleton(windowID: 2, ownerPID: 20, spaceID: 7, classification: eligible))
        #expect(try !coordinator.insertSingleton(windowID: 3, ownerPID: 30, spaceID: 7, classification: eligible))
        // App 20 grows a native tab (window 5) while app 10's slot is retained by identity.
        let session = coordinator.sessions[7]!
        let others = LiveReconciliation.identityPartitions(session.state.layout.columns.flatMap(\.slots), excluding: [2])
        #expect(try coordinator.reconcileTabs(in: 7, partitions: [.init(members: [2, 5], active: 5)] + others,
                                              destroyed: [], classification: eligible, admitted: [5]))
        #expect(session.state.layout.columns.count == 2)
        #expect(session.slots[5] == session.slots[2])
        #expect(try coordinator.removeContainer(containing: 5, classification: eligible).sorted() == [2, 5])
        #expect(session.state.layout.columns.map { $0.slots[0].members } == [[1]])
        #expect(coordinator.spaceForWindow[2] == nil)
    }

    /// An app activated to show its first window focuses that window before
    /// Paperi manages it: interaction is suppressed, yet the window is admitted
    /// (and so logged, journaled and auto-stacked).
    @Test func admissionUnderForeignFocusStillReportsAdmitted() throws {
        let coordinator = DisplaySpaceCoordinator(ownerPIDs: [10], displays: [
            DisplaySpaceTopology(displayUUID: "Main", canvas: canvas, spaces: [.init(id: 7, isUserSpace: true)], activeSpaceID: 7)
        ])
        coordinator.addOwner(20)
        #expect(try coordinator.insertSingleton(windowID: 1, ownerPID: 10, spaceID: 7, classification: eligible))
        let session = coordinator.sessions[7]!
        try session.focus(windowID: nil, ownerPID: nil, classification: WindowPolicy.classify(WindowFacts(bundleID: "foreign")),
                          ticket: session.ticket)
        #expect(session.state.interactionSuppressed)
        #expect(try coordinator.insertSingleton(windowID: 2, ownerPID: 20, spaceID: 7, classification: eligible))
        #expect(coordinator.spaceForWindow[2] == 7)
        #expect(try !coordinator.insertSingleton(windowID: 2, ownerPID: 20, spaceID: 7, classification: eligible))
        #expect(try coordinator.admitTabs(members: [3, 4], active: 3, ownerPID: 20, spaceID: 7, classification: eligible))
        #expect(coordinator.spaceForWindow[4] == 7)
        #expect(session.state.layout.columns.count == 3)
    }

    @Test func displayUpdatesKeepLayoutAndAdoptCanvas() throws {
        let display = DisplaySpaceTopology(displayUUID: "Main", canvas: canvas, spaces: [.init(id: 7, isUserSpace: true)], activeSpaceID: 7)
        let coordinator = DisplaySpaceCoordinator(ownerPIDs: [10], displays: [display])
        try coordinator.insertSingleton(windowID: 1, ownerPID: 10, spaceID: 7, classification: eligible)
        let wider = Rect(x: 8, y: 33, width: 2000, height: 1000)
        coordinator.updateDisplays([DisplaySpaceTopology(displayUUID: "Main", canvas: wider,
            spaces: [.init(id: 7, isUserSpace: true), .init(id: 9, isUserSpace: true)], activeSpaceID: 9)])
        #expect(coordinator.sessions[7]?.canvas == wider)
        #expect(coordinator.sessions[7]?.slots[1] != nil)
        #expect(coordinator.sessions[9] != nil)
    }

    @Test func fitKeepsAWindowInsideTheCanvas() {
        let canvas = Rect(x: 115, y: -761, width: 1264, height: 753)
        #expect(LiveReconciliation.fit(Rect(x: -2512, y: 39, width: 1408, height: 886), into: canvas)
                == Rect(x: 115, y: -761, width: 1264, height: 753))
        let inside = Rect(x: 200, y: -700, width: 600, height: 500)
        #expect(LiveReconciliation.fit(inside, into: canvas) == inside)
    }

    @Test func edgeGroupsListColumnsPastEachEdgeNearestFirst() {
        let canvas = Rect(x: 8, y: 38, width: 1424, height: 886)
        func p(_ id: UInt32, _ x: Double, _ w: Double) -> LiveReconciliation.EdgeItem {
            (id, Rect(x: x, y: 38, width: w, height: 886), x)
        }
        let placements = [p(1, -1399, 1408), p(2, -1044, 1248), p(3, 212, 1212), p(4, 1264, 1212), p(5, 1431, 1408)]
        #expect(LiveReconciliation.edgeGroups(placements, canvas: canvas) == [[[2], [1]], [[4], [5]]])
        // A single column past an edge overlaps nothing.
        #expect(LiveReconciliation.edgeGroups([p(3, 212, 1212), p(4, 1264, 1212)], canvas: canvas).isEmpty)
    }

    @Test func columnsBeyondTheNearestArePushedToTheScreenEdge() {
        let canvas = Rect(x: 8, y: 38, width: 1424, height: 886)
        let frames: [LiveReconciliation.EdgeItem] = [
            (1, Rect(x: -1399, y: 38, width: 1408, height: 886), 1),   // left sliver behind the peek
            (2, Rect(x: -1044, y: 38, width: 1248, height: 886), 2),   // left peek (nearest)
            (3, Rect(x: 212, y: 38, width: 1212, height: 886), 3),     // focused
            (4, Rect(x: 1431, y: 38, width: 1408, height: 886), 4),    // right sliver (alone)
        ]
        let tucked = LiveReconciliation.tuck(frames, canvas: canvas, screenInset: 8)
        #expect(tucked == [1: Rect(x: 0 - 1408 + 1, y: 38, width: 1408, height: 886)])
        let right = LiveReconciliation.tuck([(5, Rect(x: 1264, y: 38, width: 1212, height: 886), 5),
                                             (6, Rect(x: 1431, y: 38, width: 1408, height: 886), 6)],
                                            canvas: canvas, screenInset: 8)
        #expect(right == [6: Rect(x: 1439, y: 38, width: 1408, height: 886)])
    }

    @Test func aStackedColumnPastAnEdgeKeepsAllItsWindows() throws {
        // The peeking column on the right is stacked; both its windows stay
        // in it, and only the column beyond it is tucked.
        let slot = { (id: UInt32) in Slot(id: "slot\(id)", members: [id], activeMember: id) }
        let layout = Layout(columns: [Column(slots: [slot(1)], width: 1000),
                                      Column(slots: [slot(2), slot(3)], width: 600),
                                      Column(slots: [slot(4)], width: 600)], focused: "slot1")
        let placements = try layout.placements(in: canvas, gap: 8)
        #expect(LiveReconciliation.edgeGroups(LiveReconciliation.edgeItems(placements), canvas: canvas) == [[[2, 3], [4]]])
        let targets = LiveReconciliation.focusTargets(placements, canvas: canvas, screenInset: 8)
        let frames = Dictionary(uniqueKeysWithValues: placements.map { ($0.windowID, $0.frame) })
        #expect(targets[2] == frames[2])
        #expect(targets[3] == frames[3])
        #expect(targets[4]?.x == canvas.x + canvas.width + 8 - 1)
    }

    @Test func columnsClampedAtTheSameEdgeStayDistinct() {
        // Two columns clamped to the same sliver x are still two columns.
        let canvas = Rect(x: 8, y: 38, width: 1424, height: 886)
        let items: [LiveReconciliation.EdgeItem] = [
            (1, Rect(x: 1431, y: 38, width: 600, height: 886), 2000),
            (2, Rect(x: 1431, y: 38, width: 600, height: 886), 2608),
        ]
        #expect(LiveReconciliation.edgeGroups(items, canvas: canvas) == [[[1], [2]]])
    }
}
