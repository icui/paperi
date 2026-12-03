import AppKit
import CoreGraphics
import Foundation
import PaperiBridge

/// Decides which app-facing trackpad events to withhold while the swipe
/// gesture's fingers are down, so scrolling, pinching, rotating and page
/// swipes in the focused app do not run alongside a strip swipe.
///
/// A touch sequence is claimed once exactly `fingers` contacts are down and
/// stays claimed until every finger has lifted, so lifting fingers one at a
/// time does not leak a two-finger scroll at the end of a swipe.
///
/// Before swipe motion is established, more than `fingers` contacts belongs to the
/// system (four-finger Spaces/Mission Control swipes, four- and five-finger
/// pinches, delivered to the Dock as these same gesture events). It is
/// released at once and left alone until every finger lifts. Fingers land a
/// few milliseconds apart, so such a gesture briefly passes through exactly
/// `fingers` contacts and is claimed for those frames.
///
/// macOS still emits ordinary phased scroll events while three fingers move,
/// and apps can also drive gestures from raw touch frames, so both are
/// withheld. Paperi's own touch tap sits ahead of this filter and still sees
/// the touch frames. Whatever an app saw begin (scroll, gesture bracket) is
/// allowed to end, so no app is left mid-gesture.
///
/// Finger counts come from the trackpad itself (`fingers(down:)`), not from
/// parsing touch events, so deciding is cheap and never waits on AppKit.
struct AppGestureFilter: Equatable {
    enum Input: Equatable {
        /// Current number of fingers on the trackpad, seconds from the first of
        /// them touching an empty trackpad to the latest landing, and whether
        /// the touch source rejected this sequence (e.g. incoherent palm beside
        /// a two-finger scroll). Never dropped.
        case fingers(down: Int, landingSpread: Double = 0, rejected: Bool = false)
        /// A touch (NSEventTypeGesture) frame.
        case touchFrame
        /// A scroll wheel event. Phases use CGScrollPhase / CGMomentumScrollPhase values.
        case scroll(phase: Int64, momentum: Int64, continuous: Bool)
        /// Magnify, rotate, swipe or smart-magnify.
        case gesture
        /// Begin/end gesture bracket events.
        case gestureBegin
        case gestureEnd
    }

    static let phaseBegan: Int64 = 1
    static let phaseChanged: Int64 = 2
    static let phaseEnded: Int64 = 4
    static let phaseCancelled: Int64 = 8
    static let phaseMayBegin: Int64 = 128
    static let momentumEnd: Int64 = 3

    let fingers: Int
    private(set) var claimed = false
    private var fingersDown = 0
    private var swallowGestureTail = false
    var swipeEstablished = false
    /// More fingers than the swipe uses were down in this sequence.
    private(set) var systemSequence = false
    /// The swipe's fingers came together too slowly or failed coherence (e.g. a
    /// scroll joined by the other hand or a resting palm). Like the touch
    /// source, leave the sequence to apps until every finger lifts.
    private(set) var staggeredSequence = false
    /// Momentum from a scroll that was cut off by a claimed sequence.
    private(set) var swallowMomentum = false
    /// Scroll updates can arrive after the device has reported every finger up.
    private(set) var swallowScrollTail = false
    /// The app has seen a scroll begin without its end.
    private(set) var appScrollOpen = false
    /// The app has seen a begin-gesture without its end.
    private(set) var appGestureOpen = false

    init(fingers: Int) { self.fingers = fingers }

