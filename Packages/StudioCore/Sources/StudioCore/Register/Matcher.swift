import Foundation

public struct MatchResult: Sendable {
    public var transform: Affine      // maps "from" coordinates → "to" coordinates
    public var inliers: Int
    public var rms: Double            // pixels, in "to" space
    public var pairs: [(Int, Int)]    // (fromIndex, toIndex)
}

/// Star-pattern matching using scale/rotation/flip-invariant triangles, then RANSAC + least squares.
public enum StarMatcher {
    struct Tri { var f0: Float; var f1: Float; var v: (Int, Int, Int) }

    /// Build triangles from each star and pairs of its nearest neighbours.
    static func triangles(_ pts: [(Double, Double)], neighbours k: Int = 8) -> [Tri] {
        let n = pts.count
        var seen = Set<Int64>()
        var tris = [Tri]()
        for i in 0..<n {
            var d = [(Double, Int)]()
            for j in 0..<n where j != i {
                let dx = pts[i].0 - pts[j].0, dy = pts[i].1 - pts[j].1
                d.append((dx * dx + dy * dy, j))
            }
            d.sort { $0.0 < $1.0 }
            let nb = d.prefix(k).map { $0.1 }
            for a in 0..<nb.count { for b in (a + 1)..<nb.count {
                var ids = [i, nb[a], nb[b]].sorted()
                let key = Int64(ids[0]) << 40 | Int64(ids[1]) << 20 | Int64(ids[2])
                if !seen.insert(key).inserted { continue }
                // Sides opposite to each vertex.
                func dist(_ p: Int, _ q: Int) -> Double { hypot(pts[p].0 - pts[q].0, pts[p].1 - pts[q].1) }
                let s0 = dist(ids[1], ids[2]), s1 = dist(ids[0], ids[2]), s2 = dist(ids[0], ids[1])
                var sides = [(s0, ids[0]), (s1, ids[1]), (s2, ids[2])]
                sides.sort { $0.0 < $1.0 }
                guard sides[2].0 > 8, sides[0].0 > 3 else { continue }  // degenerate / tiny
                let f0 = Float(sides[0].0 / sides[2].0), f1 = Float(sides[1].0 / sides[2].0)
                if f1 > 0.97 && f0 > 0.97 { continue }  // nearly equilateral: vertex order ambiguous
                ids = [sides[0].1, sides[1].1, sides[2].1]  // vertices ordered by opposite side length
                tris.append(Tri(f0: f0, f1: f1, v: (ids[0], ids[1], ids[2])))
            }}
        }
        return tris
    }

