import Foundation

public struct BackgroundSample: Codable, Hashable, Sendable {
    public var x: Double   // normalised 0...1 image coordinates (file order)
    public var y: Double
    public var manual: Bool
    public init(x: Double, y: Double, manual: Bool) { self.x = x; self.y = y; self.manual = manual }
}

public struct BackgroundOptions: Codable, Hashable, Sendable {
    public var degree: Int = 2            // polynomial degree (1–4)
    public var gridSize: Int = 16         // automatic samples per long edge
    public var tolerance: Float = 1.0     // sample rejection (σ above the model)
    public var subtract = true            // false = divide (for flat-like vignetting)
    public var manualSamples: [BackgroundSample] = []
    public var useAutomatic = true
    /// Choose the polynomial degree by leave-one-out cross-validation instead of using `degree`.
    /// The fixed high degrees are a trap: past the point where the surface can describe the sky it
    /// starts describing the nebula, and subtracting that puts a gradient *back* (see `BackgroundExtraction`).
    public var autoDegree = false
    /// How cautiously to fit: 0 (the default) is today's behaviour for every single-night stack. Above 0
    /// the fit demands more sky samples per coefficient and keeps a tighter sky mask, because a shallow
    /// stack's own noise makes a loose fit chase structure. Set by the night-wise stack, which flattens
    /// each night on its own (`NightCombiner.backgroundOptions`).
    public var conservative: Float = 0
    public init() {}

    enum CodingKeys: String, CodingKey { case degree, gridSize, tolerance, subtract, manualSamples, useAutomatic, autoDegree, conservative }
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        degree = try c.decodeIfPresent(Int.self, forKey: .degree) ?? 2
        gridSize = try c.decodeIfPresent(Int.self, forKey: .gridSize) ?? 16
        tolerance = try c.decodeIfPresent(Float.self, forKey: .tolerance) ?? 1.0
        subtract = try c.decodeIfPresent(Bool.self, forKey: .subtract) ?? true
        manualSamples = try c.decodeIfPresent([BackgroundSample].self, forKey: .manualSamples) ?? []
        useAutomatic = try c.decodeIfPresent(Bool.self, forKey: .useAutomatic) ?? true
        autoDegree = try c.decodeIfPresent(Bool.self, forKey: .autoDegree) ?? false
        conservative = try c.decodeIfPresent(Float.self, forKey: .conservative) ?? 0
    }
}

public struct BackgroundResult: Sendable {
    public var corrected: Image
    public var model: Image
    public var samples: [BackgroundSample]   // the samples actually used
    public var degree: Int                   // the degree the surface was actually fitted with
    public init(corrected: Image, model: Image, samples: [BackgroundSample], degree: Int) {
        self.corrected = corrected; self.model = model; self.samples = samples; self.degree = degree
    }
}

/// Gradient / light-pollution removal by fitting a smooth 2-D polynomial to sky samples.
///
/// Three things decide whether the result looks right, and the first two are easy to get wrong:
///
/// * **The samples must be clean sky.** A grid over the whole frame lands on stars, satellite trails and
///   nebulae; on real Seestar stacks 12–60% of the automatic samples sit within a star's own width of a
///   detected star. Rejection alone is not enough — it is a hard cut, and one surviving sample still drags
///   a least-squares surface. So the fit is re-run with Tukey biweight weights (IRLS) on top of the cut.
/// * **The basis must be conditioned.** The old fit used raw monomials uⁱvʲ, whose Gram matrix over
///   [-1,1]² is Hilbert-like: at degree 4 a few off samples turn the high-order coefficients into
///   oscillation. Chebyshev products Tᵢ(u)Tⱼ(v) are orthogonal over the square, so the normal equations
///   stay well conditioned and the coefficients mean what they say.
/// * **The degree must not outrun the data.** Measured against a synthetic stack with a known 6× 
///   corner-to-corner gradient: degree 2 recovers it to 1–4% residual tilt, but degree 3 at a loose
///   tolerance leaves 56% and degree 4 leaves 36% — the surface has started following the nebula, so
///   subtracting it puts a *new* gradient back. `autoDegree` picks the degree by cross-validation.
public enum BackgroundExtraction {
    /// Sky level left standing after the model is subtracted, as a fraction of the fitted sky.
    /// Zero would be a truly black sky; 0.15 keeps a little headroom above the noise so the stretch's
    /// shadow clip does not eat the top of the sky distribution.
    static let pedestalFraction: Float = 0.15

