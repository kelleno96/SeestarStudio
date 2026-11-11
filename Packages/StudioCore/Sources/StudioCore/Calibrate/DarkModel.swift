import Foundation

/// A per-pixel thermal model of the sensor's dark signal, fitted to every master dark in the library:
///
///     dark(t, T) = B + C · t · 2^((T − T₀) / d)
///
/// B is the per-pixel bias/offset pattern, C the per-pixel dark-current rate, d the global doubling
/// temperature (°C) and T₀ the reference temperature. Fitting all masters together means a dark can be
/// synthesised for any light frame's exact exposure and sensor temperature, and — because it averages
/// many masters — it is far less noisy than any single 5-frame master.
public final class DarkModel: @unchecked Sendable {
    public let width: Int, height: Int
    public let bias: [Float]          // B (normalised 0…1 units, includes the camera offset)
    public let rate: [Float]          // C (per second at T₀)
    public let thermal: [Float]?      // A: exposure-independent thermal term (amp glow / readout heating)
    public let doublingTemperature: Double
    public let referenceTemperature: Double
    public let sources: [DarkInfo]
    public let temperatureRange: ClosedRange<Double>
    public let biasLevel: Float       // camera BIAS keyword (normalised)

    init(width: Int, height: Int, bias: [Float], rate: [Float], thermal: [Float]?, doubling: Double, tref: Double, sources: [DarkInfo], biasLevel: Float) {
        self.width = width; self.height = height; self.bias = bias; self.rate = rate; self.thermal = thermal
        doublingTemperature = doubling; referenceTemperature = tref; self.sources = sources
        let ts = sources.map { $0.temperature }
        temperatureRange = (ts.min() ?? 0)...(ts.max() ?? 0)
        self.biasLevel = biasLevel
    }

    public var summary: String {
        String(format: "Dark model from %d masters (%.0f–%.0f °C, %@ s): dark current doubles every %.1f °C",
               sources.count, temperatureRange.lowerBound, temperatureRange.upperBound,
               Array(Set(sources.map { $0.exposure.formatted() })).sorted { (Double($0) ?? 0) < (Double($1) ?? 0) }.joined(separator: "/"),
               doublingTemperature)
    }

    @inline(__always) func factor(exposure t: Double, temperature T: Double) -> Float {
        Float(t * pow(2, (T - referenceTemperature) / doublingTemperature))
    }

    /// Whether the given darks can support a model (needs a spread of temperatures).
    public static func canFit(_ darks: [DarkInfo]) -> Bool {
        guard darks.count >= 3 else { return false }
        let ts = darks.map { $0.temperature }
        return (ts.max()! - ts.min()!) >= 2
    }

