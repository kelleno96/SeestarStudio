import Foundation

public enum RejectionMethod: String, Codable, CaseIterable, Sendable, Identifiable {
    case auto = "Automatic"
    case winsorized = "Winsorized sigma clipping"
    case sigma = "Sigma clipping"
    case percentile = "Percentile clipping"
    case none = "No rejection (average)"
    public var id: String { rawValue }
}

public struct IntegrationOptions: Codable, Hashable, Sendable {
    public var rejection: RejectionMethod = .auto
    public var kappaLow: Float = 4
    public var kappaHigh: Float = 3
    /// Saturation-aware combine: a frame that carries a clip mask does not contribute its clipped
    /// (saturated) pixels; the frames still contributing keep the existing weights and outlier
    /// rejection, so among unsaturated values the longest clean exposure naturally carries the most
    /// weight. Where every frame is clipped at a pixel, today's behaviour is kept. Defaults to off,
    /// so stacks without clip masks are bit-for-bit unchanged.
    public var excludeClipped: Bool = false
    public init() {}

    // Tolerant decode: settings.json written before this option existed must still load.
    private enum CodingKeys: String, CodingKey { case rejection, kappaLow, kappaHigh, excludeClipped }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        rejection = try c.decodeIfPresent(RejectionMethod.self, forKey: .rejection) ?? .auto
        kappaLow = try c.decodeIfPresent(Float.self, forKey: .kappaLow) ?? 4
        kappaHigh = try c.decodeIfPresent(Float.self, forKey: .kappaHigh) ?? 3
        excludeClipped = try c.decodeIfPresent(Bool.self, forKey: .excludeClipped) ?? false
    }
}

/// Per-pixel, per-channel saturation mask for one frame, packed one bit per pixel-channel
/// (plane-major: channel, then row, then column). Bit-packed so masks for many input frames stay
/// far inside the integrator's staging budget: ~3 MB per 24 MP RGB frame, not 75.
public struct ClipMask: Sendable {
    public let width: Int, height: Int, channels: Int
    var bits: [UInt8]

    /// FITS.read scales integer data to 0…1 and uint16's maximum lands at exactly 1.0; float frames are
    /// kept as-is and real data still tops out at 1.0. A clipped pixel therefore sits at the top of that
    /// range: anything within 1e-3 of full scale counts as clipped, which covers float files that rounded
    /// just below maximum without touching anything a linear stack could legitimately hold.
    public static let clipThreshold: Float = 0.999

    public init(width: Int, height: Int, channels: Int) {
        self.width = width; self.height = height; self.channels = channels
        bits = [UInt8](repeating: 0, count: (width * height * channels + 7) / 8)
    }

    /// Derive from the frame data itself rather than a header keyword: every sample at or above
    /// `threshold` (default: the top of the normalised range) is clipped. Kept per channel — one
    /// channel can clip while another does not.
    public static func derive(from img: Image, threshold: Float = clipThreshold) -> ClipMask {
        var m = ClipMask(width: img.width, height: img.height, channels: img.channels)
        img.data.withUnsafeBufferPointer { s in
            m.bits.withUnsafeMutableBufferPointer { b in
                for i in 0..<s.count where s[i] >= threshold { b[i >> 3] |= UInt8(1) << UInt8(i & 7) }
            }
        }
        return m
    }

    /// Build from an already-warped mask image (Lanczos output): samples ≥ 0.5 are clipped.
    public static func thresholded(_ img: Image) -> ClipMask { derive(from: img, threshold: 0.5) }

    /// `i` is a plane-local pixel index (y·width + x).
    @inline(__always) public func isSet(channel c: Int, pixel i: Int) -> Bool {
        let idx = c * width * height + i
        return (bits[idx >> 3] >> UInt8(idx & 7)) & 1 != 0
    }

    @inline(__always) mutating func set(channel c: Int, pixel i: Int) {
        let idx = c * width * height + i
        bits[idx >> 3] |= UInt8(1) << UInt8(idx & 7)
    }

    /// Plane `c` as a 0/1 image, for warping through the registration transform.
    public func planeImage(_ c: Int) -> Image {
        let n = width * height, base = c * n
        var d = [Float](repeating: 0, count: n)
        bits.withUnsafeBufferPointer { b in
            for i in 0..<n { d[i] = (b[(base + i) >> 3] >> UInt8((base + i) & 7)) & 1 != 0 ? 1 : 0 }
        }
        return Image(width: width, height: height, channels: 1, data: d)
    }
}

