import Foundation

// MARK: - Wavelets

public enum Wavelets {
    /// Starlet (à trous) decomposition: returns `levels` detail layers and the residual.
    public static func decompose(_ img: Image, levels: Int) -> (details: [Image], residual: Image) {
        var cur = img
        var det = [Image]()
        for j in 0..<levels {
            let next = GPU.shared.atrous(cur, scale: j)
            var d = cur
            for i in 0..<d.data.count { d.data[i] = cur.data[i] - next.data[i] }
            det.append(d)
            cur = next
        }
        return (det, cur)
    }
}

// MARK: - Colour space helpers

enum YCC {
    static func split(_ img: Image) -> (Image, Image, Image) {
        let n = img.planeSize
        var y = [Float](repeating: 0, count: n), cb = y, cr = y
        img.data.withUnsafeBufferPointer { s in
            for i in 0..<n {
                let r = s[i], g = s[n + i], b = s[2 * n + i]
                let l = 0.2126 * r + 0.7152 * g + 0.0722 * b
                y[i] = l; cb[i] = b - l; cr[i] = r - l
            }
        }
        return (Image(width: img.width, height: img.height, channels: 1, data: y),
                Image(width: img.width, height: img.height, channels: 1, data: cb),
                Image(width: img.width, height: img.height, channels: 1, data: cr))
    }
    static func merge(_ y: Image, _ cb: Image, _ cr: Image) -> Image {
        let n = y.planeSize
        var out = [Float](repeating: 0, count: n * 3)
        for i in 0..<n {
            let l = y.data[i], b = cb.data[i] + l, r = cr.data[i] + l
            let g = (l - 0.2126 * r - 0.0722 * b) / 0.7152
            out[i] = r; out[n + i] = g; out[2 * n + i] = b
        }
        return Image(width: y.width, height: y.height, channels: 3, data: out)
    }
}

// MARK: - Noise reduction

public struct DenoiseOptions: Codable, Hashable, Sendable {
    public var luminance: Float = 0.5     // 0...1
    public var chrominance: Float = 0.7
    public var detailProtection: Float = 0.5
    public init() {}
}

public enum Denoise {
    /// Multiscale wavelet soft-thresholding, separately on luminance and chroma.
    public static func run(_ img: Image, _ o: DenoiseOptions) -> Image {
        if o.luminance <= 0 && o.chrominance <= 0 { return img }
        if img.channels == 1 { return channel(img, amount: o.luminance, protect: o.detailProtection) }
        let (y, cb, cr) = YCC.split(img)
        let y2 = o.luminance > 0 ? channel(y, amount: o.luminance, protect: o.detailProtection) : y
        let cb2 = o.chrominance > 0 ? channel(cb, amount: o.chrominance * 1.6, protect: 0) : cb
        let cr2 = o.chrominance > 0 ? channel(cr, amount: o.chrominance * 1.6, protect: 0) : cr
        return YCC.merge(y2, cb2, cr2)
    }

    static func channel(_ img: Image, amount: Float, protect: Float) -> Image {
        let levels = 5
        let (det, res) = Wavelets.decompose(img, levels: levels)
        // Noise of the finest layer from MAD; for white noise, starlet layer sigmas scale by these factors.
        let factors: [Float] = [0.889, 0.200, 0.086, 0.041, 0.020]
        let sigma0 = Stats.medianSigma(Stats.sample(det[0], maxSamples: 200_000)).sigma / factors[0]
        var out = res
        for (j, d) in det.enumerated() {
            let s = sigma0 * factors[j]
            let k = amount * 3.0 * (j == 0 ? 1.0 : (j == 1 ? 0.8 : 0.55))
            let thr = s * k
            var layer = d
            layer.mapInPlace { v in
                let a = abs(v)
                if a <= thr { return v * protect * 0.15 }
                return v > 0 ? v - thr * (1 - protect * 0.5) : v + thr * (1 - protect * 0.5)
            }
            for i in 0..<out.data.count { out.data[i] += layer.data[i] }
        }
        return out
    }
}

// MARK: - Sharpening (wavelet detail) and deconvolution