    /// Fit the model. `doubling` nil = fit it from the data (search 3…15 °C).
    public static func fit(_ darks: [DarkInfo], doubling fixedD: Double? = nil, thermalTerm: Bool? = nil) throws -> DarkModel {
        guard canFit(darks) else { throw NSError(domain: "DarkModel", code: 1, userInfo: [NSLocalizedDescriptionKey: "Need ≥3 master darks spanning ≥2 °C"]) }
        var imgs = [Image](), infos = [DarkInfo]()
        var biasLevel: Float = 2065 / 65535
        for d in darks {
            guard let (img, h) = try? FITS.read(d.url), img.channels == 1 else { continue }
            if let first = imgs.first, first.width != img.width || first.height != img.height { continue }
            if let b = h.double("BIAS") { biasLevel = Float(b / 65535) }
            imgs.append(img); infos.append(d)
        }
        guard imgs.count >= 3 else { throw NSError(domain: "DarkModel", code: 2, userInfo: [NSLocalizedDescriptionKey: "Couldn't read enough master darks"]) }
        let w = imgs[0].width, h = imgs[0].height, n = w * h, m = imgs.count
        let tref = (infos.map { $0.temperature }.reduce(0, +) / Double(m) * 10).rounded() / 10

        // 1) Doubling temperature from the pixels that carry real dark current (largest spread across masters).
        var d = fixedD ?? 6.5
        if fixedD == nil {
            var spread = [(Float, Int)]()
            let step = max(1, n / 400_000)
            var i = 0
            while i < n {
                var lo = Float.infinity, hi = -Float.infinity
                for k in 0..<m { let v = imgs[k].data[i]; lo = min(lo, v); hi = max(hi, v) }
                spread.append((hi - lo, i)); i += step
            }
            spread.sort { $0.0 > $1.0 }
            let sample = spread.prefix(20_000).map { $0.1 }
            func sse(_ dd: Double) -> Double {
                let x = infos.map { $0.exposure * pow(2, ($0.temperature - tref) / dd) }
                let xm = x.reduce(0, +) / Double(m)
                let sxx = x.reduce(0) { $0 + ($1 - xm) * ($1 - xm) }
                var total = 0.0
                for p in sample {
                    var ym = 0.0
                    for k in 0..<m { ym += Double(imgs[k].data[p]) }
                    ym /= Double(m)
                    var sxy = 0.0
                    for k in 0..<m { sxy += (x[k] - xm) * (Double(imgs[k].data[p]) - ym) }
                    let c = sxy / sxx, b = ym - c * xm
                    for k in 0..<m { let r = Double(imgs[k].data[p]) - (b + c * x[k]); total += r * r }
                }
                return total
            }
            var lo = 3.0, hi = 15.0
            for _ in 0..<40 {
                let a = lo + (hi - lo) * 0.382, b = lo + (hi - lo) * 0.618
                if sse(a) < sse(b) { hi = b } else { lo = a }
            }
            d = (lo + hi) / 2
        }

        // 2) Per-pixel weighted least squares for B and C, with one pass of outlier rejection
        //    (a cosmic ray or a glitch in one master shouldn't bend the fit).
        let x = infos.map { Float($0.exposure * pow(2, ($0.temperature - tref) / d)) }
        let g = infos.map { Float(pow(2, ($0.temperature - tref) / d)) }
        // The extra thermal term is only identifiable with several exposures at overlapping temperatures.
        let useA = thermalTerm ?? false   // tested: doesn't improve leave-one-out accuracy on Seestar darks
        var B = [Float](repeating: 0, count: n), C = [Float](repeating: 0, count: n)
        var A = [Float](repeating: 0, count: useA ? n : 0)
        // Typical per-master noise, for the outlier threshold.
        let noise = Stats.medianSigma(Stats.sample(imgs[0], maxSamples: 100_000)).sigma
        let thr = max(noise * 6, 1e-5)
        let planes = imgs.map { $0.data }
        B.withUnsafeMutableBufferPointer { Bp in
            C.withUnsafeMutableBufferPointer { Cp in
                A.withUnsafeMutableBufferPointer { Ap in
                    parallelRows(h) { row in
                        var y = [Float](repeating: 0, count: m), wt = [Float](repeating: 1, count: m)
                        for col in 0..<w {
                            let p = row * w + col
                            for k in 0..<m { y[k] = planes[k][p]; wt[k] = 1 }
                            var (b, c, a) = useA ? DarkModel.wls3(x, g, y, wt, m) : { let r = DarkModel.wls(x, y, wt, m); return (r.0, r.1, Float(0)) }()
                            var worst = -1, wr: Float = thr
                            for k in 0..<m { let r = abs(y[k] - (b + c * x[k] + a * g[k])); if r > wr { wr = r; worst = k } }
                            if worst >= 0 && m > 4 {
                                wt[worst] = 0
                                (b, c, a) = useA ? DarkModel.wls3(x, g, y, wt, m) : { let r = DarkModel.wls(x, y, wt, m); return (r.0, r.1, Float(0)) }()
                            }
                            Bp[p] = b; Cp[p] = c
                            if useA { Ap[p] = a }
                        }
                    }
                }
            }
        }
        return DarkModel(width: w, height: h, bias: B, rate: C, thermal: useA ? A : nil, doubling: d, tref: tref, sources: infos, biasLevel: biasLevel)
    }

    @inline(__always) static func wls(_ x: [Float], _ y: [Float], _ w: [Float], _ m: Int) -> (Float, Float) {
        var sw: Float = 0, sx: Float = 0, sy: Float = 0
        for k in 0..<m { sw += w[k]; sx += w[k] * x[k]; sy += w[k] * y[k] }
        let xm = sx / sw, ym = sy / sw
        var sxx: Float = 0, sxy: Float = 0
        for k in 0..<m { let dx = x[k] - xm; sxx += w[k] * dx * dx; sxy += w[k] * dx * (y[k] - ym) }
        let c = sxx > 0 ? sxy / sxx : 0
        return (ym - c * xm, c)
    }

    /// Weighted least squares for y = b + c·x + a·g (3×3 normal equations, Cramer's rule).
    @inline(__always) static func wls3(_ x: [Float], _ g: [Float], _ y: [Float], _ w: [Float], _ m: Int) -> (Float, Float, Float) {
        var s1: Double = 0, sx: Double = 0, sg: Double = 0, sxx: Double = 0, sxg: Double = 0, sgg: Double = 0
        var sy: Double = 0, sxy: Double = 0, sgy: Double = 0
        for k in 0..<m {
            let wk = Double(w[k]), xk = Double(x[k]), gk = Double(g[k]), yk = Double(y[k])
            s1 += wk; sx += wk * xk; sg += wk * gk; sxx += wk * xk * xk; sxg += wk * xk * gk; sgg += wk * gk * gk
            sy += wk * yk; sxy += wk * xk * yk; sgy += wk * gk * yk
        }
        let det = s1 * (sxx * sgg - sxg * sxg) - sx * (sx * sgg - sxg * sg) + sg * (sx * sxg - sxx * sg)
        if abs(det) < 1e-12 { let r = wls(x, y, w, m); return (r.0, r.1, 0) }
        let db = sy * (sxx * sgg - sxg * sxg) - sx * (sxy * sgg - sxg * sgy) + sg * (sxy * sxg - sxx * sgy)
        let dc = s1 * (sxy * sgg - sgy * sxg) - sy * (sx * sgg - sxg * sg) + sg * (sx * sgy - sxy * sg)
        let da = s1 * (sxx * sgy - sxg * sxy) - sx * (sx * sgy - sxy * sg) + sy * (sx * sxg - sxx * sg)
        return (Float(db / det), Float(dc / det), Float(da / det))
    }

