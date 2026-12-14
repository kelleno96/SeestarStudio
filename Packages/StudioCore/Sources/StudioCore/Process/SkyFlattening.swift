import Foundation

/// Smooth sky surfaces for skies a polynomial can't describe, fitted on log(sky) so they multiply, as
/// vignetting does.
///
/// Two places use them:
///
/// * **Per frame, before stacking (`flat(from:)`).** A Seestar without flats has a vignetting falloff that's
///   fixed to the camera, and on an alt-az mount the light-pollution gradient is too (the camera's "up"
///   stays towards the zenith). Stacking rotates the frames (field rotation), which smears that fixed
///   pattern into something with steep, uneven edges that no surface fitted to the *stack* can follow. In
///   camera coordinates it's smooth, so it's measured there: the sky in boxes across every frame,
///   each frame normalised, the median across frames (stars and anything else that moves across the camera
///   drop out), and a smooth surface fitted to that. Every frame is divided by it before registration.
///   Measured on a 14-frame Heart nebula stack under a sky at 39% of full scale: the stack's sky spread
///   fell from ~100 to ~25 (in units of the stack's noise over a sample block), and the nebula kept.
///   The falloff there wasn't round, either (≈5% down along the long edges, ≈1% along the short ones), so
///   a radial lens model fitted it badly — hence a free smooth surface.
/// * **On the finished stack (`run`)**, for whatever gradient is left: the same surface fitted to sky
///   samples across the stack, with samples well above it (nebulae) given no weight.
///
/// The surface is a tensor-product cubic B-spline with a smoothness penalty, so it can bend where the sky
/// bends but not into anything as small as a nebula's structure. The penalty is the trade-off, measured on
/// synthetic frames: on a stack (`run`), 6 knots at 1e-4 leaves a light-pollution dome ~10× flatter than a
/// quadratic and keeps ~80% of a soft nebula a quarter of the frame across, where 1e-5 flattens the dome
/// no better but erases that nebula. The per-frame flat can bend more (1e-5): it's fitted to the median over
/// frames, and kept ~90% of a target fixed at the centre while matching a steep edge falloff to 0.2%.
public enum SkyFlattening {
    /// One sky sample: position (0…1 of the frame), each channel's sky level, and luminance.
    struct Sample { var x: Double; var y: Double; var v: [Double]; var l: Double }

    /// Sky samples on a grid: per box, each channel's clipped median (stars and their haloes clipped away).
    static func samples(_ img: Image, perLongEdge n: Int) -> [Sample] {
        let w = img.width, h = img.height
        let nx = w >= h ? n : max(4, n * w / h), ny = h > w ? n : max(4, n * h / w)
        let bw = w / nx, bh = h / ny
        let lum = img.luminance()
        // Box edges split the frame exactly (a rounded-down box size would leave the last rows out and put
        // every box's centre a little off where it's assumed to be).
        var out = [Sample?](repeating: nil, count: nx * ny)
        DispatchQueue.concurrentPerform(iterations: nx * ny) { k in
            let i = k % nx, j = k / nx
            var lv = [Float](), cv = [[Float]](repeating: [], count: img.channels)
            for y in stride(from: j * h / ny, to: (j + 1) * h / ny, by: 2) { for x in stride(from: i * w / nx, to: (i + 1) * w / nx, by: 2) {
                let v = lum.data[y * w + x]
                guard v.isFinite else { continue }
                lv.append(v)
                for c in 0..<img.channels { cv[c].append(img.data[c * img.planeSize + y * w + x]) }
            } }
            guard lv.count > min(40, bw * bh / 8) else { return }
            let l = Stats.clippedMedianSigma(lv, kappa: 2, iterations: 4).median
            let v = cv.map { Double(Stats.clippedMedianSigma($0, kappa: 2, iterations: 4).median) }
            guard l > 0, v.allSatisfy({ $0 > 0 }) else { return }
            out[k] = Sample(x: (Double(i) + 0.5) / Double(nx), y: (Double(j) + 0.5) / Double(ny), v: v, l: Double(l))
        }
        return out.compactMap { $0 }
    }

    /// The spline grid for a frame: `knots` intervals across, proportionally more down a tall frame.
    struct Grid {
        let kx: Int, ky: Int
        init(knots: Int, aspect: Double) { kx = max(1, knots); ky = max(1, Int((Double(knots) * aspect).rounded())) }
        var nx: Int { kx + 3 }
        var ny: Int { ky + 3 }
        var count: Int { nx * ny }
        func terms(_ x: Double, _ y: Double) -> [Double] {
            let bx = SkyFlattening.bspline(x, kx), by = SkyFlattening.bspline(y, ky)
            var t = [Double](); t.reserveCapacity(count)
            for a in by { for b in bx { t.append(a * b) } }
            return t
        }
    }