    /// Fast, automatic version used for previews.
    public static func quick(_ img: Image) -> Image {
        var o = BackgroundOptions(); o.degree = 2; o.gridSize = 12
        return run(img, options: o).corrected
    }

    public static func run(_ img: Image, options o: BackgroundOptions) -> BackgroundResult {
        let w = img.width, h = img.height
        let lum = img.luminance()
        let box = max(5, min(w, h) / 60)    // half-size of a sample box in pixels
        // Candidate positions.
        var cands = [BackgroundSample]()
        if o.useAutomatic {
            let n = max(4, o.gridSize)
            let nx = w >= h ? n : max(3, n * w / h), ny = h > w ? n : max(3, n * h / w)
            for j in 0..<ny { for i in 0..<nx {
                cands.append(BackgroundSample(x: (Double(i) + 0.5) / Double(nx), y: (Double(j) + 0.5) / Double(ny), manual: false))
            } }
        }
        cands += o.manualSamples
        // Robust median per sample box, per channel.
        struct S { var s: BackgroundSample; var v: [Float]; var l: Float }
        var meas = [S]()
        for c in cands {
            let px = Int(c.x * Double(w)), py = Int(c.y * Double(h))
            var lv = [Float](), cv = [[Float]](repeating: [], count: img.channels)
            for y in stride(from: max(0, py - box), to: min(h, py + box), by: 2) {
                for x in stride(from: max(0, px - box), to: min(w, px + box), by: 2) {
                    let v = lum.data[y * w + x]
                    if !v.isFinite { continue }
                    lv.append(v)
                    for ch in 0..<img.channels { cv[ch].append(img.data[ch * img.planeSize + y * w + x]) }
                }
            }
            if lv.count < 10 { continue }
            // Use the lower part of the distribution to avoid stars.
            let (lm, _) = Stats.clippedMedianSigma(lv, kappa: 2, iterations: 3)
            meas.append(S(s: c, v: cv.map { Stats.clippedMedianSigma($0, kappa: 2, iterations: 3).median }, l: lm))
        }
        guard meas.count >= 6 else {
            return BackgroundResult(corrected: img, model: Image(width: w, height: h, channels: img.channels),
                                    samples: [], degree: max(1, min(4, o.degree)))
        }
        // Reject automatic samples that are not sky, then refit with robust weights. Rejection is a
        // blunt instrument, so it is allowed to stop early: if it would strip the sample set below a
        // usable size the weights take over instead. (It used to `break` and keep the *contaminated*
        // set, which is exactly when the contamination mattered most.)
        var keep = meas
        let wanted = max(1, min(4, o.degree))
        let lumPoints = { (set: [S]) in set.map { ($0.s.x, $0.s.y, Double($0.l)) } }
        let deg = o.autoDegree ? chooseDegree(lumPoints(meas), maxDegree: wanted) : wanted
        let tol = max(0.1, Double(o.tolerance))
        // A surface with (d+1)(d+2)/2 coefficients needs samples to spare, or the fit stops being a fit
        // and becomes an interpolation through whatever survived — which at degree 4 is a disaster. A
        // cautious fit (a shallow night flattened on its own) asks for more of them still.
        let conservative = min(1, max(0, Double(o.conservative)))
        let minSamples = max(12, Int(Double(4 * (deg + 1) * (deg + 2) / 2) * (1 + conservative)))
        for _ in 0..<6 {
            guard keep.count > minSamples else { break }
            let coeffs = robustFit(lumPoints(keep), degree: deg)
            let res = keep.map { Double($0.l) - eval(coeffs, $0.s.x, $0.s.y, deg) }
            let (_, sg) = Stats.medianSigma(res.map { Float($0) })
            let s = max(Double(sg), 1e-9)
            // Two-sided: a sample far *below* the surface is as useless as one far above it
            // (a trail, a cosmic ray, a corner the surface overshoots).
            let next = zip(keep, res).filter { $0.0.s.manual || (abs($0.1) < 2 * tol * s) }.map { $0.0 }
            if next.count == keep.count || next.count < minSamples { break }
            keep = next
        }
        let usedDegree = o.autoDegree ? chooseDegree(lumPoints(keep), maxDegree: wanted) : deg
        // Fit each channel and evaluate on a coarse grid, then interpolate (fast & smooth).
        var model = Image(width: w, height: h, channels: img.channels)
        var corrected = img
        for ch in 0..<img.channels {
            let coeffs = robustFit(keep.map { ($0.s.x, $0.s.y, Double($0.v[ch])) }, degree: usedDegree)
            let pedestal = Float(Stats.median(keep.map { $0.v[ch] }))
            model.data.withUnsafeMutableBufferPointer { M in
                corrected.data.withUnsafeMutableBufferPointer { C in
                    parallelRows(h) { y in
                        let ny = (Double(y) + 0.5) / Double(h)
                        for x in 0..<w {
                            let i = ch * w * h + y * w + x
                            let m = Float(eval(coeffs, (Double(x) + 0.5) / Double(w), ny, usedDegree))
                            M[i] = m
                            if o.subtract { C[i] = C[i] - m + pedestal * pedestalFraction }
                            else { C[i] = C[i] / max(m, 1e-6) * pedestal }
                        }
                    }
                }
            }
        }
        return BackgroundResult(corrected: corrected, model: model, samples: keep.map { $0.s }, degree: usedDegree)
    }

