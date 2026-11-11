import Foundation

public struct Star: Codable, Hashable, Sendable {
    public var x: Double          // centroid, pixels (image coordinates of the analysed image)
    public var y: Double
    public var flux: Double       // background-subtracted sum
    public var peak: Double
    public var fwhm: Double       // pixels
    public var eccentricity: Double
    public var hfr: Double        // half-flux radius
    public var saturated: Bool
}

public struct BackgroundModel: Sendable {
    public var gridW: Int, gridH: Int, tile: Int
    public var levels: [Float]   // per grid node
    public var noise: Float      // global sky noise (sigma)
    public var median: Float

    /// Bilinear-interpolated background at pixel (x, y).
    @inline(__always) public func value(_ x: Int, _ y: Int) -> Float {
        let gx = (Float(x) + 0.5) / Float(tile) - 0.5, gy = (Float(y) + 0.5) / Float(tile) - 0.5
        let x0 = max(0, min(gridW - 1, Int(floor(gx)))), y0 = max(0, min(gridH - 1, Int(floor(gy))))
        let x1 = min(gridW - 1, x0 + 1), y1 = min(gridH - 1, y0 + 1)
        let fx = max(0, min(1, gx - Float(x0))), fy = max(0, min(1, gy - Float(y0)))
        let a = levels[y0 * gridW + x0], b = levels[y0 * gridW + x1], c = levels[y1 * gridW + x0], d = levels[y1 * gridW + x1]
        return (a * (1 - fx) + b * fx) * (1 - fy) + (c * (1 - fx) + d * fx) * fy
    }
}

public struct FrameMetrics: Codable, Hashable, Sendable {
    public var starCount: Int
    public var fwhm: Double          // median, pixels
    public var eccentricity: Double  // median
    public var hfr: Double
    public var background: Double    // median sky level (0..1)
    public var noise: Double         // sky sigma
    public var snr: Double           // median star peak / noise
    public init(starCount: Int, fwhm: Double, eccentricity: Double, hfr: Double, background: Double, noise: Double, snr: Double) {
        self.starCount = starCount; self.fwhm = fwhm; self.eccentricity = eccentricity; self.hfr = hfr
        self.background = background; self.noise = noise; self.snr = snr
    }
}

public enum StarDetector {
    /// Estimate a smooth sky background with a sigma-clipped median per tile.
    public static func background(_ img: Image, tile: Int = 64) -> BackgroundModel {
        precondition(img.channels == 1)
        let gw = max(1, (img.width + tile - 1) / tile), gh = max(1, (img.height + tile - 1) / tile)
        var levels = [Float](repeating: 0, count: gw * gh)
        var sigmas = [Float](repeating: 0, count: gw * gh)
        img.data.withUnsafeBufferPointer { p in
            levels.withUnsafeMutableBufferPointer { L in
                sigmas.withUnsafeMutableBufferPointer { S in
                    DispatchQueue.concurrentPerform(iterations: gw * gh) { t in
                        let tx = t % gw, ty = t / gw
                        var v = [Float](); v.reserveCapacity(tile * tile / 4)
                        let y0 = ty * tile, y1 = min(img.height, y0 + tile), x0 = tx * tile, x1 = min(img.width, x0 + tile)
                        var y = y0
                        while y < y1 { var x = x0; while x < x1 { let s = p[y * img.width + x]; if s.isFinite { v.append(s) }; x += 2 }; y += 2 }
                        let (m, s) = Stats.clippedMedianSigma(v, kappa: 2.5, iterations: 3)
                        L[t] = m; S[t] = s
                    }
                }
            }
        }
        // Replace tiles that are outliers (nebula / big stars) with the median of their neighbours.
        let smoothed = (0..<(gw * gh)).map { t -> Float in
            let tx = t % gw, ty = t / gw
            var nb = [Float]()
            for dy in -1...1 { for dx in -1...1 {
                let x = tx + dx, y = ty + dy
                if x >= 0, y >= 0, x < gw, y < gh { nb.append(levels[y * gw + x]) }
            } }
            return Stats.median(nb)
        }
        let noise = Stats.median(sigmas.filter { $0 > 0 })
        return BackgroundModel(gridW: gw, gridH: gh, tile: tile, levels: smoothed, noise: max(noise, 1e-7),
                               median: Stats.median(levels))
    }