public struct SharpenOptions: Codable, Hashable, Sendable {
    public var deconvolution = false
    public var iterations = 15
    public var psfFWHM: Double = 0          // 0 = measure from stars
    public var deconvStrength: Float = 0.7
    public var detail: Float = 0            // wavelet small-scale boost (nonlinear stage)
    public var structure: Float = 0         // medium-scale boost
    public init() {}
    enum CodingKeys: String, CodingKey { case deconvolution, iterations, psfFWHM, deconvStrength, detail, structure }
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        deconvolution = try c.decodeIfPresent(Bool.self, forKey: .deconvolution) ?? false
        iterations = try c.decodeIfPresent(Int.self, forKey: .iterations) ?? 15
        psfFWHM = try c.decodeIfPresent(Double.self, forKey: .psfFWHM) ?? 0
        deconvStrength = try c.decodeIfPresent(Float.self, forKey: .deconvStrength) ?? 0.7
        detail = try c.decodeIfPresent(Float.self, forKey: .detail) ?? 0
        structure = try c.decodeIfPresent(Float.self, forKey: .structure) ?? 0
    }
}

public enum Sharpen {
    /// Richardson–Lucy deconvolution of the luminance with a Gaussian PSF, masked to signal areas,
    /// applied to RGB by luminance ratio. Linear data only.
    public static func deconvolve(_ img: Image, _ o: SharpenOptions) -> Image {
        let lum = img.luminance()
        var fwhm = o.psfFWHM
        let (stars, bg) = StarDetector.detect(lum, sigma: 8, maxStars: 300)
        if fwhm <= 0 { fwhm = StarDetector.metrics(stars: stars, background: bg).fwhm }
        if fwhm <= 0.5 { fwhm = 3 }
        let sigma = Float(fwhm / 2.3548)
        let floorV = max(1e-6, bg.median * 0.01)
        let obs = lum.data.map { max($0, floorV) }
        var est = Image(width: lum.width, height: lum.height, channels: 1, data: obs)
        let obsImg = Image(width: lum.width, height: lum.height, channels: 1, data: obs)
        for _ in 0..<max(1, o.iterations) {
            let blurred = GPU.shared.gaussianBlur(est, sigma: sigma)
            var ratio = obsImg
            for i in 0..<ratio.data.count { ratio.data[i] = obsImg.data[i] / max(blurred.data[i], floorV) }
            let corr = GPU.shared.gaussianBlur(ratio, sigma: sigma)
            for i in 0..<est.data.count { est.data[i] = min(est.data[i] * corr.data[i], 4) }
        }
        // Mask: deconvolve only where there is signal (avoids amplifying sky noise).
        let snr = GPU.shared.gaussianBlur(lum, sigma: 2)
        let (protect, exclude) = starSupport(lum, psfSigma: Double(sigma))
        var out = img
        let n = img.planeSize
        for i in 0..<n {
            let s = (snr.data[i] - bg.median) / (6 * bg.noise)
            let m = min(1, max(0, s - 0.5)) * o.deconvStrength * (1 - exclude[i])
            let l = max(lum.data[i], floorV)
            var k = 1 + m * (est.data[i] / l - 1)
            // Deringing: around a star RL pulls the halo into the core and overshoots, digging a dark
            // moat (and, since the gain is shared by R, G and B, exposing the chromatic halo as a coloured
            // ring). There the gain may only brighten: the core tightens, the halo is never dug out.
            if k < 1 { k = 1 - (1 - k) * (1 - protect[i]) }
            for c in 0..<img.channels { out.data[c * n + i] *= max(0, k) }
        }
        return out
    }