    /// Returns true when the event should be dropped.
    mutating func shouldDrop(_ input: Input) -> Bool {
        switch input {
        case .fingers(let down, let landingSpread, let rejected):
            if fingersDown == 0, down > 0 { swallowGestureTail = false }
            fingersDown = down
            if down == 0 {
                claimed = false
                systemSequence = false
                staggeredSequence = false
            } else if rejected {
                claimed = false
                staggeredSequence = true
                swallowGestureTail = false
                swallowScrollTail = false
                swallowMomentum = false
            } else if down > fingers, !swipeEstablished {
                claimed = false
                systemSequence = true
                swallowGestureTail = false
                swallowScrollTail = false
                swallowMomentum = false
            } else if down == fingers, !claimed, !systemSequence, !staggeredSequence,
                      landingSpread > EventTapTouchSource.swipeLandingSpread {
                staggeredSequence = true
            } else if down == fingers, !claimed, !systemSequence, !staggeredSequence {
                claimed = true
                swallowGestureTail = true
                swallowMomentum = true
                swallowScrollTail = true
            }
            return false

        case .touchFrame:
            return claimed

        case .gesture:
            // Discrete swipe events can be delivered after the last contact lifts.
            // Release this tail only when a new contact sequence starts.
            return claimed || swallowGestureTail

        case .gestureBegin:
            if claimed { return true }
            appGestureOpen = true
            return false

        case .gestureEnd:
            if appGestureOpen {
                appGestureOpen = false
                return false
            }
            return claimed

        case .scroll(let phase, let momentum, let continuous):
            // Mouse wheels are never part of a trackpad gesture.
            // Phased trackpad events can omit the continuous flag. Ordinary
            // unphased mouse-wheel events still pass through.
            guard continuous || phase != 0 || momentum != 0 else { return false }
            if claimed {
                // Let an already-open app scroll close cleanly.
                if appScrollOpen, phase == Self.phaseEnded || phase == Self.phaseCancelled {
                    appScrollOpen = false
                    return false
                }
                return true
            }
            if momentum != 0, swallowMomentum {
                if momentum == Self.momentumEnd {
                    swallowMomentum = false
                }
                return true
            }
            // A late begin after lift still belongs to the claimed swipe.
            // Keep the tail blocked until a new scroll starts with fingers down.
            if fingersDown > 0, phase == Self.phaseBegan || phase == Self.phaseMayBegin {
                swallowMomentum = false
                swallowScrollTail = false
            } else if swallowScrollTail {
                if phase == Self.phaseEnded || phase == Self.phaseCancelled {
                    if appScrollOpen {
                        appScrollOpen = false
                        return false
                    }
                }
                return true
            }
            if phase == Self.phaseBegan || phase == Self.phaseChanged {
                appScrollOpen = true
            } else if phase == Self.phaseEnded || phase == Self.phaseCancelled {
                appScrollOpen = false
            }
            return false
        }
    }
}

/// Independent AppKit counts may lag the device callback around finger landings.
/// Only sustained disagreement is evidence of an unsafe private record layout.
struct FingerCountValidation {
    private var mismatchSince: Double?
    private var mismatches = 0
    private var lastObservation: Double?
    private var agreementSince: Double?
    private(set) var failed = false

    mutating func observe(appKit: Int, device: Int, at time: Double) {
        guard time.isFinite else { return }
        // Sparse samples from unrelated actions are not sustained disagreement.
        if let lastObservation, time < lastObservation || time - lastObservation > 0.15 {
            mismatchSince = nil
            mismatches = 0
            agreementSince = nil
        }
        lastObservation = time
        if appKit == device {
            mismatchSince = nil
            mismatches = 0
            // Idle agreement cannot establish that the contact layout is valid.
            if appKit > 0 {
                if agreementSince == nil { agreementSince = time }
                if time - agreementSince! >= 0.15 { failed = false }
            } else {
                agreementSince = nil
            }
            return
        }
        agreementSince = nil
        if mismatchSince == nil { mismatchSince = time }
        mismatches += 1
        if mismatches >= 4, time - mismatchSince! >= 0.15 { failed = true }
    }
}

/// An active session event tap, serviced on its own thread so a busy main
/// thread never delays scrolling, that withholds app gestures while the
/// swipe gesture's fingers are down. See `AppGestureFilter`.
final class AppGestureBlocker: @unchecked Sendable {
    private let fingers: Int
    private let verbose: Bool
    private let lock = NSLock()
    // Accessed only on the tap thread once started.
    private var validation = FingerCountValidation()
    private var blockingStatus = "unavailable"
    private var establishedSwipe = false
    private var rejectedSequence: UInt64 = 0
    private var filter: AppGestureFilter
    private var machPort: CFMachPort?
    private var runLoop: CFRunLoop?
    private var thread: Thread?
    private var droppedThisSequence = 0