    /// Uniform cubic B-spline basis on [0,1] with `n` intervals: n + 3 functions.
    static func bspline(_ x: Double, _ n: Int) -> [Double] {
        var out = [Double](repeating: 0, count: n + 3)
        let s = min(max(x, 0), 1) * Double(n)
        let i = min(n - 1, Int(s)), t = s - Double(i)
        let t2 = t * t, t3 = t2 * t
        out[i] = (1 - 3 * t + 3 * t2 - t3) / 6
        out[i + 1] = (4 - 6 * t2 + 3 * t3) / 6
        out[i + 2] = (1 + 3 * t + 3 * t2 - 3 * t3) / 6
        out[i + 3] = t3 / 6
        return out
    }

    /// Robust penalised least squares: Tukey-biweight IRLS, with a penalty `lambda` on the second differences
    /// of the spline coefficients (scaled by the total weight, so it means the same whatever the sample
    /// count). `upper` is how many robust sigmas above the surface a sample may sit before it gets no weight
    /// at all — lower than below, because what sits above the sky is nebula.
    static func fit(_ rows: [[Double]], _ y: [Double], grid: Grid, lambda: Double, upper: Double = 2.5) -> (coeffs: [Double], weights: [Double]) {
        let n = grid.count
        // Penalty matrix PᵀP, built once.
        var P = [[Double]](repeating: [Double](repeating: 0, count: n), count: n)
        func add(_ idx: [Int]) {
            let c: [Double] = [1, -2, 1]
            for a in 0..<3 { for b in 0..<3 { P[idx[a]][idx[b]] += c[a] * c[b] } }
        }
        for j in 0..<grid.ny { for i in 1..<(grid.nx - 1) { add([j * grid.nx + i - 1, j * grid.nx + i, j * grid.nx + i + 1]) } }
        for i in 0..<grid.nx { for j in 1..<(grid.ny - 1) { add([(j - 1) * grid.nx + i, j * grid.nx + i, (j + 1) * grid.nx + i]) } }

        var w = [Double](repeating: 1, count: y.count)
        var c = [Double](repeating: 0, count: n)
        for it in 0..<10 {
            var M = [[Double]](repeating: [Double](repeating: 0, count: n), count: n), b = [Double](repeating: 0, count: n)
            for k in rows.indices where w[k] > 0 {
                let r = rows[k], wk = w[k]
                let nz = r.indices.filter { r[$0] != 0 }        // 16 of them: the cubic spline's support
                for i in nz { b[i] += wk * r[i] * y[k]; for j in nz { M[i][j] += wk * r[i] * r[j] } }
            }
            let ws = lambda * w.reduce(0, +)
            for i in 0..<n { for j in 0..<n where P[i][j] != 0 { M[i][j] += ws * P[i][j] } }
            c = BackgroundExtraction.gaussSolve(M, b) ?? c
            let res = rows.indices.map { y[$0] - BackgroundExtraction.dot(c, rows[$0]) }
            let s = max(1e-9, BackgroundExtraction.robustSigma(zip(res, w).filter { $0.1 > 0 }.map { $0.0 }))
            var changed = false
            for k in rows.indices {
                let u = res[k] / ((res[k] > 0 ? upper : 4.685) * s)
                let nw = abs(u) < 1 ? (1 - u * u) * (1 - u * u) : 0
                if abs(nw - w[k]) > 1e-4 { changed = true }
                w[k] = nw
            }
            if !changed && it > 1 { break }
        }
        return (c, w)
    }

    /// Evaluate a surface over channel `c` of a w×h image on a coarse grid, interpolated (it's smooth), and
    /// replace every pixel `v` of that channel with `apply(v, model)`.
    static func render(width w: Int, height h: Int, channel c: Int, value: (Double, Double) -> Float,
                       into data: inout [Float], apply: (Float, Float) -> Float) {
        let gs = 8
        let gw = (w + gs - 1) / gs + 1, gh = (h + gs - 1) / gs + 1
        var g = [Float](repeating: 1, count: gw * gh)
        for j in 0..<gh { for i in 0..<gw { g[j * gw + i] = value(min(1, Double(i * gs) / Double(w)), min(1, Double(j * gs) / Double(h))) } }
        data.withUnsafeMutableBufferPointer { O in
            parallelRows(h) { y in
                for x in 0..<w {
                    let fx = Float(x) / Float(gs), fy = Float(y) / Float(gs)
                    let x0 = min(gw - 2, Int(fx)), y0 = min(gh - 2, Int(fy))
                    let ax = fx - Float(x0), ay = fy - Float(y0)
                    let m = (g[y0 * gw + x0] * (1 - ax) + g[y0 * gw + x0 + 1] * ax) * (1 - ay)
                          + (g[(y0 + 1) * gw + x0] * (1 - ax) + g[(y0 + 1) * gw + x0 + 1] * ax) * ay
                    let i = c * w * h + y * w + x
                    O[i] = apply(O[i], m)
                }
            }
        }
    }

