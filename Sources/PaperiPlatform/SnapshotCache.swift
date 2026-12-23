import AppKit

/// Images from recent swipes, kept in memory for a short time so the next
/// swipe need not wait for them. The real windows stay on screen: a cached
/// image is only ever shown inside the swipe overlay, and is captured again
/// after the landing.
@MainActor final class SnapshotCache {
    /// Everything that changes how a window's image looks, other than its
    /// content. An image is reused only if all of it still holds.
    struct Key: Equatable {
        var width: Double
        var height: Double
        /// The key window's shadow is larger, and is part of a native image.
        var active: Bool
        var style: LiveConfig.SnapshotStyle
        var scale: Double
        var appearance: String
    }

    /// A window drawn in the backdrop. The backdrop is reused only while the
    /// same windows are in the same places and order.
    struct Area: Equatable {
        var id: UInt32
        var frame: CGRect
    }

    struct BackdropKey: Equatable {
        var display: UInt32
        var scale: Double
        var appearance: String
        var areas: [Area]
    }

    struct Entry {
        let snapshot: SnapshotTransition.WindowSnapshot
        let key: Key
        let takenAt: Double
    }

    private struct Backdrop {
        let image: CGImage
        let key: BackdropKey
        let takenAt: Double
    }

    /// The active window is what the user is looking at and working in, so an
    /// old image of it would be noticed; only quick repeat swipes reuse one.
    static let activeMaxAge = 1.0
    static let maxAge = 60.0

    let byteLimit: Int
    private var entries: [UInt32: Entry] = [:]
    private var backdropEntry: Backdrop?
    private var expiry: Task<Void, Never>?

    init(byteLimit: Int = 192 * 1024 * 1024) { self.byteLimit = byteLimit }

    var bytes: Int {
        entries.values.reduce(backdropEntry.map { $0.image.bytesPerRow * $0.image.height } ?? 0) { $0 + $1.snapshot.bytes }
    }

    func window(_ id: UInt32, key: Key, now: Double = ProcessInfo.processInfo.systemUptime) -> Entry? {
        guard let entry = entries[id], entry.key == key,
              now - entry.takenAt <= (key.active ? Self.activeMaxAge : Self.maxAge) else { return nil }
        return entry
    }

    func backdrop(key: BackdropKey, now: Double = ProcessInfo.processInfo.systemUptime) -> (image: CGImage, takenAt: Double)? {
        guard let entry = backdropEntry, entry.key == key, now - entry.takenAt <= Self.maxAge else { return nil }
        return (entry.image, entry.takenAt)
    }

    func store(_ snapshot: SnapshotTransition.WindowSnapshot, window id: UInt32, key: Key, takenAt: Double) {
        entries[id] = Entry(snapshot: snapshot, key: key, takenAt: takenAt)
        trim(now: takenAt)
    }

    func store(backdrop image: CGImage, key: BackdropKey, takenAt: Double) {
        backdropEntry = Backdrop(image: image, key: key, takenAt: takenAt)
        trim(now: takenAt)
    }

    func clear() {
        expiry?.cancel(); expiry = nil
        entries.removeAll()
        backdropEntry = nil
    }

    /// Drops expired images, then the oldest windows over the byte limit.
    private func trim(now: Double) {
        entries = entries.filter { now - $0.value.takenAt <= Self.maxAge }
        if let backdropEntry, now - backdropEntry.takenAt > Self.maxAge { self.backdropEntry = nil }
        while bytes > byteLimit, let oldest = entries.min(by: { $0.value.takenAt < $1.value.takenAt }) {
            entries.removeValue(forKey: oldest.key)
        }
        // Idle: release the memory rather than hold screenshots indefinitely.
        expiry?.cancel()
        expiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.maxAge))
            guard !Task.isCancelled else { return }
            self?.clear()
        }
    }
}