    /// Find the transform mapping `from` points onto `to` points.
    /// - maxStars: brightest stars to use for pattern matching (inputs should be sorted by brightness).
    public static func match(from: [(Double, Double)], to: [(Double, Double)], maxStars: Int = 60,
                             tolerance: Float = 0.006, inlierRadius: Double = 2.5,
                             scaleRange: ClosedRange<Double> = 0.8...1.25) -> MatchResult? {
        let A = Array(from.prefix(maxStars)), B = Array(to.prefix(maxStars))
        guard A.count >= 4, B.count >= 4 else { return nil }
        let ta = triangles(A), tb = triangles(B).sorted { $0.f0 < $1.f0 }
        guard !ta.isEmpty, !tb.isEmpty else { return nil }
        let keys = tb.map { $0.f0 }

        var votes = [Int](repeating: 0, count: A.count * B.count)
        for t in ta {
            // Binary search for the f0 window.
            var lo = 0, hi = keys.count
            while lo < hi { let m = (lo + hi) / 2; if keys[m] < t.f0 - tolerance { lo = m + 1 } else { hi = m } }
            var j = lo
            while j < keys.count && keys[j] <= t.f0 + tolerance {
                let u = tb[j]
                if abs(u.f1 - t.f1) <= tolerance {
                    votes[t.v.0 * B.count + u.v.0] += 1
                    votes[t.v.1 * B.count + u.v.1] += 1
                    votes[t.v.2 * B.count + u.v.2] += 1
                }
                j += 1
            }
        }
        // Candidate correspondences: best vote per "from" star, kept if it is also the best for the "to" star.
        var cand = [(Int, Int, Int)]()
        for i in 0..<A.count {
            var best = 0, bj = -1
            for j in 0..<B.count where votes[i * B.count + j] > best { best = votes[i * B.count + j]; bj = j }
            guard bj >= 0, best >= 2 else { continue }
            var colBest = 0
            for i2 in 0..<A.count { colBest = max(colBest, votes[i2 * B.count + bj]) }
            if best == colBest { cand.append((i, bj, best)) }
        }
        cand.sort { $0.2 > $1.2 }
        guard cand.count >= 3 else { return nil }

        // RANSAC over 3-point affine fits, preferring high-vote candidates.
        var bestModel: Affine? = nil, bestInl = 0
        let top = Array(cand.prefix(40))
        var rng = SystemRandomNumberGenerator()
        let iterations = 600
        for it in 0..<iterations {
            let s: [(Int, Int, Int)]
            if it < min(top.count - 2, 30) { s = [top[it], top[it + 1], top[it + 2]] }
            else {
                let i0 = Int.random(in: 0..<top.count, using: &rng), i1 = Int.random(in: 0..<top.count, using: &rng), i2 = Int.random(in: 0..<top.count, using: &rng)
                if i0 == i1 || i1 == i2 || i0 == i2 { continue }
                s = [top[i0], top[i1], top[i2]]
            }
            guard let m = fitAffine(s.map { A[$0.0] }, s.map { B[$0.1] }) else { continue }
            let sc = m.scale
            if !scaleRange.contains(sc) { continue }
            // Reject heavy shear (real optical transforms are near-similarity).
            let sx = hypot(m.a, m.d), sy = hypot(m.b, m.e)
            if abs(sx / sy - 1) > 0.08 { continue }
            var inl = 0
            for c in cand {
                let (x, y) = m.apply(A[c.0].0, A[c.0].1)
                if hypot(x - B[c.1].0, y - B[c.1].1) < inlierRadius * 2 { inl += 1 }
            }
            if inl > bestInl { bestInl = inl; bestModel = m }
        }
        guard var model = bestModel, bestInl >= 3 else { return nil }

        // Refine using all stars (not just the brightest) with nearest-neighbour association.
        let grid = SpatialGrid(cell: 8)
        for (k, p) in to.enumerated() { grid.insert(p.0, p.1, k) }
        var pairs = [(Int, Int)](), rms = 0.0
        for radius in [inlierRadius * 2, inlierRadius, inlierRadius] {
            pairs = []
            var used = Set<Int>()
            for (i, p) in from.enumerated() {
                let (x, y) = model.apply(p.0, p.1)
                let near = grid.query(x, y, radius: radius)
                var best: (Double, Double, Int)? = nil, bd = Double.infinity
                for q in near {
                    let dq: Double = (q.0 - x) * (q.0 - x) + (q.1 - y) * (q.1 - y)
                    if dq < bd { bd = dq; best = q }
                }
                guard let best else { continue }
                if used.insert(best.2).inserted { pairs.append((i, best.2)) }
            }
            guard pairs.count >= 3, let m = fitAffine(pairs.map { from[$0.0] }, pairs.map { to[$0.1] }) else { break }
            model = m
        }
        var se = 0.0
        for (i, j) in pairs {
            let (x, y) = model.apply(from[i].0, from[i].1)
            let ex: Double = x - to[j].0, ey: Double = y - to[j].1
            se += ex * ex + ey * ey
        }
        rms = pairs.isEmpty ? 0 : sqrt(se / Double(pairs.count))
        guard pairs.count >= max(5, min(from.count, to.count) / 10) || pairs.count >= 6 else { return nil }
        return MatchResult(transform: model, inliers: pairs.count, rms: rms, pairs: pairs)
    }

    /// Least-squares affine fit (>= 3 points).
    public static func fitAffine(_ src: [(Double, Double)], _ dst: [(Double, Double)]) -> Affine? {
        let n = src.count
        guard n >= 3 else { return nil }
        // Normal equations for [x y 1] * [a b c]^T = x'
        var m = [[Double]](repeating: [Double](repeating: 0, count: 3), count: 3)
        var vx = [0.0, 0.0, 0.0], vy = [0.0, 0.0, 0.0]
        for k in 0..<n {
            let r = [src[k].0, src[k].1, 1.0]
            for i in 0..<3 {
                for j in 0..<3 { m[i][j] += r[i] * r[j] }
                vx[i] += r[i] * dst[k].0; vy[i] += r[i] * dst[k].1
            }
        }
        guard let px = solve3(m, vx), let py = solve3(m, vy) else { return nil }
        return Affine(a: px[0], b: px[1], c: px[2], d: py[0], e: py[1], f: py[2])
    }

    static func solve3(_ m: [[Double]], _ v: [Double]) -> [Double]? {
        var a = m, b = v
        for col in 0..<3 {
            var piv = col
            for r in col..<3 where abs(a[r][col]) > abs(a[piv][col]) { piv = r }
            if abs(a[piv][col]) < 1e-12 { return nil }
            a.swapAt(col, piv); b.swapAt(col, piv)
            for r in 0..<3 where r != col {
                let f = a[r][col] / a[col][col]
                for c in col..<3 { a[r][c] -= f * a[col][c] }
                b[r] -= f * b[col]
            }
        }
        return (0..<3).map { b[$0] / a[$0][$0] }
    }
}