    // MARK: - Fit

    /// Chebyshev products Tᵢ(u)·Tⱼ(v) with i+j ≤ d, u,v ∈ [-1,1]. Orthogonal over the unit square,
    /// so the normal equations stay well conditioned at every degree (monomials do not).
    static func terms(_ x: Double, _ y: Double, _ d: Int) -> [Double] {
        let u = x * 2 - 1, v = y * 2 - 1
        var tu = [1.0, u], tv = [1.0, v]
        if d >= 2 { for k in 2...d { tu.append(2 * u * tu[k - 1] - tu[k - 2]); tv.append(2 * v * tv[k - 1] - tv[k - 2]) } }
        var t = [Double](); t.reserveCapacity((d + 1) * (d + 2) / 2)
        for i in 0...d { for j in 0...(d - i) { t.append(tu[i] * tv[j]) } }
        return t
    }

    /// Order (i+j) of basis column `k` for degree `d`, matching `terms`.
    static func order(_ k: Int, _ d: Int) -> Int {
        var n = 0, left = k
        while n < d && left >= d - n + 1 { left -= d - n + 1; n += 1 }
        return n
    }

    /// Least squares in the Chebyshev basis, re-weighted by Tukey's biweight until the weights settle.
    /// Samples listed in `manual` keep the weight they were given (the caller gives them 1): they are
    /// the user's own choice of sky and must never be down-weighted away.
    static func robustFit(_ pts: [(Double, Double, Double)], degree d: Int, manual: [Double]? = nil) -> [Double] {
        guard !pts.isEmpty else { return [Double](repeating: 0, count: terms(0, 0, d).count) }
        let rows = pts.map { terms($0.0, $0.1, d) }
        let y = pts.map { $0.2 }
        var w = manual ?? [Double](repeating: 1, count: pts.count)
        var coeffs = solve(rows, y, w)
        for _ in 0..<4 {
            var r = [Double](repeating: 0, count: pts.count)
            for k in pts.indices { r[k] = y[k] - dot(coeffs, rows[k]) }
            let scale = robustSigma(r)
            guard scale > 1e-12 else { break }
            let c = 4.685 * scale                    // Tukey's tuning constant: ~95% efficiency on Gaussian noise
            var settled = true
            for k in pts.indices {
                let nw: Double
                if let m = manual?[k], m > 0 { nw = m }
                else {
                    let u = r[k] / c
                    if abs(u) < 1 { let q = 1 - u * u; nw = q * q } else { nw = 0 }
                }
                if abs(nw - w[k]) > 1e-9 { settled = false }
                w[k] = nw
            }
            coeffs = solve(rows, y, w)
            if settled { break }
        }
        return coeffs
    }

