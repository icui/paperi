import AppKit
import CoreMedia
import IOSurface

/// A captured image in an IOSurface. Layers show it without copying: a
/// `CGImage` is uploaded to the render server every time a swipe shows it
/// (up to ~130 MB), which held up the first frames.
struct SnapshotPixels: @unchecked Sendable {
    /// 32-bit premultiplied BGRA; never written after capture.
    let surface: IOSurface

    init(surface: IOSurface) { self.surface = surface }

    init?(_ sample: CMSampleBuffer) {
        guard let buffer = CMSampleBufferGetImageBuffer(sample),
              CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue() else { return nil }
        self.surface = unsafeBitCast(surface, to: IOSurface.self)
    }

    var width: Int { surface.width }
    var height: Int { surface.height }
    var bytes: Int { surface.allocationSize }

    /// Calls `body` with a reader of the alpha at a pixel (top-left origin, in bounds).
    func readAlpha<T>(_ body: ((_ x: Int, _ y: Int) -> UInt8) -> T) -> T {
        surface.lock(options: .readOnly, seed: nil)
        defer { surface.unlock(options: .readOnly, seed: nil) }
        let base = surface.baseAddress.assumingMemoryBound(to: UInt8.self), stride = surface.bytesPerRow
        return body { x, y in base[y * stride + x * 4 + 3] }
    }
}

/// Native screenshots include framing outside the AX window rectangle. Locate
/// the opaque content on the two centre lines rather than assuming symmetric
/// shadow padding. Translucent/nonstandard windows must use the fallback path.
enum WindowSnapshotGeometry {
    static func contentRect(in image: SnapshotPixels, size: CGSize) -> CGRect? {
        let width = image.width, height = image.height
        let expectedWidth = Int(size.width.rounded()), expectedHeight = Int(size.height.rounded())
        guard width >= expectedWidth, height >= expectedHeight,
              expectedWidth > 0, expectedHeight > 0,
              let (horizontal, vertical) = image.readAlpha({ alpha -> (Range<Int>, Range<Int>)? in
                  guard let across = opaqueSpan(width, { alpha($0, height / 2) }),
                        let down = opaqueSpan(height, { alpha(width / 2, $0) }) else { return nil }
                  return (across, down)
              }),
              horizontal.count == expectedWidth, vertical.count == expectedHeight else { return nil }
        return CGRect(x: horizontal.lowerBound, y: vertical.lowerBound, width: expectedWidth, height: expectedHeight)
    }

    private static func opaqueSpan(_ count: Int, _ alpha: (Int) -> UInt8) -> Range<Int>? {
        guard let first = (0..<count).first(where: { alpha($0) == 255 }),
              let last = (0..<count).last(where: { alpha($0) == 255 }) else { return nil }
        return first..<(last + 1)
    }
}
