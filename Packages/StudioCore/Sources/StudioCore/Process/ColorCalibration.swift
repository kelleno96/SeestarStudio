import Foundation

public enum ColorCalibrationMode: String, Codable, CaseIterable, Sendable, Identifiable {
    case photometric = "Photometric (Tycho-2)"
    case averageStar = "Average star = white"
    case backgroundOnly = "Background neutralization only"
    public var id: String { rawValue }
}

public struct ColorCalibrationResult: Sendable {
    public var image: Image
    public var factors: [Float]          // R, G, B multipliers
    public var starsUsed: Int
    public var method: String
    public var points: [(bv: Double, rg: Double, bg: Double)]   // for a diagnostic plot
}

public enum ColorCalibration {
    /// Neutralize the sky background so it has equal R, G, B (removes colour casts from light pollution).
    public static func neutralizeBackground(_ img: Image) -> (Image, [Float]) {
        guard img.channels == 3 else { return (img, [0]) }
        let lum = img.luminance()
        let (lm, ls) = Stats.clippedMedianSigma(Stats.sample(lum, maxSamples: 200_000), kappa: 2)
        // Pixels near the sky level only.
        var sums = [Double](repeating: 0, count: 3), n = 0
        let step = max(1, img.planeSize / 300_000)
        var i = 0
        while i < img.planeSize {
            let l = lum.data[i]
            if l.isFinite && abs(l - lm) < 1.0 * ls {
                for c in 0..<3 { sums[c] += Double(img.data[c * img.planeSize + i]) }
                n += 1
            }
            i += step
        }
        guard n > 100 else { return (img, [0, 0, 0]) }
        let bg = sums.map { Float($0 / Double(n)) }
        let target = bg.reduce(0, +) / 3
        var out = img
        for c in 0..<3 {
            let off = bg[c] - target
            for k in (c * img.planeSize)..<((c + 1) * img.planeSize) { out.data[k] -= off }
        }
        return (out, bg)
    }

    /// Aperture photometry of a star in each channel (background-subtracted with an annulus).
    static func photometry(_ img: Image, _ x: Double, _ y: Double, radius r: Double) -> [Double]? {
        let w = img.width, h = img.height
        let ri = Int(ceil(r * 2.2))
        let xi = Int(x.rounded()), yi = Int(y.rounded())
        guard xi - ri >= 0, yi - ri >= 0, xi + ri < w, yi + ri < h else { return nil }
        var out = [Double]()
        for c in 0..<img.channels {
            var sum = 0.0, cnt = 0.0, ann = [Float]()
            for dy in -ri...ri { for dx in -ri...ri {
                let d = hypot(Double(dx) + Double(xi) - x, Double(dy) + Double(yi) - y)
                let v = img.data[c * img.planeSize + (yi + dy) * w + xi + dx]
                if d <= r { sum += Double(v); cnt += 1 } else if d >= r * 1.5 && d <= r * 2.2 { ann.append(v) }
            } }
            guard ann.count > 8 else { return nil }
            let bg = Double(Stats.median(ann))
            out.append(sum - bg * cnt)
        }
        return out
    }