    /// Where RL rings: a disc around every star out to where its profile sinks into the noise, with a
    /// feathered edge. `protect` (all stars) forbids darkening; `exclude` (saturated stars, whose clipped
    /// cores RL can't model) turns deconvolution off.
    static func starSupport(_ lum: Image, psfSigma: Double) -> (protect: [Float], exclude: [Float]) {
        let w = lum.width, h = lum.height
        var protect = [Float](repeating: 0, count: w * h), exclude = protect
        let (stars, bg) = StarDetector.detect(lum, sigma: 5, maxStars: 5000)
        let noise = Double(max(bg.noise, 1e-7))
        let feather = max(2, 1.2 * psfSigma)
        for st in stars {
            // Peak from the flux (a saturated star's measured peak is clipped), then the radius at which a
            // Gaussian of that peak falls to 2σ of sky noise; RL's moat sits just inside it.
            // Off-axis stars can be wider than the median PSF, so each star is sized by its own width.
            let sg = max(psfSigma, st.saturated ? psfSigma : st.fwhm / 2.3548)
            let peak = max(st.peak, st.flux / (2 * .pi * sg * sg))
            guard peak > 4 * noise else { continue }
            var r = sg * sqrt(2 * log(peak / (2 * noise)))
            if st.saturated { r = max(r * 2, 2.5 * st.fwhm) }   // flux of a clipped star is underestimated
            r = max(r, 1.5 * sg)
            let R = r + feather, x0 = Int(st.x), y0 = Int(st.y), ri = Int(ceil(R))
            for y in max(0, y0 - ri)...min(h - 1, y0 + ri) {
                for x in max(0, x0 - ri)...min(w - 1, x0 + ri) {
                    let d = ((Double(x) - st.x) * (Double(x) - st.x) + (Double(y) - st.y) * (Double(y) - st.y)).squareRoot()
                    guard d < R else { continue }
                    let v = Float(d <= r ? 1 : 0.5 + 0.5 * cos(.pi * (d - r) / feather))
                    let i = y * w + x
                    protect[i] = max(protect[i], v)
                    if st.saturated { exclude[i] = max(exclude[i], v) }
                }
            }
        }
        return (protect, exclude)
    }

    /// Boost small/medium wavelet layers of the luminance (nonlinear stage).
    public static func detail(_ img: Image, _ o: SharpenOptions) -> Image {
        if o.detail == 0 && o.structure == 0 { return img }
        return waveletBoost(img, o)
    }

    static func waveletBoost(_ img: Image, _ o: SharpenOptions) -> Image {
        let lum = img.luminance()
        let (det, _) = Wavelets.decompose(lum, levels: 4)
        let gains: [Float] = [o.detail * 0.8, o.detail * 1.2, o.structure * 1.2, o.structure * 0.8]
        var add = [Float](repeating: 0, count: lum.planeSize)
        for (j, d) in det.enumerated() where gains[j] != 0 {
            for i in 0..<add.count { add[i] += d.data[i] * gains[j] }
        }
        var out = img
        let n = img.planeSize
        for i in 0..<n {
            let l = lum.data[i]
            let nl = max(0, l + add[i])
            let k = l > 1e-5 ? nl / l : 1
            for c in 0..<img.channels { out.data[c * n + i] = min(1, out.data[c * n + i] * min(k, 3)) }
        }
        return out
    }
}

// MARK: - Local tone mapping

/// Local tone mapping: compresses brightness by a gain derived from the *neighbourhood* brightness, so a
/// large bright mass (a galaxy core, a dense nebula) is pulled down while point sources and small detail —
/// whose surroundings are much darker — are left alone. The gain is applied to every channel, so local colour
/// contrast is preserved, and nothing is amplified, so no halos form. Runs on stretched data.
public struct ToneMapOptions: Codable, Hashable, Sendable {
    public var amount: Float = 0.35            // 0 = off
    public var scale: Float = 0.2              // neighbourhood radius as a fraction of the short edge (0.02...0.6)
    public var knee: Float = -1.0              // -1 = automatic: just above the sky, 18% of the way to the highlights
    public var softness: Float = 1.0           // ramp shape above the knee (>1 gentler, <1 harder)
    public init() {}
}

