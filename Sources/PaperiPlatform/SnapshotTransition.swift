import AppKit
import QuartzCore
@preconcurrency import ScreenCaptureKit
import PaperiCore

/// Screenshot compositor for the swipe gesture. Captures never leave memory.
/// An opaque capture of everything except the strip masks the real windows
/// while their images move; the caller moves the real windows once underneath,
/// slides the images onto the frames the real windows actually took, then fades out.
@MainActor final class SnapshotTransition {
    /// Fixed for the lifetime of a gesture, including later neighbor captures.
    let snapshotStyle: LiveConfig.SnapshotStyle

    init(snapshotStyle: LiveConfig.SnapshotStyle = .native) {
        self.snapshotStyle = snapshotStyle
    }

    var closeShadowClearance: Double { snapshotStyle == .native ? 128 : 32 }

    private var window: NSWindow?
    private var layers: [UInt32: CALayer] = [:]
    private var root: CALayer?
    private var canvas: Rect?
    private var tabIndicator: GestureIndicator?
    /// Only the gesture indicator shows: the screenshots are hidden and the
    /// overlay is clear, so the live windows stay visible underneath.
    private var indicatorOnly = false
    private var screenFrame = CGRect.zero
    private var screen: NSScreen?
    private var frameClock: FrameClock?
    private var mainHeight = 0.0
    /// Frames of the captured windows as ScreenCaptureKit saw them (top-left
    /// origin). The images start here, so they line up with the real windows
    /// even if a cached survey frame is stale.
    private(set) var captured: [UInt32: Rect] = [:]
    private(set) var captureMS = 0.0
    private(set) var textureBytes = 0
    /// Where `captureMS` went (ms): permission, window list, each capture
    /// relative to their common launch, layer composition, overlay window.
    private(set) var capturePhases: [String: Any] = [:]
    private var captureLaunch = 0.0
    private var windowTimings: [[String: Any]] = []
    private var cache: SnapshotCache?
    private var stripIDs: Set<UInt32> = []
    /// The app in front when the images were taken; a capture made after that
    /// changes shows a different active state from its cache key.
    private var frontPID: pid_t?
    private var cachingStopped = false
    nonisolated private static func ms(_ since: Double) -> Double {
        ((ProcessInfo.processInfo.systemUptime - since) * 10000).rounded() / 10
    }

    /// The window list a capture starts from, and how long it took (ms).
    /// Wrapped so callers need not import ScreenCaptureKit (whose types are
    /// only treated as Sendable here, under `@preconcurrency`).
    struct WindowList: @unchecked Sendable {
        fileprivate let task: Task<(SCShareableContent, Double), Error>
        func cancel() { task.cancel() }
    }

    /// Starts listing windows off the main thread. `LiveManager.beginSwipe`
    /// calls this before its own setup so the two overlap (see there).
    nonisolated static func listWindows() -> WindowList {
        WindowList(task: Task.detached(priority: .userInitiated) {
            let began = ProcessInfo.processInfo.systemUptime
            // On-screen windows only: about 13 ms instead of 30 ms on a desktop
            // with ~150 windows (measured 2026-11-19, macOS 27.2), and the cost
            // grows with visible windows, not every window on the system.
            // Trade-off: windows WindowServer does not count as on screen are not
            // listed: minimized, in hidden apps, on other Spaces. A swipe needs
            // none of them; strip windows parked past the display edge are still
            // listed (verified at x = -1019). A window caught mid-appearance
            // (restored from the Dock, during a Space switch) can be missed: the
            // `missingWindow` guard in `prepare` then fails the capture and the swipe
            // runs without images. Everything the background excludes is visible
            // (strip windows, fading overlays, Dock/menu bar), so it is still
            // listed. If that fallback ever shows up in `performance.swipe`
            // ("state": "fallback", "reason": "missingWindow"), pass `false` to go
            // back to listing every window.
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            return (content, ms(began))
        })
    }

    /// The on-screen windows a capture depends on, from one WindowServer query.
    private struct Scene {
        /// Requested windows, front to back.
        var order: [UInt32] = []
        var frames: [UInt32: CGRect] = [:]
        /// The frontmost app's frontmost requested window; only it gets
        /// macOS's larger active shadow.
        var key: UInt32?
        /// Everything the backdrop shows, front to back.
        var areas: [SnapshotCache.Area] = []
    }

