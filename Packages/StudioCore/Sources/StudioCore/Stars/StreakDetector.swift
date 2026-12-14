import Foundation

/// A straight bright streak across a frame — a satellite, an aeroplane (steady or blinking), a meteor — as a
/// thick line segment in the frame's pixel coordinates. Everything within `halfWidth` of the segment is
/// covered: the streak's faint wings as well as its core.
public struct Streak: Codable, Hashable, Sendable {
    public var x0: Double, y0: Double, x1: Double, y1: Double
    public var halfWidth: Double

    public init(x0: Double, y0: Double, x1: Double, y1: Double, halfWidth: Double) {
        self.x0 = x0; self.y0 = y0; self.x1 = x1; self.y1 = y1; self.halfWidth = halfWidth
    }

    public var length: Double { hypot(x1 - x0, y1 - y0) }
    /// Direction in radians, folded into [0, π): a line has no head or tail.
    public var angle: Double { let a = atan2(y1 - y0, x1 - x0); return a < 0 ? a + .pi : (a >= .pi ? a - .pi : a) }
    public var mid: (x: Double, y: Double) { ((x0 + x1) / 2, (y0 + y1) / 2) }

    /// Distance from a point to the segment.
    public func distance(_ x: Double, _ y: Double) -> Double {
        let dx = x1 - x0, dy = y1 - y0, l2 = dx * dx + dy * dy
        let t = l2 > 0 ? max(0, min(1, ((x - x0) * dx + (y - y0) * dy) / l2)) : 0
        return hypot(x - (x0 + t * dx), y - (y0 + t * dy))
    }
    public func covers(_ x: Double, _ y: Double) -> Bool { distance(x, y) <= halfWidth }

    /// Mark the pixels it covers in rows y0..<y1 of a `width`-wide image, into `mask` (row-major, band-local).
    public func rasterize(width: Int, rows r0: Int, _ r1: Int, into mask: inout [Bool]) {
        let ylo = max(r0, Int(floor(min(y0, y1) - halfWidth))), yhi = min(r1 - 1, Int(ceil(max(y0, y1) + halfWidth)))
        guard ylo <= yhi else { return }
        let xlo = max(0, Int(floor(min(x0, x1) - halfWidth))), xhi = min(width - 1, Int(ceil(max(x0, x1) + halfWidth)))
        guard xlo <= xhi else { return }
        for y in ylo...yhi { for x in xlo...xhi where covers(Double(x), Double(y)) { mask[(y - r0) * width + x] = true } }
    }
}

