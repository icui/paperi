import AppKit
import CoreGraphics
import PaperiCore

public enum TouchEvent: Equatable, Sendable {
    case begin(time: Double)
    case move(dx: Double, dy: Double, time: Double)
    case end(time: Double)
    case cancel
    /// A quick tap of all `fingers`, reported after every finger has lifted
    /// (and after the sequence's `.end`, if it began).
    case tap(time: Double)
}

@MainActor
public protocol TouchSource: AnyObject {
    var onEvent: ((TouchEvent) -> Void)? { get set }
    func start()
    func stop()
}

@MainActor
public final class EventTapTouchSource: TouchSource {
    public var onEvent: ((TouchEvent) -> Void)?
    public let fingers: Int
    public let verbose: Bool
    private var machPort: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var activeTouches: [AnyHashable: CGPoint] = [:]
    private var tracking = false
    private var swipeTravel = 0.0
    private var ignoredContacts: Set<AnyHashable> = []
    private var establishedSwipe = false
    static let fingerUpGrace = 0.060
    /// Longest time from the first finger touching an empty trackpad to all
    /// swipe fingers down. One hand placing fingers lands them within about
    /// 10–50 ms (100 ms when sloppy); a scroll or resting finger joined by
    /// the other hand takes far longer and must not start a swipe.
    nonisolated public static let swipeLandingSpread = 0.15
    /// When each finger now on the trackpad was first seen down. Frames list
    /// every current touch, so fingers missing from a frame are dropped even
    /// if their lift was never reported.
    private var landedAt: [AnyHashable: Double] = [:]
    /// This sequence's fingers came together too slowly or failed coherence;
    /// no swipe starts until every finger lifts.
    private var staggered = false
    /// Each finger's travel (millimetres) since the sequence began, until
    /// every finger is seen moving together. Motion is withheld meanwhile.
    private var fingerTravel: [AnyHashable: CGVector] = [:]
    /// Distance-decayed recent travel (millimetres) per finger, tracked
    /// throughout the swipe so a palm that shifts slightly at first and then
    /// sits still while two fingers keep scrolling cancels the gesture.
    private var recentTravel: [AnyHashable: CGVector] = [:]
    private var coherent = false
    private var withheld = (dx: 0.0, dy: 0.0)
    /// Multitouch sequence token captured when this gesture began, used to
    /// release the app gesture blocker if coherence rejects the sequence.
    private var mtSequence: UInt64 = 0
    /// Mean travel at which fingers that all move along count as a swipe:
    /// large enough to sit past typical initial palm-settle shifts (~0.5–1 mm),
    /// while remaining near the reducer's axis lock so real swipes feel instant.
    nonisolated static let coherenceTravel = 1.8
    /// Each finger must have covered this share of the mean travel, along it.
    nonisolated static let coherenceShare = 0.55
    /// Mean travel by which a finger that has not followed (a resting thumb
    /// or palm beside a two-finger scroll) rejects the sequence.
    nonisolated static let incoherenceTravel = 4.0
    /// Exponential distance decay (millimetres of mean motion) for ongoing
    /// coherence checks. Vector-valued so micro-jitter and reversals cancel out
    /// linearly without false rejections.
    nonisolated static let coherenceWindow = 6.0
    /// Decayed mean vector length (millimetres) needed before ongoing coherence
    /// can cancel an already-coherent gesture (~3.2 mm of straight mean travel).
    nonisolated static let sustainedCoherenceTravel = 2.5
    /// Minimum share of recent mean travel every finger must sustain after the
    /// swipe is under way. More forgiving than `coherenceShare` so a real swipe
    /// with slight trailing finger lag survives while a stationary palm cancels.
    nonisolated static let sustainedCoherenceShare = 0.40
    private var pendingReleaseTime: Double?
    private var releaseTask: Task<Void, Never>?
    private var appGestureBlocker: AppGestureBlocker?
    var appGestureBlockingStatus: String { appGestureBlocker?.status ?? "inactive" }
    private static var activeInstance: EventTapTouchSource?
    /// Report `.tap` for quick taps of all `fingers`.
    public var recognizesTaps = false
    /// For the sequence under way: a finger lifting briefly does not end it
    /// (the dropout grace is `heldFingerUpGrace` until every finger is seen
    /// to lift) and extra fingers do not cancel it. Resets when it ends.
    public var holdsSequence = false
    static let heldFingerUpGrace = 0.25
    /// The grace of the release under way.
    private var releaseGrace = fingerUpGrace
    private var taps: TapRecognizer<AnyHashable>

    public init(fingers: Int = 3, verbose: Bool = false) {
        self.fingers = fingers
        self.verbose = verbose
        self.taps = TapRecognizer(fingers: fingers)
    }