    // MARK: - On a finished stack

    public struct Result: Sendable {
        public var corrected: Image
        public var model: Image
        public var samples: [BackgroundSample]
    }

    /// Fit a smooth surface to the stack's sky and take it out: divided (vignetting) or subtracted (light
    /// pollution), keeping the sky's median level (or `pedestal` of it, when subtracting).
    /// - tolerance: nebula protection, as `BackgroundOptions.tolerance` (1 = the default strictness).
    public static func run(_ img: Image, knots: Int = 6, lambda: Double = 1e-4, tolerance: Double = 1,
                           divide: Bool, pedestal: Float = BackgroundExtraction.pedestalFraction) -> Result {
        let w = img.width, h = img.height
        let ss = samples(img, perLongEdge: 40)
        let grid = Grid(knots: knots, aspect: Double(h) / Double(w))
        guard ss.count > grid.count / 2 else {
            return Result(corrected: img, model: Image(width: w, height: h, channels: img.channels), samples: [])
        }
        let rows = ss.map { grid.terms($0.x, $0.y) }
        let upper = 2.5 * max(0.3, tolerance)
        // Which samples are sky: decided on luminance; then each channel fitted on those.
        let (_, lw) = fit(rows, ss.map { log($0.l) }, grid: grid, lambda: lambda, upper: upper)
        let keep = rows.indices.filter { lw[$0] > 0.05 }
        var model = Image(width: w, height: h, channels: img.channels)
        var out = img
        for ch in 0..<img.channels {
            let y = ss.map { log($0.v[ch]) }
            let (c, _) = fit(keep.map { rows[$0] }, keep.map { y[$0] }, grid: grid, lambda: lambda, upper: upper)
            let level = Float(exp(Double(Stats.median(keep.map { Float(y[$0]) }))))
            let value = { (x: Double, yy: Double) in Float(exp(BackgroundExtraction.dot(c, grid.terms(x, yy)))) }
            render(width: w, height: h, channel: ch, value: value, into: &model.data) { _, m in m }
            render(width: w, height: h, channel: ch, value: value, into: &out.data) { v, m in
                divide ? v / max(m, 1e-6) * level : v - m + level * pedestal
            }
        }
        return Result(corrected: out, model: model, samples: keep.map { BackgroundSample(x: ss[$0].x, y: ss[$0].y, manual: false) })
    }
}

// MARK: - Vignetting from the lights themselves (no flats)

/// A smooth flat field in the camera's own coordinates, one surface per channel, normalised to 1 at the
/// sky's median so dividing by it keeps a frame's level.
public struct FrameFlat: Codable, Sendable {
    public var width: Int, height: Int
    public var knots: Int
    public var coeffs: [[Double]]          // per channel, log-domain spline coefficients
    public var norm: [Double]              // per channel: log value at the median sky box
    var grid: SkyFlattening.Grid { SkyFlattening.Grid(knots: knots, aspect: Double(height) / Double(width)) }

    public func value(channel c: Int, x: Double, y: Double) -> Float {
        let k = min(c, coeffs.count - 1)
        return Float(exp(BackgroundExtraction.dot(coeffs[k], grid.terms(x, y)) - norm[k]))
    }

    /// Divide a frame (camera coordinates, the size the flat was made for) by the flat. A frame of another
    /// size is left alone.
    public func apply(to img: inout Image) {
        guard img.width == width, img.height == height else { return }
        for c in 0..<img.channels {
            SkyFlattening.render(width: width, height: height, channel: c, value: { value(channel: c, x: $0, y: $1) },
                                 into: &img.data) { v, m in v / max(m, 0.05) }
        }
    }
}

