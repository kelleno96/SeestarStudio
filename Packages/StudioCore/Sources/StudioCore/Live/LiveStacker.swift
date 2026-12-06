import Foundation

/// A quick-look running stack for watching a target build up during a live session. Deliberately simple:
/// half-resolution, no calibration, plain average after star alignment, auto-stretched. The real stack is made
/// afterwards from the saved frames.
public final class LiveStacker: @unchecked Sendable {
    public struct Snapshot: Sendable {
        public var image: Image            // stretched, display-ready
        public var frames: Int
        public var rejected: Int
        public var seconds: Double         // integration time in the stack
    }

    public let target: String
    private let lock = NSLock()
    private var sum: [Float] = []
    private var count: [Float] = []        // frames covering each pixel (field rotation leaves corners uncovered)
    private var width = 0, height = 0
    private var refStars: [(Double, Double)] = []
    private var refLevels: [Float] = []
    private(set) public var frames = 0
    private(set) public var rejected = 0
    private(set) public var seconds = 0.0

    public init(target: String) { self.target = target }

    public enum AddResult: Sendable { case added, rejected(String) }

    /// Align and add one raw exposure. Thread-safe; frames are added one at a time.
    public func add(_ e: RigExposure, maxEdge: Int = 1920) -> AddResult {
        let rgb = GPU.shared.debayer(e.cfa, pattern: e.header.bayerPattern ?? SeestarRig.bayerPattern).downsampled(maxEdge: maxEdge)
        let stars = StarDetector.detect(rgb.luminance(), maxStars: 300).stars.map { ($0.x, $0.y) }
        let levels = (0..<rgb.channels).map { Stats.median(Stats.sample(rgb, channel: $0, maxSamples: 50_000)) }
        lock.lock(); defer { lock.unlock() }
        if frames == 0 {
            guard stars.count >= 10 else { rejected += 1; return .rejected("only \(stars.count) stars") }
            width = rgb.width; height = rgb.height
            sum = rgb.data; refStars = stars; refLevels = levels
            count = [Float](repeating: 1, count: rgb.width * rgb.height)
            frames = 1; seconds = e.header.exposure ?? 0
            return .added
        }
        guard let m = StarMatcher.match(from: stars, to: refStars), m.rms < 2 else {
            rejected += 1; return .rejected("couldn't align")
        }
        let warped = GPU.shared.warpLanczos(rgb, inverse: m.transform.inverse, outWidth: width, outHeight: height)
        let ps = width * height
        warped.data.withUnsafeBufferPointer { w in
            // A pixel counts as covered when the warp put real data there (outside the rotated frame it's NaN).
            for i in 0..<ps where w[i].isFinite && w[ps + i].isFinite { count[i] += 1 }
            for c in 0..<min(3, rgb.channels) {
                let shift = refLevels[c] - levels[c]       // keep the sky level steady as it brightens / darkens
                for i in 0..<ps where w[i].isFinite && w[ps + i].isFinite { sum[c * ps + i] += w[c * ps + i] + shift }
            }
        }
        frames += 1; seconds += e.header.exposure ?? 0
        return .added
    }

    /// Average of everything so far, auto-stretched.
    public func snapshot() -> Snapshot? {
        lock.lock()
        guard frames > 0 else { lock.unlock(); return nil }
        let ps = width * height
        var data = [Float](repeating: 0, count: ps * 3)
        for c in 0..<3 { for i in 0..<ps { data[c * ps + i] = sum[c * ps + i] / max(1, count[i]) } }
        var img = Image(width: width, height: height, channels: 3, data: data)
        let cov = Image(width: width, height: height, channels: 1, data: count)
        let s = Snapshot(image: img, frames: frames, rejected: rejected, seconds: seconds)
        lock.unlock()
        // Show only the part most frames cover, as the real stack will (field rotation eats the corners).
        if s.frames > 3, let r = AutoCrop.rect(coverage: cov, minFraction: 0.6) { img = img.cropped(r) }
        var out = s
        out.image = Stretch.auto(img)
        return out
    }
}