public enum ToneMap {
    public static func run(_ img: Image, _ o: ToneMapOptions) -> (image: Image, report: String) {
        guard o.amount > 0 else { return (img, "off") }
        let lum = img.luminance()
        let w = lum.width, h = lum.height, n = lum.planeSize
        // Integral image gives the window mean in O(1) per pixel.
        var ii = [Double](repeating: 0, count: (h + 1) * (w + 1))
        for y in 0..<h {
            var acc = 0.0
            let d = (y + 1) * (w + 1), s = y * (w + 1)
            for x in 0..<w { acc += Double(lum.data[y * w + x]); ii[d + x + 1] = acc + ii[s + x + 1] }
        }
        let r = max(1, Int(round(o.scale * Float(min(w, h)))))
        var base = [Float](repeating: 0, count: n)
        base.withUnsafeMutableBufferPointer { B in
            lum.data.withUnsafeBufferPointer { S in
                parallelRows(h) { y in
                    let y0 = max(0, y - r), y1 = min(h - 1, y + r)
                    for x in 0..<w {
                        let x0 = max(0, x - r), x1 = min(w - 1, x + r)
                        let sum = ii[(y1 + 1) * (w + 1) + (x1 + 1)] - ii[y0 * (w + 1) + (x1 + 1)]
                            - ii[(y1 + 1) * (w + 1) + x0] + ii[y0 * (w + 1) + x0]
                        B[y * w + x] = Float(sum / Double((y1 - y0 + 1) * (x1 - x0 + 1)))
                    }
                }
            }
        }
        let sample = Stats.sample(lum)
        // Reference levels: a low percentile as the sky (so a large bright mass cannot become the
        // "background") and a high one as the white reference.
        let sky = Stats.percentile(sample, 0.15)
        let hi = max(sky + 1e-4, Stats.percentile(sample, 0.985))
        let knee = o.knee >= 0 ? min(o.knee, hi - 1e-4) : sky + 0.18 * (hi - sky)
        let span = max(1e-4, hi - knee)
        var out = img
        let chans = img.channels
        var touchedTotal = 0, strongest: Float = 1
        let lock = NSLock()
        out.data.withUnsafeMutableBufferPointer { O in
            base.withUnsafeBufferPointer { B in
                parallelRows(h) { y in
                    var touched = 0, minGain: Float = 1
                    for i in (y * w)..<((y + 1) * w) {
                        let b = B[i]
                        if b <= knee { continue }
                        let t = min(1, max(0, (b - knee) / span))
                        let m = pow(t, o.softness)
                        let g = max(0.05, 1 - o.amount * m)
                        for c in 0..<chans { O[c * n + i] *= g }
                        touched += 1; minGain = min(minGain, g)
                    }
                    lock.lock(); touchedTotal += touched; strongest = min(strongest, minGain); lock.unlock()
                }
            }
        }
        if touchedTotal == 0 { return (img, "nothing above the knee") }
        return (out, String(format: "knee %.2f · window %d px · %d%% reduced (strongest gain %.2f)",
                            knee, r, 100 * touchedTotal / n, strongest))
    }
}

// MARK: - Star removal / reduction

public struct StarOptions: Codable, Hashable, Sendable {
    public var removeStars = false
    public var starIntensity: Float = 1      // 0 = starless
    public var reduction: Float = 0          // 0...1 shrink stars
    public var maskGrowth: Float = 1.0
    public init() {}
}

public enum StarTools {
    /// Split a (stretched) image into starless and stars layers using star detection + harmonic inpainting.
    public static func separate(_ img: Image, growth: Float = 1) -> (starless: Image, stars: Image) {
        let lum = img.luminance()
        let (stars, bg) = StarDetector.detect(lum, sigma: 5, maxStars: 6000)
        var starless = img
        let w = img.width, h = img.height, n = img.planeSize
        var rng = SystemRandomNumberGenerator()
        // Small stars first so big ones use already-cleaned surroundings.
        let sorted = stars.sorted { $0.flux < $1.flux }
        for s in sorted {
            let snr = max(1, Double(s.peak) / Double(bg.noise))
            let r = min(60, max(2.5, (s.fwhm * 0.9 + 1.4 * log2(snr)) * Double(growth)))
            let ri = Int(ceil(r)) + 2
            let cx = Int(s.x.rounded()), cy = Int(s.y.rounded())
            let x0 = max(1, cx - ri), x1 = min(w - 2, cx + ri), y0 = max(1, cy - ri), y1 = min(h - 2, cy + ri)
            if x1 <= x0 || y1 <= y0 { continue }
            let bw = x1 - x0 + 1, bh = y1 - y0 + 1
            var inside = [Bool](repeating: false, count: bw * bh)
            var ring = [[Float]](repeating: [], count: img.channels)
            for y in y0...y1 { for x in x0...x1 {
                let d = hypot(Double(x) - s.x, Double(y) - s.y)
                if d <= r { inside[(y - y0) * bw + (x - x0)] = true }
                else if d <= r + 2 { for c in 0..<img.channels { ring[c].append(starless.data[c * n + y * w + x]) } }
            } }
            guard ring[0].count >= 6 else { continue }
            for c in 0..<img.channels {
                let (rm, rs) = Stats.medianSigma(ring[c])
                // Initialise with the ring median, then relax (Laplace) with the border fixed.
                for y in y0...y1 { for x in x0...x1 where inside[(y - y0) * bw + (x - x0)] { starless.data[c * n + y * w + x] = rm } }
                let iters = min(80, Int(r * 3))
                for _ in 0..<iters {
                    for y in y0...y1 { for x in x0...x1 where inside[(y - y0) * bw + (x - x0)] {
                        let i = c * n + y * w + x
                        starless.data[i] = 0.25 * (starless.data[i - 1] + starless.data[i + 1] + starless.data[i - w] + starless.data[i + w])
                    } }
                }
                // Restore grain so filled areas don't look smeared.
                if rs > 0 {
                    for y in y0...y1 { for x in x0...x1 where inside[(y - y0) * bw + (x - x0)] {
                        let g = Float.random(in: -1...1, using: &rng) + Float.random(in: -1...1, using: &rng)
                        starless.data[c * n + y * w + x] += g * rs * 0.5
                    } }
                }
            }
        }
        var starsLayer = img
        for i in 0..<starsLayer.data.count { starsLayer.data[i] = max(0, img.data[i] - starless.data[i]) }
        return (starless, starsLayer)
    }

