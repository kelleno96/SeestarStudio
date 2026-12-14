import Foundation

/// A quick-look running stack for watching a target build up during a live session. Deliberately simple:
/// half-resolution, no calibration, plain average after star alignment, auto-stretched. Frames with trailed
/// stars are left out, and so are satellite, aeroplane and meteor streaks. The real stack is made afterwards
/// from the saved frames.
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
    /// Median star elongation of each frame in the stack, to spot a trailed one (wind, a bump, tracking).
    private var eccentricities: [Double] = []
    /// Streaks masked out so far.
    private(set) public var streaksMasked = 0

    public init(target: String) { self.target = target }

    public enum AddResult: Sendable { case added, rejected(String) }

    /// Align and add one raw exposure. Thread-safe; frames are added one at a time.
    public func add(_ e: RigExposure, maxEdge: Int = 1920) -> AddResult {
        let rgb = GPU.shared.debayer(e.cfa, pattern: e.header.bayerPattern ?? SeestarRig.bayerPattern).downsampled(maxEdge: maxEdge)
        let found = StarDetector.detect(rgb.luminance(), maxStars: 300).stars
        let stars = found.map { ($0.x, $0.y) }
        let ecc = found.count >= 10 ? Stats.median(found.map { Float($0.eccentricity) }) : 0
        let levels = (0..<rgb.channels).map { Stats.median(Stats.sample(rgb, channel: $0, maxSamples: 50_000)) }
        lock.lock(); defer { lock.unlock() }
        if frames == 0 {
            guard stars.count >= 10 else { rejected += 1; return .rejected("only \(stars.count) stars") }
            width = rgb.width; height = rgb.height
            refStars = stars; refLevels = levels
            let ps = rgb.width * rgb.height
            sum = rgb.data; count = [Float](repeating: 1, count: ps)
            // A streak in the first frame: leave those pixels for later frames to fill.
            let streaks = StreakDetector.detect(rgb.luminance(), bin: 1)
            if !streaks.isEmpty {
                var hide = [Bool](repeating: false, count: ps)
                for st in streaks { st.rasterize(width: width, rows: 0, height, into: &hide) }
                for i in 0..<ps where hide[i] { count[i] = 0; for c in 0..<rgb.channels { sum[c * ps + i] = 0 } }
                streaksMasked += streaks.count
            }
            frames = 1; seconds = e.header.exposure ?? 0
            eccentricities = [Double(ecc)]
            return .added
        }
        // Trailed stars: clearly more elongated than this stack's frames usually are (field rotation and the
        // optics make every frame a little elongated, so judge against the typical frame, not a fixed number).
        let typical = Double(Stats.median(eccentricities.map(Float.init)))
        if ecc > 0, Double(ecc) > max(0.75, min(0.9, typical + 0.12)) {
            rejected += 1; return .rejected(String(format: "trailed stars (e = %.2f vs typical %.2f)", ecc, typical))
        }
        guard let m = StarMatcher.match(from: stars, to: refStars), m.rms < 2 else {
            rejected += 1; return .rejected("couldn't align")
        }
        let warped = GPU.shared.warpLanczos(rgb, inverse: m.transform.inverse, outWidth: width, outHeight: height)
        let ps = width * height
        // Streaks, found in the aligned frame. A masked pixel is only left out where this frame is brighter
        // than the stack so far: something that's in every frame (a nebula filament) stays in.
        var hide: [Bool]? = nil
        let lumW = warped.luminance()
        let streaks = StreakDetector.detect(lumW, bin: 1)
        if !streaks.isEmpty {
            var hm = [Bool](repeating: false, count: ps)
            for st in streaks { st.rasterize(width: width, rows: 0, height, into: &hm) }
            let noise = StarDetector.background(lumW).noise
            // The stack's own luminance there, back on this frame's sky level, weighted as `luminance()` is.
            let lw: [Float] = rgb.channels >= 3 ? [0.2126, 0.7152, 0.0722] : [1]
            for i in 0..<ps where hm[i] {
                guard count[i] > 0 else { hm[i] = false; continue }       // nothing else here yet: keep it
                var mean: Float = 0
                for c in lw.indices { mean += lw[c] * (sum[c * ps + i] / count[i] - refLevels[c] + levels[c]) }
                if lumW.data[i] - mean < 3 * noise { hm[i] = false }
            }
            hide = hm
            streaksMasked += streaks.count
        }
        warped.data.withUnsafeBufferPointer { w in
            // A pixel counts as covered when the warp put real data there (outside the rotated frame it's NaN).
            for i in 0..<ps where w[i].isFinite && w[ps + i].isFinite && !(hide?[i] ?? false) { count[i] += 1 }
            for c in 0..<min(3, rgb.channels) {
                let shift = refLevels[c] - levels[c]       // keep the sky level steady as it brightens / darkens
                for i in 0..<ps where w[i].isFinite && w[ps + i].isFinite && !(hide?[i] ?? false) { sum[c * ps + i] += w[c * ps + i] + shift }
            }
        }
        frames += 1; seconds += e.header.exposure ?? 0
        eccentricities.append(Double(ecc))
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