public enum StreakDetector {
    /// Find streaks in a linear single-channel frame (NaN = no data, as outside a warped frame).
    /// - bin: detect on an n×n-binned copy (faster, and faint streaks stand out better); results are in the
    ///   full image's pixels.
    /// - sigma: threshold above the sky, in sky-noise units of the binned, lightly smoothed image.
    /// - minSpanFraction: shortest streak, as a fraction of the frame's long side. Satellites and aeroplanes
    ///   usually cross most of a Seestar frame in one sub, so this can be generous without missing them.
    public static func detect(_ lum: Image, bin: Int = 2, sigma: Float = 3, minSpanFraction: Double = 0.04) -> [Streak] {
        precondition(lum.channels == 1)
        let b = max(1, bin)
        let w = lum.width / b, h = lum.height / b
        guard w >= 32, h >= 32 else { return [] }
        var binned = [Float](repeating: .nan, count: w * h)
        lum.data.withUnsafeBufferPointer { p in
            for y in 0..<h { for x in 0..<w {
                var s: Float = 0
                for dy in 0..<b { for dx in 0..<b { s += p[(y * b + dy) * lum.width + x * b + dx] } }
                binned[y * w + x] = s / Float(b * b)      // NaN anywhere in the bin makes the bin NaN
            } }
        }
        // Smoothing also spreads NaN a few pixels, which keeps warp edges out of the detection.
        let sm = GPU.shared.gaussianBlur(Image(width: w, height: h, channels: 1, data: binned), sigma: 1.2)
        let bg = skyModel(sm, tile: 48)
        let thr = sigma * bg.noise
        let border = 3
        // Stay well clear of missing data (outside a registered frame): the sky estimate is poorest there and
        // the edge of the data is itself a long straight line.
        let margin = 12
        var nearGap = [Bool](repeating: false, count: w * h)
        sm.data.withUnsafeBufferPointer { s in
            var rowHit = [Bool](repeating: false, count: w * h)
            for y in 0..<h {
                var last = -1_000_000
                for x in 0..<w { if !s[y * w + x].isFinite { last = x }; if x - last <= margin { rowHit[y * w + x] = true } }
                last = 1_000_000
                for x in stride(from: w - 1, through: 0, by: -1) { if !s[y * w + x].isFinite { last = x }; if last - x <= margin { rowHit[y * w + x] = true } }
            }
            for x in 0..<w {
                var last = -1_000_000
                for y in 0..<h { if rowHit[y * w + x] { last = y }; if y - last <= margin { nearGap[y * w + x] = true } }
                last = 1_000_000
                for y in stride(from: h - 1, through: 0, by: -1) { if rowHit[y * w + x] { last = y }; if last - y <= margin { nearGap[y * w + x] = true } }
            }
        }

        // Above-threshold pixels, then 8-connected components with their second moments.
        var label = [Int32](repeating: 0, count: w * h)       // 0 = below threshold, -1 = above, unvisited; >0 = done
        sm.data.withUnsafeBufferPointer { s in
            for y in border..<(h - border) { for x in border..<(w - border) {
                let v = s[y * w + x]
                if v.isFinite, !nearGap[y * w + x], v - bg.value(x, y) > thr { label[y * w + x] = -1 }
            } }
        }
        struct Comp { var n = 0.0, sx = 0.0, sy = 0.0, sxx = 0.0, syy = 0.0, sxy = 0.0 }
        var segs = [(cx: Double, cy: Double, angle: Double, length: Double, minor: Double)]()
        var stack = [Int]()
        var next: Int32 = 1
        for start in 0..<(w * h) where label[start] == -1 {
            var c = Comp()
            label[start] = next; stack.append(start)
            while let i = stack.popLast() {
                let x = i % w, y = i / w
                let fx = Double(x), fy = Double(y)
                c.n += 1; c.sx += fx; c.sy += fy; c.sxx += fx * fx; c.syy += fy * fy; c.sxy += fx * fy
                for dy in -1...1 { for dx in -1...1 where dx != 0 || dy != 0 {
                    let nx = x + dx, ny = y + dy
                    guard nx >= 0, ny >= 0, nx < w, ny < h else { continue }
                    let j = ny * w + nx
                    if label[j] == -1 { label[j] = next; stack.append(j) }
                } }
            }
            next &+= 1
            guard c.n >= 12 else { continue }
            let mx = c.sx / c.n, my = c.sy / c.n
            let vxx = c.sxx / c.n - mx * mx, vyy = c.syy / c.n - my * my, vxy = c.sxy / c.n - mx * my
            let tr = vxx + vyy, disc = sqrt(max(0, tr * tr / 4 - (vxx * vyy - vxy * vxy)))
            let l1 = tr / 2 + disc, l2 = max(1.0 / 12, tr / 2 - disc)
            let major = sqrt(l1), minor = sqrt(l2)
            // Thin and straight: stars are round, nebulae and galaxies are broad.
            guard major / minor >= 4, minor <= 8 else { continue }
            var a = 0.5 * atan2(2 * vxy, vxx - vyy)
            if a < 0 { a += .pi }
            segs.append((mx, my, a, sqrt(12 * l1), minor))
        }
        guard !segs.isEmpty else { return [] }
        // Keep the work bounded in a noisy frame.
        if segs.count > 1500 { segs = Array(segs.sorted { $0.length > $1.length }.prefix(1500)) }

        // A faint or blinking streak breaks into collinear pieces: join pieces that lie on one line.
        var parent = Array(segs.indices)
        func find(_ i: Int) -> Int { var i = i; while parent[i] != i { parent[i] = parent[parent[i]]; i = parent[i] }; return i }
        func angleDiff(_ a: Double, _ b: Double) -> Double { let d = abs(a - b); return min(d, .pi - d) }
        func perp(_ px: Double, _ py: Double, through s: (cx: Double, cy: Double, angle: Double, length: Double, minor: Double)) -> Double {
            abs(-(px - s.cx) * sin(s.angle) + (py - s.cy) * cos(s.angle))
        }
        let maxTurn = 3.0 * .pi / 180
        for i in segs.indices { for j in (i + 1)..<segs.count {
            let a = segs[i], c = segs[j]
            guard angleDiff(a.angle, c.angle) < maxTurn else { continue }
            let tol = 3 + 2 * (a.minor + c.minor)
            if perp(c.cx, c.cy, through: a) < tol && perp(a.cx, a.cy, through: c) < tol { parent[find(i)] = find(j) }
        } }
        let groups = Dictionary(grouping: segs.indices, by: find)

        let minSpan = minSpanFraction * Double(max(w, h))
        var out = [Streak]()
        for (_, members) in groups {
            let lead = members.max { segs[$0].length < segs[$1].length }!
            let L = segs[lead]
            let ux = cos(L.angle), uy = sin(L.angle)
            var tmin = Double.infinity, tmax = -Double.infinity, covered = 0.0, minor = 0.0
            for k in members {
                let s = segs[k]
                let t = (s.cx - L.cx) * ux + (s.cy - L.cy) * uy
                tmin = min(tmin, t - s.length / 2); tmax = max(tmax, t + s.length / 2)
                covered += s.length; minor = max(minor, s.minor)
            }
            let span0 = tmax - tmin
            guard span0 >= minSpan else { continue }
            if members.count == 1 {
                guard L.length / max(L.minor, 0.3) >= 6 else { continue }
            } else {
                guard covered / span0 >= 0.25 else { continue }     // mostly line, not a few stray bits in a row
            }
            // Only the brightest stretch of a faint trail clears the threshold, and its angle is only roughly
            // known from that stretch. Follow the trail out from both ends, a step at a time, steering a pixel
            // or two either way at each step and re-aiming from the far end, for as long as the line is still
            // brighter than the sky either side of it.
            var ends = [(x: L.cx + tmin * ux, y: L.cy + tmin * uy), (x: L.cx + tmax * ux, y: L.cy + tmax * uy)]
            sm.data.withUnsafeBufferPointer { p in
                /// Median sky-subtracted level along a segment, at perpendicular offsets from it.
                func level(_ a: (x: Double, y: Double), _ e: (x: Double, y: Double), offsets: [Double]) -> (Float, Int) {
                    let len = hypot(e.x - a.x, e.y - a.y)
                    guard len > 0 else { return (0, 0) }
                    let dx = (e.x - a.x) / len, dy = (e.y - a.y) / len
                    var v = [Float]()
                    var t = 0.0
                    while t <= len {
                        for o in offsets {
                            let x = Int((a.x + t * dx - o * dy).rounded()), y = Int((a.y + t * dy + o * dx).rounded())
                            guard x >= border, y >= border, x < w - border, y < h - border, !nearGap[y * w + x] else { continue }
                            let s = p[y * w + x]
                            if s.isFinite { v.append(s - bg.value(x, y)) }
                        }
                        t += 1
                    }
                    return (v.isEmpty ? 0 : Stats.median(v), v.count)
                }
                let core: [Double] = [-1, 0, 1]
                let side = 6 + 2 * minor
                let control: [Double] = [-side - 2, -side - 1, -side, side, side + 1, side + 2]
                let step = 70.0
                // The ends sit on the line fitted to the bright stretch, which can be a few pixels off the
                // trail by the time it gets to them: first slide each end sideways onto the trail.
                for k in [0, 1] {
                    let far = ends[1 - k], end = ends[k]
                    let len = hypot(end.x - far.x, end.y - far.y)
                    guard len > 10 else { continue }
                    let dx = (end.x - far.x) / len, dy = (end.y - far.y) / len
                    let back = min(step, len / 2)
                    var bestShift = 0.0, bestGain: Float = -.infinity
                    for shift in stride(from: -4.0, through: 4.0, by: 1) {
                        let a = (x: end.x - back * dx - shift * dy, y: end.y - back * dy + shift * dx)
                        let e = (x: end.x - shift * dy, y: end.y + shift * dx)
                        let (on, n) = level(a, e, offsets: core), (off, _) = level(a, e, offsets: control)
                        if n >= 20, on - off > bestGain { bestGain = on - off; bestShift = shift }
                    }
                    ends[k] = (x: end.x - bestShift * dy, y: end.y + bestShift * dx)
                }
                for k in [1, 0] {
                    var misses = 0
                    while misses < 3 {
                        let far = ends[1 - k], end = ends[k]
                        let len = hypot(end.x - far.x, end.y - far.y)
                        let dx = (end.x - far.x) / len, dy = (end.y - far.y) / len
                        let from = (x: end.x + Double(misses) * step * dx, y: end.y + Double(misses) * step * dy)
                        var best: (gain: Float, to: (x: Double, y: Double))? = nil
                        var ranOff = false
                        for shift in stride(from: -3.0, through: 3.0, by: 1) {
                            let to = (x: from.x + step * dx - shift * dy, y: from.y + step * dy + shift * dx)
                            let (on, n) = level(from, to, offsets: core)
                            let (off, m) = level(from, to, offsets: control)
                            guard n >= 30, m >= 30 else { ranOff = true; break }
                            // Median of n smoothed samples: about 18 samples per independent one at this blur;
                            // a bar a little above one try's, as it gets seven. Too long a mask costs little.
                            let sd = 1.25 * bg.noise / Float(sqrt(Double(n) / 18))
                            let g = (on - off) / sd
                            if g > 2.5, g > (best?.gain ?? 0) { best = (g, to) }
                        }
                        if ranOff { break }
                        if let best { ends[k] = best.to; misses = 0 } else { misses += 1 }
                    }
                }
            }
            let dxE = ends[1].x - ends[0].x, dyE = ends[1].y - ends[0].y
            let span = hypot(dxE, dyE)
            let vx = dxE / span, vy = dyE / span
            // Cover the wings too, and run a little past the found ends (the faint tail of a meteor, the
            // part of a satellite trail that dipped under the threshold).
            let hw = 3 + 4 * minor
            let ext = hw + 0.03 * span
            let f = Double(b), o = (f - 1) / 2
            out.append(Streak(x0: (ends[0].x - ext * vx) * f + o, y0: (ends[0].y - ext * vy) * f + o,
                              x1: (ends[1].x + ext * vx) * f + o, y1: (ends[1].y + ext * vy) * f + o,
                              halfWidth: hw * f))
        }
        return out
    }

