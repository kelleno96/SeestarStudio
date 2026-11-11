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
    public init() {}
}

public struct BackgroundResult: Sendable {
    public var corrected: Image
    public var model: Image
    public var samples: [BackgroundSample]   // the samples actually used
}

/// Gradient / light-pollution removal by fitting a smooth 2-D polynomial to sky samples.
public enum BackgroundExtraction {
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
            return BackgroundResult(corrected: img, model: Image(width: w, height: h, channels: img.channels), samples: [])
        }
        // Iteratively reject automatic samples sitting on nebulosity (above the fitted surface).
        var keep = meas
        let deg = max(1, min(4, o.degree))
        for _ in 0..<4 {
            let coeffs = fit(keep.map { ($0.s.x, $0.s.y, Double($0.l)) }, degree: deg)
            let res = keep.map { Float(Double($0.l) - eval(coeffs, $0.s.x, $0.s.y, deg)) }
            let (_, sg) = Stats.medianSigma(res)
            let next = zip(keep, res).filter { $0.0.s.manual || $0.1 < o.tolerance * max(sg, 1e-7) * 2 }.map { $0.0 }
            if next.count == keep.count || next.count < 6 { break }
            keep = next
        }
        // Fit each channel and evaluate on a coarse grid, then interpolate (fast & smooth).
        var model = Image(width: w, height: h, channels: img.channels)
        var corrected = img
        for ch in 0..<img.channels {
            let coeffs = fit(keep.map { ($0.s.x, $0.s.y, Double($0.v[ch])) }, degree: deg)
            let pedestal = Float(Stats.median(keep.map { $0.v[ch] }))
            model.data.withUnsafeMutableBufferPointer { M in
                corrected.data.withUnsafeMutableBufferPointer { C in
                    parallelRows(h) { y in
                        let ny = (Double(y) + 0.5) / Double(h)
                        for x in 0..<w {
                            let i = ch * w * h + y * w + x
                            let m = Float(eval(coeffs, (Double(x) + 0.5) / Double(w), ny, deg))
                            M[i] = m
                            if o.subtract { C[i] = C[i] - m + pedestal * 0.15 }
                            else { C[i] = C[i] / max(m, 1e-6) * pedestal }
                        }
                    }
                }
            }
        }
        return BackgroundResult(corrected: corrected, model: model, samples: keep.map { $0.s })
    }

    static func terms(_ x: Double, _ y: Double, _ d: Int) -> [Double] {
        let u = x * 2 - 1, v = y * 2 - 1
        var t = [Double]()
        for i in 0...d { for j in 0...(d - i) { t.append(pow(u, Double(i)) * pow(v, Double(j))) } }
        return t
    }

    static func fit(_ pts: [(Double, Double, Double)], degree d: Int) -> [Double] {
        let rows = pts.map { terms($0.0, $0.1, d) }
        return PlateSolver.leastSquares(rows, pts.map { $0.2 }) ?? [Double](repeating: 0, count: rows.first?.count ?? 1)
    }

    static func eval(_ c: [Double], _ x: Double, _ y: Double, _ d: Int) -> Double {
        let t = terms(x, y, d)
        var s = 0.0
        for i in 0..<min(t.count, c.count) { s += t[i] * c[i] }
        return s
    }
}