    /// Detect stars in a single-channel linear image.
    /// - sigma: detection threshold above the background in units of sky noise.
    public static func detect(_ img: Image, sigma: Float = 5, maxStars: Int = 2000, border: Int = 8,
                              saturation: Float = 0.97) -> (stars: [Star], background: BackgroundModel) {
        let bg = background(img)
        let w = img.width, h = img.height
        // Light smoothing to suppress single-pixel noise and hot pixels.
        let sm = GPU.shared.gaussianBlur(img, sigma: 1.0)
        let thr = sigma * bg.noise
        let candidatesPerRow: [[(Int, Int, Float)]] = {
            var rows = [[(Int, Int, Float)]](repeating: [], count: h)
            sm.data.withUnsafeBufferPointer { s in
                rows.withUnsafeMutableBufferPointer { R in
                    parallelRows(h) { y in
                        if y < border || y >= h - border { return }
                        var list = [(Int, Int, Float)]()
                        for x in border..<(w - border) {
                            let i = y * w + x
                            let v = s[i]
                            let b = bg.value(x, y)
                            let dv = v - b
                            if dv < thr { continue }
                            // Local maximum in 5×5 (strict on one side to break ties).
                            var isMax = true
                            outer: for dy in -2...2 { for dx in -2...2 where dx != 0 || dy != 0 {
                                let n = s[i + dy * w + dx]
                                if n > v || (n == v && (dy < 0 || (dy == 0 && dx < 0))) { isMax = false; break outer }
                            } }
                            if isMax { list.append((x, y, dv)) }
                        }
                        R[y] = list
                    }
                }
            }
            return rows
        }()
        var cands = candidatesPerRow.flatMap { $0 }
        cands.sort { $0.2 > $1.2 }
        if cands.count > maxStars * 3 { cands = Array(cands.prefix(maxStars * 3)) }

        // Measure each candidate with moments in a window.
        var stars = [Star?](repeating: nil, count: cands.count)
        img.data.withUnsafeBufferPointer { p in
            stars.withUnsafeMutableBufferPointer { S in
                DispatchQueue.concurrentPerform(iterations: max(1, cands.count)) { k in
                    guard k < cands.count else { return }
                    let (cx, cy, _) = cands[k]
                    let r = 6
                    let b = bg.value(cx, cy)
                    var sum = 0.0, sx = 0.0, sy = 0.0, peak: Float = 0
                    var sat = false
                    for dy in -r...r { for dx in -r...r {
                        let x = cx + dx, y = cy + dy
                        guard x >= 0, y >= 0, x < w, y < h else { continue }
                        let raw = p[y * w + x]
                        if raw >= saturation { sat = true }
                        let v = Double(raw - b)
                        peak = max(peak, raw - b)
                        if v <= Double(bg.noise) * 1.5 || dx * dx + dy * dy > r * r { continue }
                        sum += v; sx += v * Double(dx); sy += v * Double(dy)
                    } }
                    guard sum > 0 else { return }
                    // Reject extended structures (nebula knots): a real star falls off steeply.
                    var ring = [Float]()
                    for a in stride(from: 0.0, to: 2 * Double.pi, by: Double.pi / 8) {
                        let x = cx + Int((7 * cos(a)).rounded()), y = cy + Int((7 * sin(a)).rounded())
                        if x >= 0, y >= 0, x < w, y < h { ring.append(p[y * w + x] - b) }
                    }
                    ring.sort()
                    if !ring.isEmpty && ring[ring.count / 2] > 0.3 * peak { return }
                    var mx = sx / sum, my = sy / sum
                    // Windowed (Gaussian-weighted) centroid iterations — much more precise than plain moments.
                    for _ in 0..<4 {
                        var ws = 0.0, wx = 0.0, wy = 0.0
                        for dy in -4...4 { for dx in -4...4 {
                            let x = cx + dx, y = cy + dy
                            guard x >= 0, y >= 0, x < w, y < h else { continue }
                            let v = Double(p[y * w + x] - b)
                            if v <= 0 { continue }
                            let ddx = Double(dx) - mx, ddy = Double(dy) - my
                            let g = exp(-(ddx * ddx + ddy * ddy) / (2 * 1.8 * 1.8)) * v
                            ws += g; wx += g * ddx; wy += g * ddy
                        } }
                        if ws <= 0 { break }
                        let stepX = wx / ws, stepY = wy / ws
                        mx += stepX; my += stepY
                        if abs(stepX) + abs(stepY) < 0.002 { break }
                    }
                    if abs(mx) > 3 || abs(my) > 3 { return }
                    var mxx = 0.0, myy = 0.0, mxy = 0.0, wsum = 0.0
                    var radial = [(Double, Double)]()
                    var halfArea = 0
                    let half = Double(peak) / 2
                    for dy in -r...r { for dx in -r...r {
                        let x = cx + dx, y = cy + dy
                        guard x >= 0, y >= 0, x < w, y < h else { continue }
                        let v = Double(p[y * w + x] - b)
                        let ddx = Double(dx) - mx, ddy = Double(dy) - my
                        let rr = ddx * ddx + ddy * ddy
                        if rr > Double(r * r) { continue }
                        radial.append((sqrt(rr), max(0, v)))
                        if v > half && rr < 25 { halfArea += 1 }
                        if v <= half * 0.25 { continue }
                        mxx += v * ddx * ddx; myy += v * ddy * ddy; mxy += v * ddx * ddy; wsum += v
                    } }
                    guard wsum > 0 else { return }
                    mxx /= wsum; myy /= wsum; mxy /= wsum
                    let tr = mxx + myy, det = mxx * myy - mxy * mxy
                    let disc = sqrt(max(0, tr * tr / 4 - det))
                    let l1 = tr / 2 + disc, l2 = max(1e-9, tr / 2 - disc)
                    // FWHM from the area above half maximum (robust for well-sampled stars).
                    let fwhm = 2 * sqrt(Double(max(1, halfArea)) / .pi)
                    let ecc = sqrt(max(0, 1 - l2 / max(l1, 1e-9)))
                    // Half-flux radius.
                    radial.sort { $0.0 < $1.0 }
                    let total = radial.reduce(0) { $0 + $1.1 }
                    var acc = 0.0, hfr = 0.0
                    for (rr, v) in radial { acc += v; if acc >= total / 2 { hfr = rr; break } }
                    if halfArea < 2 || fwhm > 25 { return }   // hot pixel or blob   // hot pixel or blob
                    S[k] = Star(x: Double(cx) + mx, y: Double(cy) + my, flux: sum, peak: Double(peak),
                                fwhm: fwhm, eccentricity: ecc, hfr: hfr, saturated: sat)
                }
            }
        }
        var out = stars.compactMap { $0 }
        out.sort { $0.flux > $1.flux }
        // Remove near-duplicates (double detections of one bright star).
        var kept = [Star]()
        let grid = SpatialGrid(cell: 8)
        for s in out {
            if grid.any(near: s.x, s.y, radius: max(3, 1.2 * s.fwhm)) { continue }
            grid.insert(s.x, s.y, kept.count); kept.append(s)
            if kept.count >= maxStars { break }
        }
        return (kept, bg)
    }