    /// Sky level and noise, like `StarDetector.background` but ignoring missing data: a tile that's mostly
    /// outside the frame takes its level from its neighbours instead of counting as a dark one.
    static func skyModel(_ img: Image, tile: Int) -> BackgroundModel {
        let gw = max(1, (img.width + tile - 1) / tile), gh = max(1, (img.height + tile - 1) / tile)
        var levels = [Float](repeating: .nan, count: gw * gh), sigmas = [Float](repeating: .nan, count: gw * gh)
        img.data.withUnsafeBufferPointer { p in
            for t in 0..<(gw * gh) {
                let tx = t % gw, ty = t / gw
                let y0 = ty * tile, y1 = min(img.height, y0 + tile), x0 = tx * tile, x1 = min(img.width, x0 + tile)
                var v = [Float](); v.reserveCapacity(tile * tile)
                for y in y0..<y1 { for x in x0..<x1 { let s = p[y * img.width + x]; if s.isFinite { v.append(s) } } }
                guard v.count * 2 >= (y1 - y0) * (x1 - x0) else { continue }      // mostly missing: fill later
                let (m, sd) = Stats.clippedMedianSigma(v, kappa: 2.5, iterations: 3)
                levels[t] = m; sigmas[t] = sd
            }
        }
        // Each tile with data: the median of itself and its neighbours with data (smooths over nebulae and big
        // stars, as StarDetector does). Then fill the tiles without data from their filled neighbours.
        func neighbours(_ g: [Float], _ t: Int) -> [Float] {
            let tx = t % gw, ty = t / gw
            var nb = [Float]()
            for dy in -1...1 { for dx in -1...1 {
                let x = tx + dx, y = ty + dy
                if x >= 0, y >= 0, x < gw, y < gh, g[y * gw + x].isFinite { nb.append(g[y * gw + x]) }
            } }
            return nb
        }
        var filled = (0..<(gw * gh)).map { t in levels[t].isFinite ? Stats.median(neighbours(levels, t)) : Float.nan }
        for _ in 0..<(gw + gh) {
            let empty = filled.indices.filter { !filled[$0].isFinite }
            if empty.isEmpty { break }
            let before = filled
            for t in empty { let nb = neighbours(before, t); if !nb.isEmpty { filled[t] = Stats.median(nb) } }
            if filled.filter({ !$0.isFinite }).count == empty.count { break }     // nothing left to fill from
        }
        let goodSigmas = sigmas.filter { $0.isFinite && $0 > 0 }
        let noise = goodSigmas.isEmpty ? 1e-7 : Stats.median(goodSigmas)
        let finite = filled.filter(\.isFinite)
        return BackgroundModel(gridW: gw, gridH: gh, tile: tile, levels: filled.map { $0.isFinite ? $0 : 0 }, noise: max(noise, 1e-7),
                               median: finite.isEmpty ? 0 : Stats.median(finite))
    }

    /// Drop streaks that turn up in the same place in many frames: that's something in the sky (a nebula
    /// filament, a galaxy's edge-on disc), not a satellite, and masking it everywhere would cut a hole.
    /// All frames' streaks must be in the same (registered) coordinates.
    public static func dropRecurring(_ perFrame: [[Streak]], maxFraction: Double = 0.25) -> [[Streak]] {
        let n = perFrame.count
        let limit = max(2, Int((maxFraction * Double(n)).rounded()))
        let all = perFrame.enumerated().flatMap { (i, list) in list.map { (i, $0) } }
        return perFrame.enumerated().map { (i, list) in
            list.filter { s in
                var frames = Set([i])
                for (j, t) in all where j != i && !frames.contains(j) {
                    let d = abs(s.angle - t.angle)
                    guard min(d, .pi - d) < 5 * .pi / 180 else { continue }
                    let m = t.mid
                    if s.distance(m.x, m.y) <= s.halfWidth + t.halfWidth { frames.insert(j) }
                }
                return frames.count <= limit
            }
        }
    }
}