public struct NormalizedInput: Sendable {
    public var frame: CachedFrame
    public var offset: [Float]   // per channel: v' = (v - offset) * scale + target
    public var scale: Float
    public var target: [Float]
    public var weight: Float
    /// Per-pixel, per-channel saturation mask derived from the raw frame data (nil = no clip info).
    public var clip: ClipMask? = nil
    /// Satellite / aeroplane / meteor streaks in this frame, in the registered (output) pixels: left out of
    /// the combine there, so the other frames fill in.
    public var streaks: [Streak] = []
}

public struct IntegrationResult: Sendable {
    public var image: Image
    public var rejectedHigh: Image   // fraction of frames rejected high per pixel (luminance, 1 channel)
    public var rejectedLow: Image
    public var coverage: Image       // number of frames contributing per pixel (1 channel)
    /// Pixels where a clipped frame's value was actually excluded because at least one unsaturated
    /// frame still contributed — pixels whose saturated core the combine rescued from clipped data.
    /// Zero unless `IntegrationOptions.excludeClipped` is on and clip masks are present.
    public var rescuedPixels: Int = 0
}

public enum Integrator {
    /// Combine results integrated from separate batches of frames: per pixel, each batch counts as many
    /// times as it had frames there (its coverage), as if all the frames had been combined at once.
    public static func merge(_ parts: [IntegrationResult]) -> IntegrationResult {
        precondition(!parts.isEmpty)
        let first = parts[0]
        let w = first.image.width, h = first.image.height, ch = first.image.channels, n = w * h
        var img = [Float](repeating: 0, count: n * ch), hi = [Float](repeating: 0, count: n), lo = [Float](repeating: 0, count: n)
        var cov = [Float](repeating: 0, count: n)
        for p in parts {
            for i in 0..<n {
                let c = p.coverage.data[i]
                guard c > 0 else { continue }
                cov[i] += c
                hi[i] += p.rejectedHigh.data[i] * c; lo[i] += p.rejectedLow.data[i] * c
                for k in 0..<ch {
                    let v = p.image.data[k * n + i]
                    if v.isFinite { img[k * n + i] += v * c }
                }
            }
        }
        for i in 0..<n {
            let c = cov[i]
            if c > 0 { hi[i] /= c; lo[i] /= c; for k in 0..<ch { img[k * n + i] /= c } }
            else { for k in 0..<ch { img[k * n + i] = .nan } }
        }
        return IntegrationResult(image: Image(width: w, height: h, channels: ch, data: img),
                                 rejectedHigh: Image(width: w, height: h, channels: 1, data: hi),
                                 rejectedLow: Image(width: w, height: h, channels: 1, data: lo),
                                 coverage: Image(width: w, height: h, channels: 1, data: cov),
                                 rescuedPixels: parts.reduce(0) { $0 + $1.rescuedPixels })
    }