    private func touchID(_ identity: any NSCopying) -> AnyHashable {
        if let h = identity as? AnyHashable { return h }
        return AnyHashable(ObjectIdentifier(identity as AnyObject))
    }

    public func start() {
        guard machPort == nil else { return }
        Self.activeInstance = self
        // Head-inserted taps run newest-first: start the app gesture blocker
        // before this tap so touch frames reach us before it withholds them.
        let blocker = AppGestureBlocker(fingers: fingers, verbose: verbose)
        blocker.start()
        appGestureBlocker = blocker
        let mask = CGEventMask(1) << CGEventMask(GestureEventType.touch)
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: { _, type, event, _ in
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    if let port = EventTapTouchSource.activeInstance?.machPort {
                        CGEvent.tapEnable(tap: port, enable: true)
                    }
                    return Unmanaged.passUnretained(event)
                }
                guard type.rawValue == GestureEventType.touch else { return Unmanaged.passUnretained(event) }
                if let nsEvent = NSEvent(cgEvent: event) {
                    let touches = nsEvent.allTouches()
                    let timestamp = nsEvent.timestamp
                    if !touches.isEmpty {
                        let down = touches.filter { $0.phase != .ended && $0.phase != .cancelled }.count
                        EventTapTouchSource.activeInstance?.appGestureBlocker?.validateFingerCount(down, at: timestamp)
                    }
                    EventTapTouchSource.activeInstance?.processTouches(touches, at: timestamp)
                }
                return Unmanaged.passUnretained(event)
            },
            userInfo: nil
        ) else {
            blocker.stop()
            appGestureBlocker = nil
            if verbose { FileHandle.standardError.write(Data("[paperi] failed to create gesture event tap\n".utf8)) }
            return
        }
        self.machPort = port
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        self.runLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        if verbose { FileHandle.standardError.write(Data("[paperi] gesture event tap active for \(fingers) fingers\n".utf8)) }
    }

    public func stop() {
        appGestureBlocker?.stop()
        appGestureBlocker = nil
        if let port = machPort {
            CGEvent.tapEnable(tap: port, enable: false)
            if let source = runLoopSource {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
                self.runLoopSource = nil
            }
            CFMachPortInvalidate(port)
            self.machPort = nil
        }
        clearPendingRelease()
        resetSwipeOwnership()
        if tracking {
            tracking = false
            activeTouches.removeAll()
            fingerTravel.removeAll()
            recentTravel.removeAll()
            mtSequence = 0
            onEvent?(.cancel)
        }
        if Self.activeInstance === self {
            Self.activeInstance = nil
        }
    }

    struct Contact {
        let id: AnyHashable
        let position: CGPoint
        let phase: NSTouch.Phase
        /// Trackpad size in points (1/72 inch); converts positions to millimetres.
        var deviceSize = Self.typicalDeviceSize
        /// A 14-inch MacBook Pro trackpad, about 160 × 100 mm.
        static let typicalDeviceSize = CGSize(width: 454, height: 283)
    }

    private func clearPendingRelease() {
        releaseTask?.cancel()
        releaseTask = nil
        pendingReleaseTime = nil
    }

    // Keep the original lift time for release velocity, rather than the timer's
    // delayed delivery time. No further touch frames are required to finish.
    func finishPendingRelease(at timestamp: Double) {
        guard let liftedAt = pendingReleaseTime,
              timestamp >= liftedAt + releaseGrace else { return }
        finish(.end(time: liftedAt))
    }

    private func resetSwipeOwnership() {
        establishedSwipe = false
        swipeTravel = 0
        ignoredContacts.removeAll()
        appGestureBlocker?.setSwipeEstablished(false)
    }

    private func finish(_ event: TouchEvent) {
        holdsSequence = false
        resetSwipeOwnership()
        clearPendingRelease()
        tracking = false
        activeTouches.removeAll()
        fingerTravel.removeAll()
        recentTravel.removeAll()
        mtSequence = 0
        onEvent?(event)
    }

    private func rejectIncoherent(_ reason: String) {
        if verbose { FileHandle.standardError.write(Data("[paperi] swipe ignored: \(reason)\n".utf8)) }
        staggered = true
        if mtSequence != 0 { appGestureBlocker?.rejectSequence(mtSequence) }
        finish(.cancel)
    }

    func processTouches(_ touches: Set<NSTouch>, at timestamp: Double) {
        processContacts(touches.map {
            Contact(id: touchID($0.identity), position: $0.normalizedPosition, phase: $0.phase,
                    deviceSize: $0.deviceSize.width > 0 && $0.deviceSize.height > 0 ? $0.deviceSize : Contact.typicalDeviceSize)
        }, at: timestamp)
    }

    func processContacts(_ contacts: [Contact], at timestamp: Double, clicked: Bool = NSEvent.pressedMouseButtons != 0) {
        // Empty generic gesture frames are not evidence of a lift.
        guard !contacts.isEmpty else { return }
        guard recognizesTaps else { trackSwipe(contacts, at: timestamp); return }
        let mm = 25.4 / 72
        let tap = taps.observe(contacts.map {
            .init(id: $0.id, x: $0.position.x * $0.deviceSize.width * mm, y: $0.position.y * $0.deviceSize.height * mm,
                  down: $0.phase != .ended && $0.phase != .cancelled)
        }, at: timestamp, clicked: clicked, cancelled: contacts.contains { $0.phase == .cancelled })
        trackSwipe(contacts, at: timestamp)
        guard let (sample, verdict) = tap else { return }
        if verbose {
            let outcome = verdict == .tap ? "accepted" : { if case .rejected(let why) = verdict { return "rejected (\(why))" }; return "" }()
            FileHandle.standardError.write(Data("[paperi] tap \(outcome): \(sample.summary)\n".utf8))
        }
        guard verdict == .tap else { return }
        // Every finger is up: end the sequence now rather than after the
        // dropout grace, so the tap's effect follows the swipe's cleanup.
        if tracking, let liftedAt = pendingReleaseTime { finish(.end(time: liftedAt)) }
        onEvent?(.tap(time: timestamp))
    }

    private func trackSwipe(_ contacts: [Contact], at timestamp: Double) {
        let downIDs = contacts.filter { $0.phase != .ended && $0.phase != .cancelled }.map(\.id)
        let previousIDs = Set(landedAt.keys)
        landedAt = Dictionary(uniqueKeysWithValues: downIDs.map { ($0, landedAt[$0] ?? timestamp) })
        if downIDs.isEmpty || downIDs.allSatisfy({ !previousIDs.contains($0) }) { staggered = false }
        // Once motion establishes a swipe or a resize holds it, new contacts are not
        // participants. Remember them through lifts so their cancellation or
        // continued presence cannot affect the original fingers' release.
        if tracking, establishedSwipe || holdsSequence {
            for contact in contacts where activeTouches[contact.id] == nil && pendingReleaseTime == nil {
                ignoredContacts.insert(contact.id)
            }
        }
        let participants = contacts.filter { !ignoredContacts.contains($0.id) }
        let down = participants.filter { $0.phase != .ended && $0.phase != .cancelled }
        if tracking {
            if participants.contains(where: { $0.phase == .cancelled }) || (!holdsSequence && down.count > fingers) {
                finish(.cancel)
                return
            }
            if let liftedAt = pendingReleaseTime,
               timestamp >= liftedAt + releaseGrace {
                finishPendingRelease(at: timestamp)
                return
            }
            if down.count < fingers {
                // A held sequence waits longer for fingers to return, but not
                // once every one is seen to lift.
                let grace = holdsSequence && !down.isEmpty ? Self.heldFingerUpGrace : Self.fingerUpGrace
                if pendingReleaseTime != nil, grace < releaseGrace { clearPendingRelease() }
                if pendingReleaseTime == nil {
                    pendingReleaseTime = timestamp
                    releaseGrace = grace
                    releaseTask = Task { @MainActor [weak self] in
                        do { try await Task.sleep(for: .seconds(grace)) }
                        catch { return }
                        self?.finishPendingRelease(at: timestamp + grace)
                    }
                }
                return
            }
            if pendingReleaseTime != nil {
                // Contacts may return with new identities and positions. Resume
                // from this frame without counting the missing interval as motion.
                clearPendingRelease()
                activeTouches = Dictionary(uniqueKeysWithValues: down.map { ($0.id, $0.position) })
                if !coherent { fingerTravel = Dictionary(uniqueKeysWithValues: down.map { ($0.id, CGVector.zero) }) }
                recentTravel = Dictionary(uniqueKeysWithValues: down.map { ($0.id, CGVector.zero) })
                if verbose { FileHandle.standardError.write(Data("[paperi] recovered brief finger dropout\n".utf8)) }
                return
            }

            guard down.allSatisfy({ activeTouches[$0.id] != nil }) else {
                finish(.cancel)
                return
            }
            let mm = 25.4 / 72
            var totalDx = 0.0, totalDy = 0.0
            var totalDxMM = 0.0, totalDyMM = 0.0
            var deltasMM: [(AnyHashable, CGVector)] = []
            deltasMM.reserveCapacity(down.count)
            var anyMoved = false
            for contact in down {
                let previous = activeTouches[contact.id]!
                let dx = contact.position.x - previous.x
                let dy = contact.position.y - previous.y
                let dxMM = dx * contact.deviceSize.width * mm
                let dyMM = dy * contact.deviceSize.height * mm
                totalDx += dx
                totalDy += dy
                totalDxMM += dxMM
                totalDyMM += dyMM
                deltasMM.append((contact.id, CGVector(dx: dxMM, dy: dyMM)))
                if contact.phase == .moved || abs(dx) > 1e-5 || abs(dy) > 1e-5 { anyMoved = true }
                activeTouches[contact.id] = contact.position
            }
            let count = Double(down.count)
            let stepMM = hypot(totalDxMM / count, totalDyMM / count)
            let decay = exp(-stepMM / Self.coherenceWindow)
            let gain = stepMM > 1e-6 ? Self.coherenceWindow * (1 - decay) / stepMM : 1
            for (id, delta) in deltasMM {
                if !coherent, let travel = fingerTravel[id] {
                    fingerTravel[id] = CGVector(dx: travel.dx + delta.dx, dy: travel.dy + delta.dy)
                }
                let prev = recentTravel[id] ?? .zero
                recentTravel[id] = CGVector(dx: prev.dx * decay + delta.dx * gain,
                                            dy: prev.dy * decay + delta.dy * gain)
            }
            if anyMoved {
                var dx = totalDx / count
                var dy = totalDy / count
                if !coherent {
                    withheld.dx += dx
                    withheld.dy += dy
                    switch Self.coherence(down.map { fingerTravel[$0.id] ?? .zero }) {
                    case nil: return
                    case false?:
                        rejectIncoherent("a finger did not move with the others")
                        return
                    case true?:
                        coherent = true
                        dx = withheld.dx
                        dy = withheld.dy
                        withheld = (0, 0)
                    }
                } else if !Self.sustainedCoherence(down.map { recentTravel[$0.id] ?? .zero }) {
                    rejectIncoherent("a finger stopped moving with the others")
                    return
                }
                swipeTravel += hypot(dx, dy)
                if !establishedSwipe, swipeTravel >= 0.01 {
                    establishedSwipe = true
                    appGestureBlocker?.setSwipeEstablished(true)
                }
                onEvent?(.move(dx: dx, dy: dy, time: timestamp))
            }
        } else if down.count == fingers && down.count == contacts.count && !staggered {
            if let first = landedAt.values.min(), timestamp - first > Self.swipeLandingSpread {
                staggered = true
                if verbose {
                    let ms = Int((timestamp - first) * 1000)
                    FileHandle.standardError.write(Data("[paperi] swipe ignored: fingers joined over \(ms) ms\n".utf8))
                }
                return
            }
            resetSwipeOwnership()
            activeTouches = Dictionary(uniqueKeysWithValues: down.map { ($0.id, $0.position) })
            fingerTravel = Dictionary(uniqueKeysWithValues: down.map { ($0.id, CGVector.zero) })
            recentTravel = Dictionary(uniqueKeysWithValues: down.map { ($0.id, CGVector.zero) })
            coherent = false
            withheld = (0, 0)
            mtSequence = appGestureBlocker?.currentSequence() ?? 0
            tracking = true
            if verbose { FileHandle.standardError.write(Data("[paperi] touch gesture began with \(fingers) fingers\n".utf8)) }
            onEvent?(.begin(time: timestamp))
        }
    }
}