    /// Synthesize a dark frame for an exact exposure and sensor temperature.
    public func synthesize(exposure: Double, temperature: Double) -> Image {
        let f = factor(exposure: exposure, temperature: temperature)
        let gT = Float(pow(2, (temperature - referenceTemperature) / doublingTemperature))
        let A = thermal
        var out = [Float](repeating: 0, count: width * height)
        out.withUnsafeMutableBufferPointer { o in
            bias.withUnsafeBufferPointer { b in
                rate.withUnsafeBufferPointer { c in
                    parallelRows(height) { y in
                        let s = y * width
                        if let A { for i in s..<(s + width) { o[i] = b[i] + c[i] * f + A[i] * gT } }
                        else { for i in s..<(s + width) { o[i] = b[i] + c[i] * f } }
                    }
                }
            }
        }
        return Image(width: width, height: height, channels: 1, data: out)
    }

    /// The model interpolates temperature well, but shouldn't extrapolate far in exposure time.
    public func covers(exposure: Double) -> Bool {
        let es = sources.map { $0.exposure }
        return exposure >= (es.min() ?? 0) * 0.9 && exposure <= (es.max() ?? 0) * 1.1
    }

    /// A MasterDark (with hot-pixel map) for a light frame.
    public func master(exposure: Double, temperature: Double) -> MasterDark {
        let info = DarkInfo(url: URL(fileURLWithPath: String(format: "Modeled %.1fs @ %.1f°C", exposure, temperature)),
                            exposure: exposure, temperature: temperature, date: nil)
        return MasterDark(info: info, image: synthesize(exposure: exposure, temperature: temperature), bias: biasLevel)
    }

    // MARK: Validation

    public struct Validation: Sendable, CustomStringConvertible {
        public var name: String
        public var modelRMS: Double, nearestRMS: Double           // all pixels (ADU)
        public var modelHotRMS: Double, nearestHotRMS: Double     // the 0.5% warmest pixels (ADU)
        public var nearestName: String
        public var description: String {
            String(format: "%@  all px: model %.2f vs nearest %.2f ADU   hot px: model %.1f vs nearest %.1f ADU  (nearest = %@)",
                   name, modelRMS, nearestRMS, modelHotRMS, nearestHotRMS, nearestName)
        }
    }

    /// Leave-one-out: predict each master from a model fitted to the others, vs. using the nearest other master.
    public static func leaveOneOut(_ darks: [DarkInfo], thermalTerm: Bool? = nil) throws -> [Validation] {
        var out = [Validation]()
        for (j, held) in darks.enumerated() {
            var rest = darks; rest.remove(at: j)
            guard canFit(rest), let (truth, _) = try? FITS.read(held.url) else { continue }
            let model = try fit(rest, thermalTerm: thermalTerm)
            let pred = model.synthesize(exposure: held.exposure, temperature: held.temperature)
            guard let near = DarkLibrary.best(for: held.exposure, temperature: held.temperature, in: rest),
                  let (nimg, _) = try? FITS.read(near.url) else { continue }
            // Nearest master, scaled the classic way (exposure ratio × temperature doubling) around the bias.
            let k = Float(held.exposure / near.exposure * pow(2, (held.temperature - near.temperature) / 6.5))
            let bl = model.biasLevel
            // Hot pixels: largest dark current in the truth.
            let n = truth.planeSize
            let step = max(1, n / 500_000)
            var idx = [Int](); var i = 0
            while i < n { idx.append(i); i += step }
            let hot = idx.sorted { truth.data[$0] > truth.data[$1] }.prefix(max(50, idx.count / 200))
            func rms(_ s: [Int], _ f: (Int) -> Float) -> Double {
                var e = 0.0; for p in s { let d = Double(f(p) - truth.data[p]) * 65535; e += d * d }
                return sqrt(e / Double(max(1, s.count)))
            }
            let nearest: (Int) -> Float = { bl + (nimg.data[$0] - bl) * k }
            out.append(Validation(name: held.url.lastPathComponent,
                                  modelRMS: rms(idx) { pred.data[$0] }, nearestRMS: rms(idx, nearest),
                                  modelHotRMS: rms(Array(hot)) { pred.data[$0] }, nearestHotRMS: rms(Array(hot), nearest),
                                  nearestName: near.url.lastPathComponent))
        }
        return out
    }
}

extension MasterDark {
    /// Build from an in-memory (e.g. synthesized) dark.
    public convenience init(info: DarkInfo, image: Image, bias: Float) {
        let sample = Stats.sample(image)
        let (m, s) = Stats.medianSigma(sample)
        let thr = m + max(8 * s, 0.002)
        var hot = [Int32]()
        image.data.withUnsafeBufferPointer { p in for i in 0..<p.count where p[i] > thr { hot.append(Int32(i)) } }
        self.init(info: info, image: image, bias: bias, hotPixels: hot, median: m)
    }
}