    /// MAD-based sigma of a residual sample.
    static func robustSigma(_ v: [Double]) -> Double {
        guard !v.isEmpty else { return 0 }
        let a = v.sorted()
        let med = a[a.count / 2]
        let dev = a.map { abs($0 - med) }.sorted()
        return 1.4826 * Double(dev[dev.count / 2])
    }

    /// Pick the degree that predicts held-out samples best, by 5-fold cross-validation over 1...maxDegree.
    /// Deterministic (samples are dealt to folds by index) and cheap: a handful of ≤15×15 solves.
    /// Degrees the sample set cannot support are skipped, so this can only lower the degree.
    static func chooseDegree(_ pts: [(Double, Double, Double)], maxDegree: Int) -> Int {
        let hi = max(1, min(4, maxDegree))
        guard pts.count >= 5 * (hi + 3) else { return hi }
        var best = 1, bestErr = Double.greatestFiniteMagnitude
        for d in 1...hi {
            guard pts.count >= 4 * (d + 1) * (d + 2) / 2 else { break }
            var err = 0.0
            for f in 0..<5 {
                let test = pts.enumerated().filter { $0.offset % 5 == f }.map { $0.element }
                let train = pts.enumerated().filter { $0.offset % 5 != f }.map { $0.element }
                guard train.count > terms(0, 0, d).count + 2 else { continue }
                let c = robustFit(train, degree: d)
                for p in test { let e = p.2 - eval(c, p.0, p.1, d); err += e * e }
            }
            if err < bestErr { bestErr = err; best = d }
        }
        return best
    }

    static func dot(_ a: [Double], _ b: [Double]) -> Double { var s = 0.0; for i in 0..<min(a.count, b.count) { s += a[i] * b[i] }; return s }

    static func solve(_ rows: [[Double]], _ y: [Double], _ w: [Double]) -> [Double] {
        let n = rows.first?.count ?? 0
        var M = [[Double]](repeating: [Double](repeating: 0, count: n), count: n), v = [Double](repeating: 0, count: n)
        for k in rows.indices {
            let wk = w[k]
            if wk <= 0 { continue }
            for i in 0..<n { v[i] += wk * rows[k][i] * y[k]; for j in 0..<n { M[i][j] += wk * rows[k][i] * rows[k][j] } }
        }
        return gaussSolve(M, v) ?? [Double](repeating: 0, count: n)
    }

    static func gaussSolve(_ m: [[Double]], _ v: [Double]) -> [Double]? {
        var a = m, b = v
        let n = b.count
        for col in 0..<n {
            var piv = col
            for r in col..<n where abs(a[r][col]) > abs(a[piv][col]) { piv = r }
            if abs(a[piv][col]) < 1e-300 { return nil }
            a.swapAt(col, piv); b.swapAt(col, piv)
            for r in 0..<n where r != col {
                let f = a[r][col] / a[col][col]
                if f == 0 { continue }
                for c in col..<n { a[r][c] -= f * a[col][c] }
                b[r] -= f * b[col]
            }
        }
        return (0..<n).map { b[$0] / a[$0][$0] }
    }

    static func eval(_ c: [Double], _ x: Double, _ y: Double, _ d: Int) -> Double {
        let t = terms(x, y, d)
        var s = 0.0
        for i in 0..<min(t.count, c.count) { s += t[i] * c[i] }
        return s
    }
}