    /// Calibrate white balance. With a plate solution, uses catalogue B−V colours: the fit of
    /// log(R/G), log(B/G) against B−V is evaluated at the Sun's colour (B−V = 0.65) so a G2V star becomes white.
    public static func calibrate(_ img: Image, mode: ColorCalibrationMode, solution: PlateSolution?) -> ColorCalibrationResult {
        guard img.channels == 3 else { return ColorCalibrationResult(image: img, factors: [1], starsUsed: 0, method: "Mono image", points: []) }
        let (neutral, _) = neutralizeBackground(img)
        if mode == .backgroundOnly {
            return ColorCalibrationResult(image: neutralizeClipped(neutral, source: img), factors: [1, 1, 1], starsUsed: 0, method: "Background neutralized", points: [])
        }
        var points = [(Double, Double, Double)]()
        var ratios = [(Double, Double)]()
        if mode == .photometric, let sol = solution {
            for (s, c) in sol.pairs where !s.saturated && s.peak < 0.8 {
                let bv = c.bv
                guard bv > -0.4 && bv < 2.0, c.vt < 12 else { continue }
                guard let f = photometry(neutral, s.x, s.y, radius: max(2.5, s.fwhm * 1.2)), f.allSatisfy({ $0 > 0 }) else { continue }
                points.append((bv, log(f[0] / f[1]), log(f[2] / f[1])))
            }
        }
        var factors: [Float] = [1, 1, 1]
        var method = ""
        if points.count >= 12 {
            // Robust linear fits (one pass of outlier rejection).
            func robustFit(_ y: [Double]) -> (Double, Double) {
                var xs = points.map { $0.0 }, ys = y
                for _ in 0..<2 {
                    let n = Double(xs.count)
                    let mx = xs.reduce(0, +) / n, my = ys.reduce(0, +) / n
                    var sxy = 0.0, sxx = 0.0
                    for i in 0..<xs.count { sxy += (xs[i] - mx) * (ys[i] - my); sxx += (xs[i] - mx) * (xs[i] - mx) }
                    let b = sxx > 0 ? sxy / sxx : 0, a = my - b * mx
                    let res = zip(xs, ys).map { $1 - (a + b * $0) }
                    let sd = Double(Stats.medianSigma(res.map { Float($0) }).sigma)
                    let keep = res.indices.filter { abs(res[$0]) < 2.5 * max(sd, 1e-3) }
                    if keep.count == xs.count || keep.count < 8 { return (a, b) }
                    xs = keep.map { xs[$0] }; ys = keep.map { ys[$0] }
                }
                let n = Double(xs.count)
                let mx = xs.reduce(0, +) / n, my = ys.reduce(0, +) / n
                var sxy = 0.0, sxx = 0.0
                for i in 0..<xs.count { sxy += (xs[i] - mx) * (ys[i] - my); sxx += (xs[i] - mx) * (xs[i] - mx) }
                let b = sxx > 0 ? sxy / sxx : 0
                return (my - b * mx, b)
            }
            let (ar, br) = robustFit(points.map { $0.1 })
            let (ab, bb) = robustFit(points.map { $0.2 })
            let solar = 0.65
            let rg = exp(ar + br * solar), bgr = exp(ab + bb * solar)
            factors = [Float(1 / rg), 1, Float(1 / bgr)]
            method = "Photometric: \(points.count) catalogue stars, G2V white reference"
        } else {
            // Average-star white balance from detected stars.
            let (stars, _) = StarDetector.detect(neutral.luminance(), sigma: 8, maxStars: 400)
            var rs = [Float](), bs = [Float]()
            for s in stars where !s.saturated && s.peak < 0.8 {
                guard let f = photometry(neutral, s.x, s.y, radius: max(2.5, s.fwhm * 1.2)), f.allSatisfy({ $0 > 0 }) else { continue }
                rs.append(Float(f[0] / f[1])); bs.append(Float(f[2] / f[1]))
            }
            if rs.count >= 10 {
                factors = [1 / Stats.median(rs), 1, 1 / Stats.median(bs)]
                if mode == .photometric && solution != nil {
                    // A real solution, just too few catalogue stars in the usable magnitude/colour range.
                    method = String(format: "Plate solved (%d matches), %d usable catalogue stars (Tycho-2 is complete to V≈11) — average star colour (%d stars)",
                                    solution!.pairs.count, points.count, rs.count)
                } else if mode == .photometric {
                    method = "No plate solution — used average star colour (\(rs.count) stars)"
                } else {
                    method = "Average star colour (\(rs.count) stars)"
                }
            } else {
                method = mode == .photometric && solution != nil
                    ? String(format: "Plate solved (%d matches), %d usable catalogue stars, %d measurable stars — background neutralized only",
                             solution!.pairs.count, points.count, rs.count)
                    : "Not enough stars — background neutralized only"
            }
        }
        // Normalise so the largest factor is 1, and apply around the background level (data is linear float).
        // Scaling down never lifts a pixel past the clip level (the stretch adapts to the overall level, so
        // nothing is lost); scaling up turned the brightest nebula into a pile of clipped, white pixels.
        let mx = factors.max() ?? 1
        factors = factors.map { $0 / mx }
        let bgL = Stats.clippedMedianSigma(Stats.sample(neutral.luminance())).median
        var out = neutral
        for c in 0..<3 {
            let f = factors[c]
            for k in (c * img.planeSize)..<((c + 1) * img.planeSize) { out.data[k] = (out.data[k] - bgL) * f + bgL }
        }
        out = neutralizeClipped(out, source: img)
        return ColorCalibrationResult(image: out, factors: factors, starsUsed: points.isEmpty ? 0 : points.count, method: method,
                                      points: points.map { (bv: $0.0, rg: $0.1, bg: $0.2) })
    }

    /// The level at which each channel of `img` clips, or nil if it doesn't: Seestar's stacks white-balance
    /// before clipping, so each channel tops out at its own value (e.g. R 0.94, B 1.0), shared by many pixels.
    static func clipLevels(_ img: Image) -> [Float?] {
        (0..<img.channels).map { c in
            let p = img.data[(c * img.planeSize)..<((c + 1) * img.planeSize)]
            guard let mx = p.max(), mx > 0.3 else { return nil }
            var n = 0
            for v in p where v >= mx * 0.9995 { n += 1; if n >= 16 { return mx } }
            return nil
        }
    }

    /// Where the sensor clipped, the colour is unknown, and white balance turns the clipped core into a
    /// tinted plateau (each channel stopped at a different level, then got a different factor). Roll those
    /// pixels off to neutral, at the brightest of their channels, over the last 15% below the clip level,
    /// so there is no edge.
    public static func neutralizeClipped(_ img: Image, source: Image) -> Image {
        guard img.channels == 3, source.channels == 3 else { return img }
        let lv = clipLevels(source)
        guard lv.contains(where: { $0 != nil }) else { return img }
        var out = img
        let n = img.planeSize
        out.data.withUnsafeMutableBufferPointer { o in
            source.data.withUnsafeBufferPointer { src in
                parallelRows(img.height) { y in
                    for i in (y * img.width)..<((y + 1) * img.width) {
                        var t: Float = 0
                        for c in 0..<3 { if let L = lv[c] { t = max(t, src[c * n + i] / L) } }
                        guard t > 0.85 else { continue }
                        let x = min(1, (t - 0.85) / 0.15), w = x * x * (3 - 2 * x)
                        let top = max(o[i], o[n + i], o[2 * n + i])
                        for c in 0..<3 { o[c * n + i] += (top - o[c * n + i]) * w }
                    }
                }
            }
        }
        return out
    }
}