extension SkyFlattening {
    /// A frame's sky, box by box, per channel (stars clipped away): `n` boxes along the long edge. NaN where a
    /// box has no usable sky. Fine enough (≈50 px boxes on a Seestar frame) to follow the falloff right
    /// into the corners.
    public static func sensorGrid(_ img: Image, perLongEdge n: Int = 72) -> (nx: Int, ny: Int, levels: [[Float]]) {
        let w = img.width, h = img.height
        let nx = w >= h ? n : max(4, n * w / h), ny = h > w ? n : max(4, n * h / w)
        let bw = max(1, w / nx), bh = max(1, h / ny)
        var levels = [[Float]]()
        for c in 0..<img.channels {
            var row = [Float](repeating: .nan, count: nx * ny)
            row.withUnsafeMutableBufferPointer { R in
                DispatchQueue.concurrentPerform(iterations: nx * ny) { k in
                    let i = k % nx, j = k / nx
                    var v = [Float](); v.reserveCapacity(bw * bh / 4)
                    for y in stride(from: j * h / ny, to: (j + 1) * h / ny, by: 2) { for x in stride(from: i * w / nx, to: (i + 1) * w / nx, by: 2) {
                        let s = img.data[c * img.planeSize + y * w + x]; if s.isFinite { v.append(s) }
                    } }
                    if v.count > min(40, bw * bh / 8) { R[k] = Stats.clippedMedianSigma(v, kappa: 2, iterations: 4).median }
                }
            }
            levels.append(row)
        }
        return (nx, ny, levels)
    }

    /// The flat from many frames' sky grids (all from frames of `width`×`height`): each frame normalised to its
    /// own median, the median across frames per box, then a smooth surface fitted robustly so what stays put
    /// on the camera and sits above the sky (the target, at the centre) doesn't pull it up. Needs at least
    /// three frames. Also returns a line describing it.
    public static func flat(from grids: [(nx: Int, ny: Int, levels: [[Float]])], width: Int, height: Int,
                            knots: Int = 5, lambda: Double = 1e-5) -> (FrameFlat, String)? {
        guard let g0 = grids.first, grids.count >= 3,
              grids.allSatisfy({ $0.nx == g0.nx && $0.ny == g0.ny && $0.levels.count == g0.levels.count }) else { return nil }
        let nx = g0.nx, ny = g0.ny, chs = g0.levels.count
        var combined = [[Float]](repeating: [Float](repeating: .nan, count: nx * ny), count: chs)
        for c in 0..<chs {
            let norms = grids.map { g -> Float in let f = g.levels[c].filter(\.isFinite); return f.isEmpty ? .nan : Stats.median(f) }
            for k in 0..<(nx * ny) {
                let v = grids.indices.compactMap { i -> Float? in
                    let x = grids[i].levels[c][k], n = norms[i]
                    return x.isFinite && n.isFinite && x > 0 && n > 0 ? x / n : nil
                }
                if v.count >= max(2, grids.count / 2) { combined[c][k] = Stats.median(v) }
            }
        }
        var pts = [(x: Double, y: Double, k: Int)]()
        for k in 0..<(nx * ny) where (0..<chs).allSatisfy({ combined[$0][k].isFinite && combined[$0][k] > 0 }) {
            pts.append(((Double(k % nx) + 0.5) / Double(nx), (Double(k / nx) + 0.5) / Double(ny), k))
        }
        let grid = Grid(knots: knots, aspect: Double(height) / Double(width))
        guard pts.count > 2 * grid.count else { return nil }
        let rows = pts.map { grid.terms($0.x, $0.y) }
        let lw: [Double] = chs >= 3 ? [0.2126, 0.7152, 0.0722] : [1]
        let ly = pts.map { p in log(lw.indices.reduce(0.0) { $0 + lw[$1] * Double(combined[$1][p.k]) }) }
        let (_, sky) = fit(rows, ly, grid: grid, lambda: lambda)
        let keep = rows.indices.filter { sky[$0] > 0.05 }
        var coeffs = [[Double]](), norm = [Double]()
        for c in 0..<chs {
            let y = pts.map { log(Double(combined[c][$0.k])) }
            let (cf, _) = fit(keep.map { rows[$0] }, keep.map { y[$0] }, grid: grid, lambda: lambda)
            coeffs.append(cf)
            norm.append(Double(Stats.median(keep.map { Float(BackgroundExtraction.dot(cf, rows[$0])) })))
        }
        let flat = FrameFlat(width: width, height: height, knots: knots, coeffs: coeffs, norm: norm)
        // How deep it is: the darkest corner, per channel.
        let corners = [(0.0, 0.0), (1.0, 0.0), (0.0, 1.0), (1.0, 1.0)]
        let depth = (0..<chs).map { c in corners.map { flat.value(channel: c, x: $0.0, y: $0.1) }.min() ?? 1 }
        let note = String(format: "Vignetting from %d frames: corners down to %@ (%d of %d sky boxes)", grids.count,
                          depth.map { String(format: "%.0f%%", $0 * 100) }.joined(separator: "/"), keep.count, pts.count)
        return (flat, note)
    }
}