extension EventTapTouchSource {
    /// Mean vector of `travel` (millimetres) and whether every finger covered
    /// at least `share` of that mean along its direction.
    nonisolated private static func followsMean(_ travel: [CGVector], share: Double) -> (length: Double, followed: Bool) {
        guard !travel.isEmpty else { return (0, false) }
        let mean = CGVector(dx: travel.map(\.dx).reduce(0, +) / Double(travel.count),
                            dy: travel.map(\.dy).reduce(0, +) / Double(travel.count))
        let length = hypot(mean.dx, mean.dy)
        guard length > 0 else { return (0, false) }
        let followed = travel.allSatisfy {
            ($0.dx * mean.dx + $0.dy * mean.dy) / length >= share * length
        }
        return (length, followed)
    }

    /// Whether fingers that travelled `travel` (millimetres each) move as one
    /// swipe: `true` once every finger follows the mean motion, `false` once
    /// the mean has gone far without one of them, `nil` while undecided.
    nonisolated static func coherence(_ travel: [CGVector]) -> Bool? {
        let (length, followed) = followsMean(travel, share: coherenceShare)
        guard length >= coherenceTravel else { return nil }
        if followed { return true }
        return length >= incoherenceTravel ? false : nil
    }

    /// Whether an already-coherent swipe is still moving as one, judged on
    /// recent distance-decayed per-finger travel. Returns `false` once recent
    /// mean travel is substantial and a finger is no longer following along.
    nonisolated static func sustainedCoherence(_ recent: [CGVector]) -> Bool {
        let (length, followed) = followsMean(recent, share: sustainedCoherenceShare)
        return length < sustainedCoherenceTravel || followed
    }
}