    private static func scene(_ ids: Set<UInt32>, strip: Set<UInt32>, screen: CGRect, frontPID: pid_t?) -> Scene {
        var scene = Scene()
        let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        for row in rows {
            guard let id = (row[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let bounds = row[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds) else { continue }
            if ids.contains(id) {
                scene.order.append(id)
                scene.frames[id] = frame
                if scene.key == nil, (row[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == frontPID { scene.key = id }
            } else if !strip.contains(id), !fading.contains(id), frame.intersects(screen),
                      ((row[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0) <= level.rawValue,
                      ((row[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1) > 0 {
                scene.areas.append(.init(id: id, frame: frame))
            }
        }
        return scene
    }

    /// The screen showing the middle of `canvas`, and its frame in top-left coordinates.
    private static func screen(for canvas: Rect, mainHeight: Double) -> (screen: NSScreen, frame: CGRect, id: UInt32)? {
        for screen in NSScreen.screens {
            let ax = CGRect(x: screen.frame.minX, y: mainHeight - screen.frame.maxY,
                            width: screen.frame.width, height: screen.frame.height)
            if ax.contains(CGPoint(x: canvas.x + canvas.width / 2, y: canvas.y + canvas.height / 2)),
               let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value {
                return (screen, ax, id)
            }
        }
        return nil
    }

    private func cacheKey(_ frame: CGRect, active: Bool, scale: Double) -> SnapshotCache.Key {
        .init(width: frame.width, height: frame.height, active: active, style: snapshotStyle, scale: scale,
              appearance: NSApplication.shared.effectiveAppearance.name.rawValue)
    }

    /// `windowList`: a listing already under way (from `listWindows()`);
    /// nil lists now. Images still valid in `cache` are used as they are, and
    /// only the others are captured before the overlay is ready. With everything
    /// cached, nothing is awaited. `warm` replaces old images after the landing.
    func prepare(windows ids: Set<UInt32>, excluding stripIDs: Set<UInt32> = [], canvas: Rect,
                 windowList: WindowList? = nil, cache: SnapshotCache? = nil) async throws {
        self.canvas = canvas
        self.cache = cache
        self.stripIDs = stripIDs.union(ids)
        let began = ProcessInfo.processInfo.systemUptime
        guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else { throw Failure.permission }
        capturePhases = ["permissionMS": Self.ms(began)]
        windowTimings = []
        mainHeight = Double(NSScreen.screens.first?.frame.height ?? 0)
        guard let located = Self.screen(for: canvas, mainHeight: mainHeight) else { throw Failure.display }
        let screen = located.screen, scale = screen.backingScaleFactor
        screenFrame = screen.frame
        self.screen = screen
        let root = CALayer()
        root.frame = CGRect(origin: .zero, size: screen.frame.size)
        root.masksToBounds = true
        root.actions = Self.noActions
        // Bounds as of now, not as of the listing: `LiveManager.beginSwipe`
        // starts the list before surveying the strip, and a window that
        // moved meanwhile would otherwise start its image at the old place.
        let surveying = ProcessInfo.processInfo.systemUptime
        frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let scene = Self.scene(ids, strip: self.stripIDs, screen: located.frame, frontPID: frontPID)
        capturePhases["currentFramesMS"] = Self.ms(surveying)
        guard scene.frames.count == ids.count else { throw Failure.missingWindow }
        let backdropKey = SnapshotCache.BackdropKey(display: located.id, scale: scale,
            appearance: NSApplication.shared.effectiveAppearance.name.rawValue, areas: scene.areas)
        var keys: [UInt32: SnapshotCache.Key] = [:]
        var reused: [UInt32: WindowSnapshot] = [:]
        for (id, frame) in scene.frames {
            let key = cacheKey(frame, active: id == scene.key, scale: scale)
            keys[id] = key
            reused[id] = cache?.window(id, key: key)?.snapshot
        }
        let cachedBackdrop = cache?.backdrop(key: backdropKey)
        textureBytes = reused.values.reduce(cachedBackdrop?.image.bytes ?? 0) { $0 + $1.bytes }
        guard textureBytes <= Self.byteBudget else { throw Failure.memoryBudget }
        capturePhases["cachedWindows"] = reused.count
        capturePhases["cachedBackground"] = cachedBackdrop != nil

        let missing = ids.subtracting(reused.keys)
        var background: Task<SnapshotPixels, Error>?
        var windowCaptures: [UInt32: Task<WindowSnapshot, Error>] = [:]
        defer {
            background?.cancel()
            for task in windowCaptures.values { task.cancel() }
        }
        captureLaunch = ProcessInfo.processInfo.systemUptime
        if !missing.isEmpty || cachedBackdrop == nil {
            let list = windowList ?? Self.listWindows()
            // A cancelled swipe lets the listing finish (~11 ms, off the main
            // thread); the check below drops its result.
            let (content, listMS) = try await list.task.value
            capturePhases["contentMS"] = listMS
            // How much of the listing the caller's head start did not hide.
            capturePhases["contentWaitMS"] = Self.ms(captureLaunch)
            capturePhases["contentWindows"] = content.windows.count
            try Task.checkCancellation()
            let windows = content.windows.filter { missing.contains($0.windowID) }
            guard windows.count == missing.count else { throw Failure.missingWindow }
            captureLaunch = ProcessInfo.processInfo.systemUptime
            // Submit all screenshots together. Serial capture adds one display-frame
            // wait per window, leaving short swipes invisible until finger release.
            if cachedBackdrop == nil {
                guard let display = content.displays.first(where: { $0.displayID == located.id }) else { throw Failure.display }
                let filter = backdropFilter(display: display, windows: content.windows)
                background = Task {
                    let image = try await self.capture(filter, scale: scale)
                    self.capturePhases["backgroundMS"] = Self.ms(self.captureLaunch)
                    self.capturePhases["backgroundPixels"] = image.width * image.height
                    return image
                }
            }
            for item in windows.reversed() {
                let frame = scene.frames[item.windowID] ?? item.frame
                windowCaptures[item.windowID] = Task { try await self.captureWindow(item, frame: frame, scale: scale) }
            }
        }
        let launched = captureLaunch
        if let cachedBackdrop {
            root.contents = cachedBackdrop.image.surface
        } else if let image = try await background?.value {
            root.contents = image.surface
            cache?.store(backdrop: image, key: backdropKey, takenAt: launched)
        }
        root.contentsScale = scale
        try Task.checkCancellation()
        var composeMS = 0.0
        // The scene is front to back; compose back to front.
        for id in scene.order.reversed() {
            guard let bounds = scene.frames[id] else { continue }
            let frame = Rect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: bounds.height)
            let snapshot: WindowSnapshot
            if let cached = reused[id] {
                snapshot = cached
            } else if let task = windowCaptures[id] {
                snapshot = try await task.value
                if let key = keys[id], frontmostUnchanged { cache?.store(snapshot, window: id, key: key, takenAt: launched) }
            } else { throw Failure.missingWindow }
            try Task.checkCancellation()
            let composing = ProcessInfo.processInfo.systemUptime
            defer { composeMS += Self.ms(composing) }
            let layer = CALayer()
            layer.actions = Self.noActions
            layer.frame = local(frame)
            layer.zPosition = depth(frame)
            Self.install(snapshot, on: layer, scale: scale, active: id == scene.key)
            root.addSublayer(layer)
            layers[id] = layer
            captured[id] = frame
        }
        capturePhases["allCapturedMS"] = Self.ms(captureLaunch)
        capturePhases["composeMS"] = composeMS
        capturePhases["windows"] = windowTimings.sorted { ($0["doneMS"] as? Double ?? 0) < ($1["doneMS"] as? Double ?? 0) }
        let windowCreation = ProcessInfo.processInfo.systemUptime
        self.root = root
        let overlay = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        overlay.isReleasedWhenClosed = false
        overlay.isOpaque = true
        overlay.backgroundColor = .black
        overlay.hasShadow = false
        overlay.ignoresMouseEvents = true
        overlay.level = Self.level
        overlay.animationBehavior = .none
        overlay.collectionBehavior = [.transient, .ignoresCycle]
        let view = NSView(frame: CGRect(origin: .zero, size: screen.frame.size))
        view.wantsLayer = true
        view.layer = root
        overlay.contentView = view
        window = overlay
        applyIndicatorOnly()
        capturePhases["overlayWindowMS"] = Self.ms(windowCreation)
        captureMS = (ProcessInfo.processInfo.systemUptime - began) * 1000
    }

    private static let byteBudget = 256 * 1024 * 1024

    private var frontmostUnchanged: Bool {
        !cachingStopped && NSWorkspace.shared.frontmostApplication?.processIdentifier == frontPID
    }

    /// The display without the strip and fading overlays.
    /// Windows above the overlay's level (Dock, menu bar, ...) keep drawing
    /// live on top of it. Left in the capture, their translucent material
    /// would blur a picture of itself: a doubled, stale Dock background.
    private func backdropFilter(display: SCDisplay, windows: [SCWindow]) -> SCContentFilter {
        SCContentFilter(display: display, excludingWindows: windows.filter {
            stripIDs.contains($0.windowID) || Self.fading.contains($0.windowID)
                || $0.windowLayer > Self.level.rawValue
        })
    }

    /// The release changes which window is active. Captures from here on may
    /// not match the active state in their cache key, so they are not kept.
    func stopCaching() { cachingStopped = true }

    /// Captures those of `ids`, and the backdrop, that `cache` lacks or took
    /// before `cutoff`, without showing anything, so the next swipe starts
    /// from recent images. One at a time, the active window first; stops when
    /// the task is cancelled, leaving the older images usable.
    func warm(_ cache: SnapshotCache, windows ids: Set<UInt32>, excluding strip: Set<UInt32>, canvas: Rect,
              takenBefore cutoff: Double) async {
        guard CGPreflightScreenCaptureAccess() else { return }
        stripIDs = strip.union(ids)
        mainHeight = Double(NSScreen.screens.first?.frame.height ?? 0)
        guard let located = Self.screen(for: canvas, mainHeight: mainHeight) else { return }
        let scale = located.screen.backingScaleFactor
        func current() -> Scene {
            Self.scene(ids, strip: stripIDs, screen: located.frame,
                       frontPID: NSWorkspace.shared.frontmostApplication?.processIdentifier)
        }
        func backdropKey(_ scene: Scene) -> SnapshotCache.BackdropKey {
            .init(display: located.id, scale: scale,
                  appearance: NSApplication.shared.effectiveAppearance.name.rawValue, areas: scene.areas)
        }
        let scene = current()
        var due: [(id: UInt32, frame: CGRect, takenAt: Double)] = []
        for id in scene.order {
            guard let frame = scene.frames[id] else { continue }
            let takenAt = cache.window(id, key: cacheKey(frame, active: id == scene.key, scale: scale))?.takenAt ?? 0
            if takenAt < cutoff { due.append((id, frame, id == scene.key ? -1 : takenAt)) }
        }
        due.sort { $0.takenAt < $1.takenAt } // active, then missing, then oldest
        let backdropDue = (cache.backdrop(key: backdropKey(scene))?.takenAt ?? 0) < cutoff
        guard !due.isEmpty || backdropDue, let (content, _) = try? await Self.listWindows().task.value else { return }
        for (id, frame, _) in due {
            guard !Task.isCancelled else { return }
            guard let item = content.windows.first(where: { $0.windowID == id }) else { continue }
            captureLaunch = ProcessInfo.processInfo.systemUptime
            let began = captureLaunch
            guard let snapshot = try? await captureWindow(item, frame: frame, scale: scale) else { continue }
            textureBytes -= snapshot.bytes
            // The user may have switched or resized windows meanwhile.
            let now = current()
            guard !Task.isCancelled, now.key == scene.key, now.frames[id]?.size == frame.size else { return }
            cache.store(snapshot, window: id, key: cacheKey(frame, active: id == scene.key, scale: scale), takenAt: began)
        }
        guard backdropDue, !Task.isCancelled,
              let display = content.displays.first(where: { $0.displayID == located.id }) else { return }
        let began = ProcessInfo.processInfo.systemUptime
        guard let image = try? await capture(backdropFilter(display: display, windows: content.windows), scale: scale) else { return }
        let key = backdropKey(current())
        guard !Task.isCancelled, key == backdropKey(scene) else { return }
        cache.store(backdrop: image, key: key, takenAt: began)
    }

    /// A live hint for popups and the desktop, without capturing a tiled strip.
    func prepareStandaloneIndicator() {
        let point = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(point) }) ?? NSScreen.main else { return }
        self.screen = screen
        screenFrame = screen.frame
        mainHeight = Double(NSScreen.screens.first?.frame.height ?? 0)
        let root = CALayer()
        root.frame = CGRect(origin: .zero, size: screen.frame.size)
        root.actions = Self.noActions
        self.root = root
        let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let frame = rows.first(where: {
            ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid
                && ($0[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) }?.contains(
                    CGPoint(x: point.x, y: mainHeight - point.y)) == true
        }).flatMap { ($0[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) } }
        let anchor = frame ?? CGRect(x: screen.visibleFrame.minX, y: mainHeight - screen.visibleFrame.maxY,
                                     width: screen.visibleFrame.width, height: screen.visibleFrame.height)
        captured[0] = Rect(x: anchor.minX, y: anchor.minY, width: anchor.width, height: anchor.height)
        layers[0] = CALayer()
        let overlay = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        overlay.isReleasedWhenClosed = false
        overlay.isOpaque = false
        overlay.backgroundColor = .clear
        overlay.hasShadow = false
        overlay.ignoresMouseEvents = true
        overlay.level = .popUpMenu
        overlay.animationBehavior = .none
        overlay.collectionBehavior = [.transient, .ignoresCycle]
        let view = NSView(frame: root.frame)
        view.wantsLayer = true
        view.layer = root
        overlay.contentView = view
        window = overlay
        show()
    }

    struct WindowSnapshot {
        let image: SnapshotPixels
        var bytes: Int { image.bytes }
        /// Top-left content rectangle within the image, in points; nil for the
        /// fallback unframed capture that still needs an approximate shadow.
        let content: CGRect?
        let imageScale: Double
    }

    /// `frame`: the window's bounds when the capture starts (top-left points).
    private func captureWindow(_ window: SCWindow, frame: CGRect, scale: Double) async throws -> WindowSnapshot {
        let started = ProcessInfo.processInfo.systemUptime
        var timing: [String: Any] = ["id": window.windowID, "startMS": Self.ms(captureLaunch)]
        defer {
            timing["doneMS"] = Self.ms(captureLaunch)
            timing["totalMS"] = Self.ms(started)
            windowTimings.append(timing)
        }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        if snapshotStyle == .simple {
            let image = try await capture(filter, scale: scale)
            timing["shotMS"] = Self.ms(started)
            timing["pixels"] = image.width * image.height
            return WindowSnapshot(image: image, content: nil, imageScale: scale)
        }
        let nativeScale = Double(filter.pointPixelScale)
        // A generous canvas prevents the native shadow from scaling down to
        // fit the window bounds. scalesToFit=false preserves native pixels;
        // unused canvas remains transparent. Geometry is measured, not guessed.
        let config = SCStreamConfiguration()
        config.width = Int(((frame.width + 256) * nativeScale).rounded(.up))
        config.height = Int(((frame.height + 256) * nativeScale).rounded(.up))
        config.scalesToFit = false
        config.ignoreShadowsSingleWindow = false
        config.ignoreGlobalClipSingleWindow = true
        config.showsCursor = false
        let reserve = config.width * config.height * 4
        guard textureBytes + reserve <= Self.byteBudget else { throw Failure.memoryBudget }
        textureBytes += reserve
        do {
            let image = try await Self.shoot(filter, config)
            timing["shotMS"] = Self.ms(started)
            timing["pixels"] = image.width * image.height
            try Task.checkCancellation()
            let size = CGSize(width: frame.width * nativeScale, height: frame.height * nativeScale)
            let scanning = ProcessInfo.processInfo.systemUptime
            let content = await Task.detached(priority: .userInitiated) {
                WindowSnapshotGeometry.contentRect(in: image, size: size)
            }.value
            timing["scanMS"] = Self.ms(scanning)
            try Task.checkCancellation()
            if let content {
                let bytes = image.bytes
                guard textureBytes - reserve + bytes <= Self.byteBudget else { throw Failure.memoryBudget }
                textureBytes += bytes - reserve
                return WindowSnapshot(image: image,
                    content: CGRect(x: content.minX / nativeScale, y: content.minY / nativeScale,
                                    width: content.width / nativeScale, height: content.height / nativeScale),
                    imageScale: nativeScale)
            }
        } catch {
            textureBytes -= reserve
            throw error
        }
        textureBytes -= reserve
        timing["fallback"] = true
        let image = try await capture(filter, scale: scale)
        return WindowSnapshot(image: image, content: nil, imageScale: scale)
    }

    private static func install(_ snapshot: WindowSnapshot, on layer: CALayer, scale: Double, active: Bool) {
        guard let frame = imageFrame(snapshot, height: layer.bounds.height) else {
            layer.contents = snapshot.image.surface
            layer.contentsScale = scale
            layer.contentsGravity = .resize
            addShadow(to: layer, image: snapshot.image, scale: scale, active: active)
            return
        }
        // Animate an unpadded container so all placement, freeze and handoff
        // calculations keep using actual window bounds. Its child overflows to
        // carry the native rim and asymmetric shadow margins.
        let image = CALayer()
        image.actions = noActions
        image.contents = snapshot.image.surface
        image.contentsScale = snapshot.imageScale
        image.frame = frame
        layer.addSublayer(image)
    }

    /// Where a native image sits in a window layer `height` points high, so
    /// that its content covers the layer; nil for an unframed image.
    private static func imageFrame(_ snapshot: WindowSnapshot, height: Double) -> CGRect? {
        guard let content = snapshot.content else { return nil }
        let size = CGSize(width: Double(snapshot.image.width) / snapshot.imageScale,
                          height: Double(snapshot.image.height) / snapshot.imageScale)
        return CGRect(x: -content.minX, y: height + content.minY - size.height,
                      width: size.width, height: size.height)
    }

    private nonisolated static func shoot(_ filter: SCContentFilter, _ config: SCStreamConfiguration) async throws -> SnapshotPixels {
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.colorSpaceName = CGColorSpace.displayP3
        let sample = try await SCScreenshotManager.captureSampleBuffer(contentFilter: filter, configuration: config)
        guard let pixels = SnapshotPixels(sample) else { throw Failure.noImage }
        return pixels
    }

    private func capture(_ filter: SCContentFilter, scale: Double) async throws -> SnapshotPixels {
        let config = SCStreamConfiguration()
        config.width = max(1, Int(filter.contentRect.width * scale))
        config.height = max(1, Int(filter.contentRect.height * scale))
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        let bytes = config.width * config.height * 4
        guard textureBytes + bytes <= Self.byteBudget else { throw Failure.memoryBudget }
        // Reserve before suspension so concurrent captures share the same budget.
        textureBytes += bytes
        let image = try await Self.shoot(filter, config)
        textureBytes += image.bytes - bytes
        return image
    }

    /// Fallback for nonopaque content whose native framing cannot be located
    /// reliably. A path keeps the approximate shadow cheap to move.
    private static func addShadow(to layer: CALayer, image: SnapshotPixels, scale: Double, active: Bool) {
        let radius = cornerRadius(of: image) / scale
        layer.shadowPath = CGPath(roundedRect: layer.bounds, cornerWidth: radius, cornerHeight: radius, transform: nil)
        layer.shadowColor = NSColor.black.cgColor
        layer.shadowOpacity = active ? 0.4 : 0.22
        layer.shadowRadius = active ? 16 : 7
        layer.shadowOffset = CGSize(width: 0, height: active ? -8 : -3)
    }

    /// A rounded corner of radius r first turns opaque on the diagonal at
    /// r * (1 - 1/sqrt 2); read that from the top-left corner of the capture.
    private static func cornerRadius(of image: SnapshotPixels) -> Double {
        let n = min(64, image.width, image.height)
        guard let first = image.readAlpha({ alpha in (0..<n).first(where: { alpha($0, $0) >= 128 }) }) else { return 0 }
        return Double(first) / (1 - 1 / 2.0.squareRoot())
    }

    var isShown: Bool { window != nil }

    /// Top edge of the overlay's display, in top-left (AX) coordinates.
    var screenTop: Double { mainHeight - Double(screenFrame.maxY) }
    /// Bottom edge of the overlay's display, in top-left (AX) coordinates.
    var screenBottom: Double { mainHeight - Double(screenFrame.minY) }

    func show() {
        // Submit the fully composed layer tree before exposing the opaque window.
        // Otherwise its first display can briefly show the black backing store.
        window?.displayIfNeeded()
        CATransaction.flush()
        window?.orderFrontRegardless()
    }

    private func depth(_ frame: Rect) -> CGFloat {
        canvas.map { LiveReconciliation.snapshotDepth(frame, canvas: $0) } ?? 0
    }

    /// Sample depth with position so ordering changes in the render server,
    /// including while the main thread is placing the real windows underneath.
    private func animateDepth(_ layer: CALayer, frames: [Rect], duration: Double, began: CFTimeInterval = 0) {
        guard let last = frames.last else { return }
        let shown = layer.presentation()?.zPosition ?? layer.zPosition
        layer.removeAnimation(forKey: "depth")
        layer.zPosition = depth(last)
        var values = frames.map(depth)
        values[0] = shown
        let animation = CAKeyframeAnimation(keyPath: "zPosition")
        animation.values = values.map { NSNumber(value: Double($0)) }
        animation.calculationMode = .linear
        animation.duration = duration
        animation.beginTime = began
        layer.add(animation, forKey: "depth")
    }

    /// Moves images immediately (finger tracking); cancels any running slide.
    func place(_ frames: [UInt32: Rect]) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (wid, layer) in layers {
            guard let frame = frames[wid] else { continue }
            layer.removeAnimation(forKey: "slide")
            layer.position = center(frame, size: layer.bounds.size)
            layer.removeAnimation(forKey: "depth")
            layer.zPosition = depth(frame)
        }
        CATransaction.commit()
    }

    /// Window tracking runs in the render server between touch reports.
    /// Replacing the shared slide key also lets freeze/landing interrupt it.
    func track(along path: (Double) -> [UInt32: Rect], motion: SwipeTrajectory, began: Double,
               fadingWindow: UInt32? = nil, opacity: (Double) -> Double = { _ in 1 }) {
        let steps = 12
        let progress = (0...steps).map { motion.position(at: motion.duration * Double($0) / Double(steps)) }
        let samples = progress.map(path)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (wid, layer) in layers {
            guard let end = samples.last?[wid] else { continue }
            let size = layer.bounds.size
            let shown = layer.presentation()?.position ?? layer.position
            var values = samples.map { $0[wid].map { center($0, size: size) } ?? shown }
            values[0] = shown
            layer.removeAnimation(forKey: "slide")
            layer.position = center(end, size: size)
            let animation = CAKeyframeAnimation(keyPath: "position")
            animation.values = values.map { NSValue(point: $0) }
            animation.calculationMode = .linear
            animation.timingFunction = CAMediaTimingFunction(name: .linear)
            animation.duration = motion.duration
            animation.beginTime = layer.convertTime(began, from: nil)
            layer.add(animation, forKey: "slide")
            animateDepth(layer, frames: samples.compactMap { $0[wid] }, duration: motion.duration, began: animation.beginTime)
            if wid == fadingWindow {
                var opacities = progress.map { Float(opacity($0)) }
                opacities[0] = layer.presentation()?.opacity ?? layer.opacity
                layer.removeAnimation(forKey: "fade")
                layer.opacity = opacities[steps]
                let fade = CAKeyframeAnimation(keyPath: "opacity")
                fade.values = opacities
                fade.calculationMode = .linear
                fade.timingFunction = CAMediaTimingFunction(name: .linear)
                fade.duration = animation.duration
                fade.beginTime = animation.beginTime
                layer.add(fade, forKey: "fade")
            }
        }
        CATransaction.commit()
        CATransaction.flush()
    }

    /// Stops any slide where it is on screen and returns the images' frames
    /// there (a new swipe catching a landing in flight).
    func freeze() -> [UInt32: Rect] {
        var frames: [UInt32: Rect] = [:]
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (wid, layer) in layers {
            let position = layer.presentation()?.position ?? layer.position
            layer.removeAnimation(forKey: "slide")
            layer.zPosition = layer.presentation()?.zPosition ?? layer.zPosition
            layer.removeAnimation(forKey: "depth")
            layer.position = position
            let size = layer.bounds.size
            frames[wid] = Rect(x: position.x - size.width / 2 + screenFrame.minX,
                               y: mainHeight - screenFrame.minY - position.y - size.height / 2,
                               width: size.width, height: size.height)
        }
        CATransaction.commit()
        return frames
    }

    /// Adds images for `ids` that have none yet, behind the others, each at
    /// `frame(wid)` when it is ready (skipped if that is nil). Best effort:
    /// a window that cannot be captured keeps showing nothing.
    func capture(more ids: Set<UInt32>, at frame: @escaping @MainActor (UInt32) -> Rect?) async {
        let missing = ids.subtracting(layers.keys)
        guard !missing.isEmpty, let root, let screen, window != nil else { return }
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) else { return }
        let scale = screen.backingScaleFactor
        let tasks = content.windows.filter { missing.contains($0.windowID) }.map { item in
            // Listed just now, so the listed bounds are current.
            (item, Task { try await self.captureWindow(item, frame: item.frame, scale: scale) })
        }
        for (item, task) in tasks {
            guard let snapshot = try? await task.value else { continue }
            // The overlay may have gone (or been replaced) meanwhile.
            guard self.root === root, window != nil, layers[item.windowID] == nil,
                  let place = frame(item.windowID) else { continue }
            let layer = CALayer()
            layer.actions = Self.noActions
            layer.frame = local(Rect(x: place.x, y: place.y, width: item.frame.width, height: item.frame.height))
            layer.zPosition = depth(place)
            layer.isHidden = indicatorOnly
            Self.install(snapshot, on: layer, scale: scale, active: false)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            root.insertSublayer(layer, at: 0)
            CATransaction.commit()
            layers[item.windowID] = layer
            captured[item.windowID] = Rect(x: item.frame.minX, y: item.frame.minY,
                                           width: item.frame.width, height: item.frame.height)
        }
    }

    /// Sets one image's opacity at once (finger tracking).
    func setOpacity(_ wid: UInt32, _ value: Double) {
        guard let layer = layers[wid] else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeAnimation(forKey: "fade")
        layer.opacity = Float(value)
        CATransaction.commit()
    }

    /// Animates one image's opacity from what is on screen now.
    func fade(_ wid: UInt32, to value: Double, duration: Double) {
        guard let layer = layers[wid] else { return }
        let from = layer.presentation()?.opacity ?? layer.opacity
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeAnimation(forKey: "fade")
        layer.opacity = Float(value)
        if duration > 0, from != Float(value) {
            let animation = CABasicAnimation(keyPath: "opacity")
            animation.fromValue = from
            animation.toValue = Float(value)
            animation.duration = duration
            animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer.add(animation, forKey: "fade")
        }
        CATransaction.commit()
        CATransaction.flush()
    }

    /// Slides images from wherever they are on screen now (including mid-slide).
    func slide(to frames: [UInt32: Rect], duration: Double, easeIn: Bool = false) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (wid, layer) in layers {
            guard let frame = frames[wid] else { continue }
            let from = layer.presentation()?.position ?? layer.position
            let to = center(frame, size: layer.bounds.size)
            layer.removeAnimation(forKey: "depth")
            layer.zPosition = depth(frame)
            layer.removeAnimation(forKey: "slide")
            layer.position = to
            guard duration > 0, from != to else { continue }
            let animation = CABasicAnimation(keyPath: "position")
            animation.fromValue = NSValue(point: from)
            animation.toValue = NSValue(point: to)
            animation.duration = duration
            animation.timingFunction = CAMediaTimingFunction(name: easeIn ? .easeInEaseOut : .easeOut)
            layer.add(animation, forKey: "slide")
        }
        CATransaction.commit()
        CATransaction.flush()
    }

    /// Slides images along `path` (frames at fraction 0…1 of the way) with
    /// `spring`'s motion, ending exactly on `frames`. Unlike `slide(to:)`,
    /// images whose straight-line distances differ still move together at
    /// the path's speed. The animation runs in the render server, so main
    /// thread work after this call cannot stall it.
    func slide(along path: (Double) -> [UInt32: Rect], to frames: [UInt32: Rect], spring: SlotSwipe.Spring) {
        let duration = spring.duration
        guard duration > 0 else { place(frames); return }
        // One sample per 120 Hz frame; the spring's own timing, so linear between them.
        let steps = max(8, Int((duration * 120).rounded(.up)))
        let samples = (0...steps).map { path(spring.fraction(at: duration * Double($0) / Double(steps))) }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (wid, layer) in layers {
            guard let frame = frames[wid] else { continue }
            let size = layer.bounds.size
            let from = layer.presentation()?.position ?? layer.position
            let to = center(frame, size: size)
            layer.removeAnimation(forKey: "slide")
            layer.position = to
            var values = samples.map { $0[wid].map { center($0, size: size) } ?? from }
            values[0] = from
            values[steps] = to
            animateDepth(layer, frames: samples.compactMap { $0[wid] }, duration: duration)
            guard values.contains(where: { $0 != to }) else { continue }
            let animation = CAKeyframeAnimation(keyPath: "position")
            animation.values = values.map { NSValue(point: $0) }
            animation.calculationMode = .linear
            animation.duration = duration
            animation.timingFunction = CAMediaTimingFunction(name: .linear)
            layer.add(animation, forKey: "slide")
        }
        CATransaction.commit()
        CATransaction.flush()
    }

    /// Calls `tick` once per refresh of the overlay's display, just before the
    /// frame is composed. Image moves made there land on every frame evenly;
    /// a free-running timer beats against the refresh and moves them unevenly.
    func startFrameClock(_ tick: @escaping @MainActor (CADisplayLink) -> Void) {
        guard frameClock == nil, let screen else { return }
        frameClock = FrameClock(screen: screen, tick: tick)
    }

    func stopFrameClock() {
        frameClock?.invalidate()
        frameClock = nil
    }

    func hide() {
        stopFrameClock()
        window?.orderOut(nil)
        window = nil
        layers.removeAll()
        root = nil; tabIndicator = nil
    }

    // MARK: gesture indicator

    /// Drops the screenshots for a gesture that does not move any window;
    /// applies now or once the capture is ready.
    func showIndicatorOnly() {
        indicatorOnly = true
        applyIndicatorOnly()
    }

    private func applyIndicatorOnly() {
        guard indicatorOnly, let window, let root else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        root.contents = nil
        for layer in layers.values { layer.isHidden = true }
        CATransaction.commit()
        window.isOpaque = false
        window.backgroundColor = .clear
    }

    /// Follows the fingers while a swipe acts without moving the window
    /// (closing a tab, opening a new window): a pill
    /// moves in with the fingers, its ring filling until `threshold`, where
    /// it takes the style's colour (release acts).
    func trackIndicator(_ style: GestureIndicatorStyle, window wid: UInt32, progress: Double, threshold: Double) {
        indicator(style, for: wid)?.update(progress: progress, threshold: threshold)
    }

    /// Released early: the pill slips back out.
    func retractIndicator(duration: Double) {
        tabIndicator?.retract(duration: duration)
    }

    /// The gesture changed what it does: the current pill slips away and
    /// the next `trackIndicator` brings in a new one.
    func replaceIndicator(duration: Double) {
        guard let old = tabIndicator else { return }
        tabIndicator = nil
        old.retract(duration: duration)
        let pill = old.pill
        DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.05) { pill.removeFromSuperlayer() }
    }

    private func indicator(_ style: GestureIndicatorStyle, for wid: UInt32) -> GestureIndicator? {
        if let tabIndicator { return tabIndicator }
        guard let root, let frame = captured[wid], layers[wid] != nil else { return nil }
        let indicator = GestureIndicator(style: style, window: local(frame),
                                         scale: Double(screen?.backingScaleFactor ?? 2))
        indicator.pill.zPosition = 1_000_000
        root.addSublayer(indicator.pill)
        tabIndicator = indicator
        return indicator
    }

    /// Complete the ring before the committed hint fades.
    func finishGestureIndicator(committed: Bool, quickFlick: Bool = false) {
        guard committed else { fadeOut(); return }
        let hold = 0.12
        let fade = 0.30
        tabIndicator?.finishProgress(duration: quickFlick ? 0.06 : hold)
        fadeOut(duration: fade, hold: hold)
    }

    /// Fades the overlay out over the real windows, then removes it. The
    /// transition is finished at once: a new swipe can start during the fade,
    /// and its capture leaves the fading overlay out.
    func fadeOut(duration: Double = 0.18, hold: Double = 0) {
        stopFrameClock()
        guard let overlay = window else { return }
        window = nil
        layers.removeAll()
        root = nil; tabIndicator = nil
        guard duration > 0 else { overlay.orderOut(nil); return }
        let number = CGWindowID(overlay.windowNumber)
        Self.fading.insert(number)
        func fade() {
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = duration
                context.timingFunction = CAMediaTimingFunction(name: hold > 0 ? .easeInEaseOut : .easeOut)
                overlay.animator().alphaValue = 0
            }, completionHandler: {
                MainActor.assumeIsolated {
                    overlay.orderOut(nil)
                    Self.fading.remove(number)
                }
            })
        }
        if hold > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + hold) { fade() }
        } else {
            fade()
        }
    }

    private static let level = NSWindow.Level.floating

    /// Overlays still fading out; later captures must not see them.
    private static var fading: Set<CGWindowID> = []

    /// Layer center that places a captured image of `size` at `frame`'s
    /// top-left corner. Using `size` rather than `frame.size` keeps windows
    /// that round their size (e.g. Terminal's whole text rows) aligned to
    /// their real top-left corner when landing on layout targets.
    nonisolated static func layerCenter(_ frame: Rect, size: CGSize,
                                        screenFrame: CGRect, mainHeight: Double) -> CGPoint {
        CGPoint(x: frame.x - screenFrame.minX + size.width / 2,
                y: mainHeight - frame.y - size.height / 2 - screenFrame.minY)
    }

    private func center(_ frame: Rect, size: CGSize) -> CGPoint {
        Self.layerCenter(frame, size: size, screenFrame: screenFrame, mainHeight: mainHeight)
    }

    private func local(_ frame: Rect) -> CGRect {
        CGRect(x: frame.x - screenFrame.minX,
               y: mainHeight - frame.y - frame.height - screenFrame.minY,
               width: frame.width, height: frame.height)
    }

    private static let noActions: [String: any CAAction] = ["position": NSNull(), "bounds": NSNull(),
                                                            "contents": NSNull(), "frame": NSNull()]
    enum Failure: Error { case permission, display, missingWindow, memoryBudget, noImage }
}