    private static let gestureTypes = GestureEventType.appGestures
    private static let touchType = GestureEventType.touch
    private static let beginGestureType = GestureEventType.begin
    private static let endGestureType = GestureEventType.end

    init(fingers: Int, verbose: Bool) {
        self.fingers = fingers
        self.verbose = verbose
        self.filter = AppGestureFilter(fingers: fingers)
    }

    var status: String {
        lock.lock(); defer { lock.unlock() }
        return blockingStatus
    }

    func validateFingerCount(_ count: Int, at time: Double) {
        lock.lock()
        guard machPort != nil else { lock.unlock(); return }
        let wasFailed = validation.failed
        validation.observe(appKit: count, device: Int(paperi_mt_fingers_down()), at: time)
        let failed = validation.failed
        let port = machPort
        blockingStatus = failed ? "disabled: finger count mismatch" : "active"
        lock.unlock()
        if !failed, wasFailed {
            if let port { CGEvent.tapEnable(tap: port, enable: true) }
            FileHandle.standardError.write(Data("[paperi] app gesture blocking restored: finger counts agree\n".utf8))
        }
        if failed, !wasFailed {
            // Disable immediately; retain the thread/source for normal stop teardown.
            if let port { CGEvent.tapEnable(tap: port, enable: false) }
            FileHandle.standardError.write(Data("[paperi] app gesture blocking disabled: independent finger counts disagree\n".utf8))
        }
    }

    func setSwipeEstablished(_ established: Bool) {
        lock.lock()
        establishedSwipe = established
        lock.unlock()
    }

    func currentSequence() -> UInt64 {
        paperi_mt_sequence()
    }

    /// Releases the claim for a specific touch sequence rejected by the touch
    /// source (e.g. incoherent palm beside a two-finger scroll) so app scrolling
    /// resumes immediately without affecting any later sequence.
    func rejectSequence(_ sequence: UInt64) {
        guard sequence != 0 else { return }
        lock.lock()
        rejectedSequence = sequence
        lock.unlock()
    }

    func start() {
        let trackpads = paperi_mt_start()
        guard trackpads > 0 else {
            if verbose { FileHandle.standardError.write(Data("[paperi] no trackpad finger source; app gestures are not blocked\n".utf8)) }
            return
        }
        let ready = DispatchSemaphore(value: 0)
        let t = Thread { [self] in
            self.runTap(ready: ready)
        }
        t.name = "paperi.app-gesture-blocker"
        t.qualityOfService = .userInteractive
        lock.lock()
        guard thread == nil else { lock.unlock(); return }
        thread = t
        lock.unlock()
        // The tap thread takes `lock` to publish its port, so never wait while holding it.
        t.start()
        ready.wait()
    }

    func stop() {
        lock.lock()
        let port = machPort, loop = runLoop
        machPort = nil; runLoop = nil; thread = nil
        lock.unlock()
        if let port {
            CGEvent.tapEnable(tap: port, enable: false)
            CFMachPortInvalidate(port)
        }
        if let loop { CFRunLoopStop(loop) }
        paperi_mt_stop()
    }