    public static func metrics(stars: [Star], background bg: BackgroundModel) -> FrameMetrics {
        // Shape metrics only from well-exposed, unsaturated stars (faint ones are noise-dominated).
        let strong = stars.filter { !$0.saturated && $0.peak > 15 * Double(bg.noise) }
        let good = strong.count >= 15 ? strong : stars.filter { !$0.saturated }
        let sample = Array(good.prefix(400))
        func med(_ f: (Star) -> Double) -> Double {
            sample.isEmpty ? 0 : Double(Stats.median(sample.map { Float(f($0)) }))
        }
        return FrameMetrics(starCount: stars.count, fwhm: med { $0.fwhm }, eccentricity: med { $0.eccentricity },
                            hfr: med { $0.hfr }, background: Double(bg.median), noise: Double(bg.noise),
                            snr: med { $0.peak } / Double(max(bg.noise, 1e-7)))
    }
}

/// Simple hash grid for neighbour lookups.
final class SpatialGrid {
    let cell: Double
    var buckets: [Int64: [(Double, Double, Int)]] = [:]
    init(cell: Double) { self.cell = cell }
    @inline(__always) func key(_ x: Int, _ y: Int) -> Int64 { Int64(x) << 32 | Int64(UInt32(bitPattern: Int32(y))) }
    func insert(_ x: Double, _ y: Double, _ id: Int) {
        buckets[key(Int(floor(x / cell)), Int(floor(y / cell))), default: []].append((x, y, id))
    }
    func query(_ x: Double, _ y: Double, radius: Double) -> [(Double, Double, Int)] {
        var out = [(Double, Double, Int)]()
        let r = Int(ceil(radius / cell))
        let cx = Int(floor(x / cell)), cy = Int(floor(y / cell))
        for dy in -r...r { for dx in -r...r {
            if let b = buckets[key(cx + dx, cy + dy)] {
                for p in b where (p.0 - x) * (p.0 - x) + (p.1 - y) * (p.1 - y) <= radius * radius { out.append(p) }
            }
        } }
        return out
    }
    func any(near x: Double, _ y: Double, radius: Double) -> Bool { !query(x, y, radius: radius).isEmpty }
}