    /// Min-filter (erosion) used for star reduction.
    static func erode(_ img: Image) -> Image {
        var out = img
        let w = img.width, h = img.height
        for c in 0..<img.channels {
            let b = c * img.planeSize
            img.data.withUnsafeBufferPointer { s in
                out.data.withUnsafeMutableBufferPointer { o in
                    parallelRows(h - 2) { yy in
                        let y = yy + 1
                        for x in 1..<(w - 1) {
                            let i = b + y * w + x
                            o[i] = min(s[i], s[i - 1], s[i + 1], s[i - w], s[i + w])
                        }
                    }
                }
            }
        }
        return out
    }

    public static func recombine(starless: Image, stars: Image, intensity: Float, reduction: Float) -> Image {
        var st = stars
        if reduction > 0 {
            let er = erode(GPU.shared.gaussianBlur(stars, sigma: 0.6))
            for i in 0..<st.data.count { st.data[i] = st.data[i] * (1 - reduction) + er.data[i] * reduction * 0.9 }
        }
        var out = starless
        for i in 0..<out.data.count {
            // Screen blend: avoids clipping when adding stars back.
            let a = starless.data[i], b = st.data[i] * intensity
            out.data[i] = 1 - (1 - min(1, max(0, a))) * (1 - min(1, max(0, b)))
        }
        return out
    }
}

// MARK: - Tone: curves, saturation, levels

public struct CurvePoint: Codable, Hashable, Sendable { public var x: Float; public var y: Float
    public init(_ x: Float, _ y: Float) { self.x = x; self.y = y } }

public struct ToneOptions: Codable, Hashable, Sendable {
    public var blackPoint: Float = 0
    public var whitePoint: Float = 1
    public var contrast: Float = 0          // -1...1 (S-curve)
    public var curve: [CurvePoint] = [CurvePoint(0, 0), CurvePoint(1, 1)]
    public var saturation: Float = 1.2
    public var vibrance: Float = 0
    public var hueShift: Float = 0
    public var backgroundDarken: Float = 0
    public init() {}
}

public enum Tone {
    /// Monotone cubic (Fritsch–Carlson) interpolation through control points → 1024-entry LUT.
    public static func lut(_ pts: [CurvePoint]) -> [Float] {
        let p = pts.sorted { $0.x < $1.x }
        guard p.count >= 2 else { return (0..<1024).map { Float($0) / 1023 } }
        let n = p.count
        var d = [Float](repeating: 0, count: n - 1), m = [Float](repeating: 0, count: n)
        for i in 0..<(n - 1) { d[i] = (p[i + 1].y - p[i].y) / max(1e-6, p[i + 1].x - p[i].x) }
        m[0] = d[0]; m[n - 1] = d[n - 2]
        for i in 1..<(n - 1) { m[i] = d[i - 1] * d[i] <= 0 ? 0 : (d[i - 1] + d[i]) / 2 }
        for i in 0..<(n - 1) where d[i] != 0 {
            let a = m[i] / d[i], b = m[i + 1] / d[i], s = a * a + b * b
            if s > 9 { let t = 3 / sqrt(s); m[i] = t * a * d[i]; m[i + 1] = t * b * d[i] }
        }
        return (0..<1024).map { k in
            let x = Float(k) / 1023
            var i = 0
            while i < n - 2 && x > p[i + 1].x { i += 1 }
            if x <= p[0].x { return p[0].y }
            if x >= p[n - 1].x { return p[n - 1].y }
            let h = p[i + 1].x - p[i].x, t = (x - p[i].x) / h
            let t2 = t * t, t3 = t2 * t
            return (2 * t3 - 3 * t2 + 1) * p[i].y + (t3 - 2 * t2 + t) * h * m[i] + (-2 * t3 + 3 * t2) * p[i + 1].y + (t3 - t2) * h * m[i + 1]
        }
    }