    private func runTap(ready: DispatchSemaphore) {
        var mask = CGEventMask(1) << CGEventMask(CGEventType.scrollWheel.rawValue)
        mask |= CGEventMask(1) << CGEventMask(Self.touchType)
        mask |= CGEventMask(1) << CGEventMask(Self.beginGestureType)
        mask |= CGEventMask(1) << CGEventMask(Self.endGestureType)
        for type in Self.gestureTypes { mask |= CGEventMask(1) << CGEventMask(type) }
        let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, userInfo in
                guard let userInfo else { return Unmanaged.passUnretained(event) }
                let blocker = Unmanaged<AppGestureBlocker>.fromOpaque(userInfo).takeUnretainedValue()
                return blocker.handle(type: type, event: event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        )
        guard let port else {
            if verbose { FileHandle.standardError.write(Data("[paperi] failed to create app gesture blocking tap\n".utf8)) }
            ready.signal()
            return
        }
        let loop = CFRunLoopGetCurrent()!
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        CFRunLoopAddSource(loop, source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        lock.lock()
        machPort = port
        blockingStatus = "active"
        runLoop = loop
        lock.unlock()
        ready.signal()
        if verbose { FileHandle.standardError.write(Data("[paperi] blocking app gestures during \(fingers)-finger swipes\n".utf8)) }
        CFRunLoopRun()
        CFRunLoopRemoveSource(loop, source, .commonModes)
    }

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        lock.lock(); let unsafe = validation.failed; lock.unlock()
        if unsafe { return Unmanaged.passUnretained(event) }

        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            lock.lock(); let port = machPort; lock.unlock()
            if let port { CGEvent.tapEnable(tap: port, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        let input: AppGestureFilter.Input
        if type == .scrollWheel {
            input = .scroll(
                phase: event.getIntegerValueField(.scrollWheelEventScrollPhase),
                momentum: event.getIntegerValueField(.scrollWheelEventMomentumPhase),
                continuous: event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0
            )
        } else if type.rawValue == Self.touchType {
            input = .touchFrame
        } else if type.rawValue == Self.beginGestureType {
            input = .gestureBegin
        } else if type.rawValue == Self.endGestureType {
            input = .gestureEnd
        } else if Self.gestureTypes.contains(type.rawValue) {
            input = .gesture
        } else {
            return Unmanaged.passUnretained(event)
        }
        let sequence = paperi_mt_sequence()
        lock.lock()
        filter.swipeEstablished = establishedSwipe
        let rejected = sequence != 0 && sequence == rejectedSequence
        lock.unlock()
        let wasClaimed = filter.claimed
        _ = filter.shouldDrop(.fingers(down: Int(paperi_mt_fingers_down()),
                                       landingSpread: paperi_mt_landing_spread(),
                                       rejected: rejected))
        let closingBlockedScroll = filter.appScrollOpen && (filter.claimed || filter.swallowScrollTail)
        let drop = filter.shouldDrop(input)
        if !drop, closingBlockedScroll, case .scroll(let phase, _, _) = input,
           phase == AppGestureFilter.phaseEnded || phase == AppGestureFilter.phaseCancelled {
            // Balance the app's scroll without delivering the final movement
            // to a window that may just have gained focus from the swipe.
            for field: CGEventField in [.scrollWheelEventDeltaAxis1, .scrollWheelEventDeltaAxis2,
                                        .scrollWheelEventDeltaAxis3, .scrollWheelEventPointDeltaAxis1,
                                        .scrollWheelEventPointDeltaAxis2, .scrollWheelEventPointDeltaAxis3] {
                event.setIntegerValueField(field, value: 0)
            }
            for field: CGEventField in [.scrollWheelEventFixedPtDeltaAxis1,
                                        .scrollWheelEventFixedPtDeltaAxis2, .scrollWheelEventFixedPtDeltaAxis3] {
                event.setDoubleValueField(field, value: 0)
            }
        }
        if drop { droppedThisSequence += 1 }
        if verbose, wasClaimed != filter.claimed {
            if filter.claimed {
                FileHandle.standardError.write(Data("[paperi] app gestures blocked (\(fingers) fingers down)\n".utf8))
            } else {
                FileHandle.standardError.write(Data("[paperi] app gestures released (dropped \(droppedThisSequence) events)\n".utf8))
                droppedThisSequence = 0
            }
        }
        return drop ? nil : Unmanaged.passUnretained(event)
    }
}

/// Trackpad gesture events as event-tap types. The numbers are the public
/// `NSEvent.EventType` raw values; AppKit delivers these events, but their
/// use as `CGEventType`s in a tap mask is undocumented (there is no public
/// alternative for seeing or withholding another app's gestures).
enum GestureEventType {
    /// A touch frame (`NSEvent.EventType.gesture`).
    static let touch = UInt32(NSEvent.EventType.gesture.rawValue)
    static let begin = UInt32(NSEvent.EventType.beginGesture.rawValue)
    static let end = UInt32(NSEvent.EventType.endGesture.rawValue)
    static let appGestures = [NSEvent.EventType.rotate, .magnify, .swipe, .smartMagnify].map { UInt32($0.rawValue) }
}