    /// Integrate cached, registered frames with pixel rejection, processing in row bands.
    public static func integrate(_ inputs: [NormalizedInput], options: IntegrationOptions,
                                 cancel: CancelToken? = nil, progress: ((Double) -> Void)? = nil) throws -> IntegrationResult {
        precondition(!inputs.isEmpty)
        let w = inputs[0].frame.width, h = inputs[0].frame.height, ch = inputs[0].frame.channels
        let n = inputs.count
        for i in inputs { try i.frame.open() }
        defer { for i in inputs { i.frame.close() } }

        var method = options.rejection
        if method == .auto { method = n < 6 ? .percentile : (n < 15 ? .sigma : .winsorized) }

        var out = [Float](repeating: 0, count: w * h * ch)
        var rejHi = [Float](repeating: 0, count: w * h), rejLo = [Float](repeating: 0, count: w * h)
        var cover = [Float](repeating: 0, count: w * h)
        var rescued = 0
        let useClip = options.excludeClipped
        // Only masks matching the frame geometry can be trusted.
        let clips: [ClipMask?] = useClip
            ? inputs.map { inp in guard let cm = inp.clip, cm.width == w, cm.height == h else { return nil }; return cm }
            : []
        // Each band task stages a full n×band×width Float stack, so with many input frames the old
        // fixed 32-row bands at full core concurrency could reserve gigabytes. Shrink the bands and
        // cap concurrency so the staging buffers stay inside a fixed budget whatever the frame count.
        let cores = ProcessInfo.processInfo.activeProcessorCount
        let budget = 512 * 1024 * 1024
        let band = max(1, min(32, budget / (4 * cores * n * w)))
        let bands = (h + band - 1) / band
        let concurrency = max(1, min(cores, bands, budget / (4 * n * w * band)))
        var done = 0
        let lock = NSLock()

        out.withUnsafeMutableBufferPointer { OB in
            rejHi.withUnsafeMutableBufferPointer { RB in
                rejLo.withUnsafeMutableBufferPointer { LB in
                    cover.withUnsafeMutableBufferPointer { CB in
                        // Raw pointers outlive the queue's wait, so operations may capture them.
                        let O = OB.baseAddress!, RH = RB.baseAddress!, RL = LB.baseAddress!, CV = CB.baseAddress!
                        let queue = OperationQueue()
                        queue.maxConcurrentOperationCount = concurrency
                        for b in 0..<bands {
                            queue.addOperation {
                                if cancel?.isCancelled ?? false { return }
                                let y0 = b * band, y1 = min(h, y0 + band)
                                let rows = y1 - y0, m = rows * w
                                // stack[k * m + i] for frame k
                                let stack = UnsafeMutablePointer<Float>.allocate(capacity: n * m)
                                defer { stack.deallocate() }
                                var vals = [Float](repeating: 0, count: n), wts = [Float](repeating: 0, count: n)
                                var scratch = [Float](repeating: 0, count: n)
                                var bandHit = useClip ? [Bool](repeating: false, count: m) : nil
                                // Pixels of each frame its streaks cover, for this band (nil = no streak here).
                                var hide = [[Bool]?](repeating: nil, count: n)
                                for (k, inp) in inputs.enumerated() where !inp.streaks.isEmpty {
                                    var hm = [Bool](repeating: false, count: m)
                                    for st in inp.streaks { st.rasterize(width: w, rows: y0, y1, into: &hm) }
                                    if hm.contains(true) { hide[k] = hm }
                                }
                                for c in 0..<ch {
                                    for (k, inp) in inputs.enumerated() {
                                        let dst = stack + k * m
                                        inp.frame.readRows(channel: c, y0: y0, y1: y1, into: dst)
                                        let off = inp.offset[c], sc = inp.scale, tg = inp.target[c]
                                        for i in 0..<m { dst[i] = (dst[i] - off) * sc + tg }
                                    }
                                    for i in 0..<m {
                                        let gi = (y0 * w) + i
                                        var cnt = 0, dropped = 0
                                        if useClip {
                                            for k in 0..<n {
                                                let v = stack[k * m + i]
                                                if let hm = hide[k], hm[i] { continue }
                                                if let cm = clips[k], cm.isSet(channel: c, pixel: gi) { dropped += 1; continue }
                                                if v.isFinite { vals[cnt] = v; wts[cnt] = inputs[k].weight; cnt += 1 }
                                            }
                                            if cnt == 0 && dropped > 0 {
                                                // Every frame is clipped here: keep today's behaviour rather
                                                // than dropping the pixel or inventing a value.
                                                dropped = 0; cnt = 0
                                                for k in 0..<n {
                                                    let v = stack[k * m + i]
                                                    if v.isFinite { vals[cnt] = v; wts[cnt] = inputs[k].weight; cnt += 1 }
                                                }
                                            }
                                        } else {
                                            for k in 0..<n {
                                                let v = stack[k * m + i]
                                                if let hm = hide[k], hm[i] { continue }
                                                if v.isFinite { vals[cnt] = v; wts[cnt] = inputs[k].weight; cnt += 1 }
                                            }
                                        }
                                        if cnt == 0 {
                                            // Only streaked frames cover this pixel: better a streak than a hole.
                                            dropped = 0
                                            for k in 0..<n {
                                                let v = stack[k * m + i]
                                                if v.isFinite { vals[cnt] = v; wts[cnt] = inputs[k].weight; cnt += 1 }
                                            }
                                        }
                                        if cnt == 0 { O[c * w * h + gi] = .nan; continue }
                                        if dropped > 0 { bandHit![i] = true }
                                        let (val, hi, lo) = combine(&vals, &wts, &scratch, cnt, method, options)
                                        O[c * w * h + gi] = val
                                        if c == 0 { CV[gi] = Float(cnt) }
                                        RH[gi] += Float(hi) / Float(cnt) / Float(ch)
                                        RL[gi] += Float(lo) / Float(cnt) / Float(ch)
                                    }
                                }
                                if useClip {
                                    var r = 0
                                    for hit in bandHit! where hit { r += 1 }
                                    lock.lock(); rescued += r; lock.unlock()
                                }
                                lock.lock(); done += 1; let f = Double(done) / Double(bands); lock.unlock()
                                progress?(f)
                            }
                        }
                        queue.waitUntilAllOperationsAreFinished()
                    }
                }
            }
        }
        try cancel?.check()
        return IntegrationResult(image: Image(width: w, height: h, channels: ch, data: out),
                                 rejectedHigh: Image(width: w, height: h, channels: 1, data: rejHi),
                                 rejectedLow: Image(width: w, height: h, channels: 1, data: rejLo),
                                 coverage: Image(width: w, height: h, channels: 1, data: cover),
                                 rescuedPixels: rescued)
    }