    public static func apply(_ img: Image, _ o: ToneOptions) -> Image {
        let table = lut(o.curve)
        let bp = o.blackPoint, span = max(1e-4, o.whitePoint - o.blackPoint)
        let c = o.contrast
        var out = img
        let n = img.planeSize
        let chans = img.channels
        img.data.withUnsafeBufferPointer { s in
            out.data.withUnsafeMutableBufferPointer { O in
                parallelRows(img.height) { y in
                    @inline(__always) func tone(_ x: Float) -> Float {
                        var v = min(1, max(0, (x - bp) / span))
                        if c != 0 { v = v < 0.5 ? 0.5 * pow(2 * v, 1 + c) : 1 - 0.5 * pow(2 * (1 - v), 1 + c) }
                        return table[min(1023, max(0, Int(v * 1023)))]
                    }
                    @inline(__always) func finish(_ x: Float) -> Float {
                        var v = x
                        if o.backgroundDarken > 0 { v = v * (1 - o.backgroundDarken * max(0, 1 - v * 4) * 0.5) }
                        return min(1, max(0, v))
                    }
                    for i in (y * img.width)..<((y + 1) * img.width) {
                        if chans == 3 {
                            var r = tone(s[i]), g = tone(s[n + i]), b = tone(s[2 * n + i])
                            let l = 0.2126 * r + 0.7152 * g + 0.0722 * b
                            let mx = max(r, g, b), mn = min(r, g, b)
                            let sat = mx > 0 ? (mx - mn) / mx : 0
                            let f = o.saturation + o.vibrance * (1 - sat)
                            r = l + (r - l) * f; g = l + (g - l) * f; b = l + (b - l) * f
                            // Keep the boost in gamut: near the top a boosted channel would clip (and the
                            // hue with it), so shrink the chroma just enough, keeping luminance and hue.
                            let top = max(r, g, b)
                            if top > 1 && l < 1 {
                                let k = (1 - l) / (top - l)
                                r = l + (r - l) * k; g = l + (g - l) * k; b = l + (b - l) * k
                            }
                            if o.hueShift != 0 { let q = hueRotate([r, g, b], o.hueShift); r = q[0]; g = q[1]; b = q[2] }
                            O[i] = finish(r); O[n + i] = finish(g); O[2 * n + i] = finish(b)
                        } else {
                            O[i] = finish(tone(s[i]))
                        }
                    }
                }
            }
        }
        return out
    }

    static func hueRotate(_ c: [Float], _ deg: Float) -> [Float] {
        let a = deg * .pi / 180, cs = cos(a), sn = sin(a)
        let k: Float = 1 / 3, sq = Float(sqrt(1.0 / 3.0))
        let m00 = cs + (1 - cs) * k, m01 = k * (1 - cs) - sq * sn, m02 = k * (1 - cs) + sq * sn
        let m10 = k * (1 - cs) + sq * sn, m11 = cs + k * (1 - cs), m12 = k * (1 - cs) - sq * sn
        let m20 = k * (1 - cs) - sq * sn, m21 = k * (1 - cs) + sq * sn, m22 = cs + k * (1 - cs)
        return [m00 * c[0] + m01 * c[1] + m02 * c[2], m10 * c[0] + m11 * c[1] + m12 * c[2], m20 * c[0] + m21 * c[1] + m22 * c[2]]
    }

    /// 256-bin histograms per channel (0...1).
    public static func histogram(_ img: Image, bins: Int = 256) -> [[Int]] {
        var h = [[Int]](repeating: [Int](repeating: 0, count: bins), count: img.channels)
        let step = max(1, img.planeSize / 400_000)
        for c in 0..<img.channels {
            var i = 0
            while i < img.planeSize {
                let v = img.data[c * img.planeSize + i]
                if v.isFinite { h[c][min(bins - 1, max(0, Int(v * Float(bins - 1))))] += 1 }
                i += step
            }
        }
        return h
    }
}
