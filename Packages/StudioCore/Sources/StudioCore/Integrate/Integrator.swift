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
    public init() {}
}

public struct NormalizedInput: Sendable {
    public var frame: CachedFrame
    public var offset: [Float]   // per channel: v' = (v - offset) * scale + target
    public var scale: Float
    public var target: [Float]
    public var weight: Float
}

public struct IntegrationResult: Sendable {
    public var image: Image
    public var rejectedHigh: Image   // fraction of frames rejected high per pixel (luminance, 1 channel)
    public var rejectedLow: Image
    public var coverage: Image       // number of frames contributing per pixel (1 channel)
}

public enum Integrator {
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
                                for c in 0..<ch {
                                    for (k, inp) in inputs.enumerated() {
                                        let dst = stack + k * m
                                        inp.frame.readRows(channel: c, y0: y0, y1: y1, into: dst)
                                        let off = inp.offset[c], sc = inp.scale, tg = inp.target[c]
                                        for i in 0..<m { dst[i] = (dst[i] - off) * sc + tg }
                                    }
                                    for i in 0..<m {
                                        var cnt = 0
                                        for k in 0..<n {
                                            let v = stack[k * m + i]
                                            if v.isFinite { vals[cnt] = v; wts[cnt] = inputs[k].weight; cnt += 1 }
                                        }
                                        let gi = (y0 * w) + i
                                        if cnt == 0 { O[c * w * h + gi] = .nan; continue }
                                        let (val, hi, lo) = combine(&vals, &wts, &scratch, cnt, method, options)
                                        O[c * w * h + gi] = val
                                        if c == 0 { CV[gi] = Float(cnt) }
                                        RH[gi] += Float(hi) / Float(cnt) / Float(ch)
                                        RL[gi] += Float(lo) / Float(cnt) / Float(ch)
                                    }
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
                                 coverage: Image(width: w, height: h, channels: 1, data: cover))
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