    /// Combine one pixel stack. Returns (value, rejectedHigh, rejectedLow).
    @inline(__always)
    static func combine(_ v: inout [Float], _ w: inout [Float], _ tmp: inout [Float], _ n: Int,
                        _ method: RejectionMethod, _ o: IntegrationOptions) -> (Float, Int, Int) {
        if n == 1 { return (v[0], 0, 0) }
        var lo: Float = -.infinity, hi: Float = .infinity
        switch method {
        case .none, .auto:
            break
        case .percentile:
            for i in 0..<n { tmp[i] = v[i] }
            let med = Stats.selectSmall(&tmp, n, n / 2)
            lo = med * (1 - 0.2) - 0.002; hi = med * (1 + 0.1) + 0.002
            if n >= 4 {
                // also drop single extremes
                var mn = Float.infinity, mx = -Float.infinity
                for i in 0..<n { mn = min(mn, v[i]); mx = max(mx, v[i]) }
                lo = max(lo, mn + 1e-9); hi = min(hi, mx - 1e-9)
                if lo > med { lo = -.infinity }; if hi < med { hi = .infinity }
            }
        case .sigma:
            for i in 0..<n { tmp[i] = v[i] }
            var m = Stats.selectSmall(&tmp, n, n / 2)
            var s: Float = 0
            for _ in 0..<3 {
                var sum: Float = 0, sq: Float = 0, c = 0
                for i in 0..<n where v[i] >= lo && v[i] <= hi { sum += v[i]; sq += v[i] * v[i]; c += 1 }
                if c < 3 { break }
                let mean = sum / Float(c)
                s = sqrt(max(0, sq / Float(c) - mean * mean))
                m = mean
                lo = m - o.kappaLow * s; hi = m + o.kappaHigh * s
            }
            if s == 0 { lo = -.infinity; hi = .infinity }
        case .winsorized:
            for i in 0..<n { tmp[i] = v[i] }
            var m = Stats.selectSmall(&tmp, n, n / 2)
            // initial sigma from MAD
            for i in 0..<n { tmp[i] = abs(v[i] - m) }
            var s = 1.4826 * Stats.selectSmall(&tmp, n, n / 2)
            for _ in 0..<5 {
                if s <= 0 { break }
                let a = m - 1.5 * s, b = m + 1.5 * s
                var sum: Float = 0, sq: Float = 0
                for i in 0..<n { let x = min(max(v[i], a), b); sum += x; sq += x * x }
                let mean = sum / Float(n)
                let ns = 1.134 * sqrt(max(0, sq / Float(n) - mean * mean))
                let converged = abs(ns - s) < s * 0.0005
                m = mean; s = ns
                if converged { break }
            }
            if s > 0 { lo = m - o.kappaLow * s; hi = m + o.kappaHigh * s }
        }
        var sum: Float = 0, ws: Float = 0, rh = 0, rl = 0
        for i in 0..<n {
            let x = v[i]
            if x > hi { rh += 1; continue }
            if x < lo { rl += 1; continue }
            sum += x * w[i]; ws += w[i]
        }
        if ws <= 0 {  // everything rejected: fall back to the median
            for i in 0..<n { tmp[i] = v[i] }
            return (Stats.selectSmall(&tmp, n, n / 2), 0, 0)
        }
        return (sum / ws, rh, rl)
    }
}

extension Stats {
    /// Quickselect on the first n elements of a buffer.
    @inline(__always)
    static func selectSmall(_ a: inout [Float], _ n: Int, _ k: Int) -> Float {
        var lo = 0, hi = n - 1
        while lo < hi {
            let pivot = a[(lo + hi) >> 1]
            var i = lo, j = hi
            while i <= j {
                while a[i] < pivot { i += 1 }
                while a[j] > pivot { j -= 1 }
                if i <= j { a.swapAt(i, j); i += 1; j -= 1 }
            }
            if k <= j { hi = j } else if k >= i { lo = i } else { break }
        }
        return a[k]
    }
}