/// Display link target. The link retains its target until invalidated.
@MainActor private final class FrameClock: NSObject {
    private var link: CADisplayLink?
    private let tick: @MainActor (CADisplayLink) -> Void

    init(screen: NSScreen, tick: @escaping @MainActor (CADisplayLink) -> Void) {
        self.tick = tick
        super.init()
        let link = screen.displayLink(target: self, selector: #selector(step(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    @objc private func step(_ link: CADisplayLink) { tick(link) }

    func invalidate() {
        link?.invalidate()
        link = nil
    }
}

/// What a gesture indicator says and how it moves.
struct GestureIndicatorStyle {
    let label: String
    let armedLabel: String
    /// A plus instead of a cross in the ring.
    let plus: Bool
    let armedColor: CGColor
    /// The way the pill moves into place with the fingers, in layer space
    /// (y up): (0, 1) rises, (0, -1) comes down, (1, 0) slides right.
    var direction: CGVector

    static let minimize = GestureIndicatorStyle(label: "Minimize", armedLabel: "Release to Minimize",
        plus: false, armedColor: NSColor.systemBlue.cgColor, direction: CGVector(dx: -1, dy: 0))
    static let closeTab = GestureIndicatorStyle(label: "Close Tab", armedLabel: "Release to Close",
                                                plus: false, armedColor: NSColor.systemRed.withAlphaComponent(0.95).cgColor,
                                                direction: CGVector(dx: 0, dy: 1))
    static let newWindow = GestureIndicatorStyle(label: "New Window", armedLabel: "Release for New Window", plus: true,
                                                 armedColor: NSColor.systemBlue.withAlphaComponent(0.95).cgColor,
                                                 direction: CGVector(dx: 0, dy: -1))
    /// Down then right: the pill slides in from the left.
    static let closeTabTurn = GestureIndicatorStyle(label: "Close Tab", armedLabel: "Release to Close",
                                                    plus: false, armedColor: closeTab.armedColor,
                                                    direction: CGVector(dx: 1, dy: 0))
}

/// Gesture feedback drawn over a window's snapshot. All geometry is in the
/// overlay's (bottom-left) layer space.
@MainActor final class GestureIndicator {
    let pill = CALayer()
    private let track = CAShapeLayer()
    private let ring = CAShapeLayer()
    private let cross = CAShapeLayer()
    private let label = CATextLayer()
    private let rest: CGPoint
    private let style: GestureIndicatorStyle
    private var armed = false

    private static let height = 48.0
    private static let rise = 28.0
    private static let idle = NSColor(white: 0.1, alpha: 0.82).cgColor
    private static let font = NSFont.systemFont(ofSize: 15, weight: .semibold)
    /// Where the pill waits before it moves in (it travels with the fingers).
    private var away: CGPoint { offset(-Self.rise) }

    /// `rest` moved `distance` along the style's direction.
    private func offset(_ distance: Double) -> CGPoint {
        CGPoint(x: rest.x + style.direction.dx * distance, y: rest.y + style.direction.dy * distance)
    }

    init(style: GestureIndicatorStyle, window: CGRect, scale: Double) {
        self.style = style
        let off: [String: any CAAction] = ["position": NSNull(), "bounds": NSNull(), "opacity": NSNull(),
                                           "transform": NSNull(), "backgroundColor": NSNull(), "strokeEnd": NSNull(),
                                           "string": NSNull(), "contents": NSNull()]
        // Wide enough for the longest label.
        let text = [style.label, style.armedLabel]
            .map { ($0 as NSString).size(withAttributes: [.font: Self.font]).width }.max() ?? 100
        let size = CGSize(width: Self.height + ceil(text) + 22, height: Self.height)
        // Upper part of the window, where the tab bar is.
        rest = CGPoint(x: window.midX, y: window.maxY - min(140, max(size.height, window.height * 0.28)))
        pill.bounds = CGRect(origin: .zero, size: size)
        pill.position = away
        pill.cornerRadius = size.height / 2
        pill.backgroundColor = Self.idle
        pill.borderColor = NSColor(white: 1, alpha: 0.18).cgColor
        pill.borderWidth = 1
        pill.shadowColor = NSColor.black.cgColor
        pill.shadowOpacity = 0.35
        pill.shadowRadius = 12
        pill.shadowOffset = CGSize(width: 0, height: -4)
        pill.shadowPath = CGPath(roundedRect: pill.bounds, cornerWidth: size.height / 2, cornerHeight: size.height / 2, transform: nil)
        pill.opacity = 0
        pill.actions = off

        let center = CGPoint(x: size.height / 2, y: size.height / 2)
        // From 12 o'clock, filling clockwise (layer space is y-up).
        let clockwise = CGMutablePath()
        clockwise.addArc(center: center, radius: 13, startAngle: .pi / 2, endAngle: .pi / 2 - 2 * .pi, clockwise: true)
        for (layer, color) in [(track, NSColor(white: 1, alpha: 0.25)), (ring, NSColor.white)] {
            layer.frame = pill.bounds
            layer.path = clockwise
            layer.fillColor = nil
            layer.strokeColor = color.cgColor
            layer.lineWidth = 2.5
            layer.lineCap = .round
            layer.actions = off
            pill.addSublayer(layer)
        }
        ring.strokeEnd = 0

        let cp = CGMutablePath()
        if style.plus {
            cp.move(to: CGPoint(x: center.x - 6, y: center.y)); cp.addLine(to: CGPoint(x: center.x + 6, y: center.y))
            cp.move(to: CGPoint(x: center.x, y: center.y - 6)); cp.addLine(to: CGPoint(x: center.x, y: center.y + 6))
        } else {
            cp.move(to: CGPoint(x: center.x - 5, y: center.y - 5)); cp.addLine(to: CGPoint(x: center.x + 5, y: center.y + 5))
            cp.move(to: CGPoint(x: center.x - 5, y: center.y + 5)); cp.addLine(to: CGPoint(x: center.x + 5, y: center.y - 5))
        }
        cross.frame = pill.bounds
        cross.path = cp
        cross.strokeColor = NSColor.white.cgColor
        cross.lineWidth = 2.5
        cross.lineCap = .round
        cross.actions = off
        pill.addSublayer(cross)

        label.frame = CGRect(x: size.height - 2, y: (size.height - 20) / 2 - 1, width: size.width - size.height - 10, height: 20)
        label.font = Self.font
        label.fontSize = 15
        label.foregroundColor = NSColor.white.cgColor
        label.alignmentMode = .left
        label.contentsScale = scale
        label.actions = off
        label.string = style.label
        pill.addSublayer(label)
    }

    func update(progress: Double, threshold: Double) {
        let p = max(0, progress)
        let fill = min(1, p / max(0.01, threshold))
        let appear = min(1, p / max(0.01, threshold * 0.4))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pill.opacity = Float(appear)
        pill.position = offset(-Self.rise * (1 - fill) + max(0, p - threshold) * 12)
        let scale = 0.9 + 0.1 * fill
        pill.transform = CATransform3DMakeScale(scale, scale, 1)
        ring.strokeEnd = fill
        CATransaction.commit()
        setArmed(p >= threshold)
    }

    private func setArmed(_ value: Bool) {
        guard value != armed else { return }
        armed = value
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        label.string = value ? style.armedLabel : style.label
        pill.backgroundColor = value ? style.armedColor : Self.idle
        CATransaction.commit()
        let flash = CABasicAnimation(keyPath: "backgroundColor")
        flash.fromValue = value ? Self.idle : style.armedColor
        flash.toValue = value ? style.armedColor : Self.idle
        flash.duration = 0.12
        pill.add(flash, forKey: "armed")
    }

    func finishProgress(duration: Double) {
        let fill = ring.presentation()?.strokeEnd ?? ring.strokeEnd
        let animation = CABasicAnimation(keyPath: "strokeEnd")
        animation.fromValue = fill
        animation.toValue = 1
        animation.duration = duration
        animation.timingFunction = CAMediaTimingFunction(name: .easeOut)

        ring.strokeEnd = 1
        if fill < 1 {
            ring.add(animation, forKey: "strokeEnd")
        }
    }

    func retract(duration: Double) {
        let ease = CAMediaTimingFunction(name: .easeOut)
        let moves: [(CALayer, String, Any)] = [(pill, "opacity", 0.0), (pill, "position", NSValue(point: away))]
        for (layer, key, to) in moves {
            let animation = CABasicAnimation(keyPath: key)
            animation.fromValue = layer.presentation()?.value(forKeyPath: key) ?? layer.value(forKeyPath: key)
            animation.toValue = to
            animation.duration = max(0.01, duration)
            animation.timingFunction = ease
            layer.setValue(to, forKeyPath: key)
            layer.add(animation, forKey: "retract-" + key)
        }
        CATransaction.flush()
    }
}
