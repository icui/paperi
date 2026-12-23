import AppKit
import Testing
@testable import PaperiPlatform

@MainActor
struct SnapshotCacheTests {
    private func image() -> CGImage {
        CGContext(data: nil, width: 10, height: 10, bitsPerComponent: 8, bytesPerRow: 40,
                  space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.makeImage()!
    }
    private func snapshot() -> SnapshotTransition.WindowSnapshot { .init(image: image(), content: nil, imageScale: 2) }
    private func key(width: Double = 800, active: Bool = false) -> SnapshotCache.Key {
        .init(width: width, height: 600, active: active, style: .native, scale: 2, appearance: "light")
    }
    private func backdropKey(_ areas: [SnapshotCache.Area]) -> SnapshotCache.BackdropKey {
        .init(display: 1, scale: 2, appearance: "light", areas: areas)
    }

    @Test func reusesOnlyAnImageThatStillLooksTheSame() {
        let cache = SnapshotCache()
        cache.store(snapshot(), window: 1, key: key(), takenAt: 100)
        #expect(cache.window(1, key: key(), now: 101) != nil)
        #expect(cache.window(2, key: key(), now: 101) == nil)
        #expect(cache.window(1, key: key(width: 801), now: 101) == nil)
        #expect(cache.window(1, key: key(active: true), now: 101) == nil)
        var other = key(); other.style = .simple
        #expect(cache.window(1, key: other, now: 101) == nil)
        other = key(); other.appearance = "dark"
        #expect(cache.window(1, key: other, now: 101) == nil)
    }

    @Test func activeWindowExpiresFirst() {
        let cache = SnapshotCache()
        cache.store(snapshot(), window: 1, key: key(active: true), takenAt: 100)
        cache.store(snapshot(), window: 2, key: key(), takenAt: 100)
        #expect(cache.window(1, key: key(active: true), now: 101) != nil)
        #expect(cache.window(1, key: key(active: true), now: 101.1) == nil)
        #expect(cache.window(2, key: key(), now: 160) != nil)
        #expect(cache.window(2, key: key(), now: 160.1) == nil)
    }

    @Test func backdropNeedsTheSameWindowsInTheSameOrder() {
        let cache = SnapshotCache()
        let a = SnapshotCache.Area(id: 1, frame: CGRect(x: 0, y: 0, width: 10, height: 10))
        let b = SnapshotCache.Area(id: 2, frame: CGRect(x: 5, y: 0, width: 10, height: 10))
        cache.store(backdrop: image(), key: backdropKey([a, b]), takenAt: 100)
        #expect(cache.backdrop(key: backdropKey([a, b]), now: 101) != nil)
        #expect(cache.backdrop(key: backdropKey([b, a]), now: 101) == nil)
        #expect(cache.backdrop(key: backdropKey([a]), now: 101) == nil)
        var moved = b; moved.frame.origin.x += 1
        #expect(cache.backdrop(key: backdropKey([a, moved]), now: 101) == nil)
        #expect(cache.backdrop(key: backdropKey([a, b]), now: 161) == nil)
    }

    @Test func evictsTheOldestWindowOverTheLimitAndClears() {
        let size = snapshot().bytes
        let cache = SnapshotCache(byteLimit: size * 2)
        for id in UInt32(1)...3 { cache.store(snapshot(), window: id, key: key(), takenAt: 100 + Double(id)) }
        #expect(cache.bytes == size * 2)
        #expect(cache.window(1, key: key(), now: 104) == nil)
        #expect(cache.window(3, key: key(), now: 104) != nil)
        cache.clear()
        #expect(cache.bytes == 0)
        #expect(cache.window(3, key: key(), now: 104) == nil)
    }
}
