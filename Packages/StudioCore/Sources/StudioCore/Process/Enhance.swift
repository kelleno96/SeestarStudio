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
    public var method: DenoiseMethod = .classical
    public var luminance: Float = 0.5     // 0...1
    public var chrominance: Float = 0.7
    public var detailProtection: Float = 0.5
    public var aiStrength: Float = 0.8    // 0...1, blend weight of the AI (GraXpert) denoise towards fully-denoised
    public init() {}

    enum CodingKeys: String, CodingKey { case method, luminance, chrominance, detailProtection, aiStrength }
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        method = try c.decodeIfPresent(DenoiseMethod.self, forKey: .method) ?? .classical
        luminance = try c.decodeIfPresent(Float.self, forKey: .luminance) ?? 0.5
        chrominance = try c.decodeIfPresent(Float.self, forKey: .chrominance) ?? 0.7
        detailProtection = try c.decodeIfPresent(Float.self, forKey: .detailProtection) ?? 0.5
        aiStrength = try c.decodeIfPresent(Float.self, forKey: .aiStrength) ?? 0.8
    }
}

/// How the noise is taken out. The picker in the app only appears when there is more than one, so this
/// stays a list even while it holds a single member.
///
/// `.classical` is the multiscale wavelet thresholding this app has always had, named for the PixInsight
/// tool it mirrors — per-scale-level thresholding of the detail layers with detail protection.
///
/// `.ai` is GraXpert's own denoiser (a trained network), run as the upstream tiled algorithm on a CoreML
/// conversion of its 3.0.2 ONNX weights. The conversion is verified against the ONNX reference and the
/// weights are a 478 MB first-use download (see `GraXpertDenoiseModel`); until they are installed — or
/// if inference fails — `Denoise.run` falls back to `.classical` so the render never breaks.
public enum DenoiseMethod: String, Codable, CaseIterable, Sendable, Identifiable {
    case classical = "Multiscale wavelet"
    case ai = "AI (GraXpert)"
    public var id: String { rawValue }
}

public enum Denoise {
    /// Multiscale wavelet soft-thresholding, separately on luminance and chroma.
    public static func run(_ img: Image, _ o: DenoiseOptions) -> Image {
        switch o.method {
        case .classical: return multiscale(img, o)
        case .ai:
            // The verified CoreML conversion of GraXpert's denoiser. The weights are a first-use download;
            // if they are not installed yet, or inference fails, fall back to the classical method so the
            // (non-throwing) render never breaks — the tool prompts for the download.
            if let out = try? GraXpertDenoise.run(img, strength: o.aiStrength) { return out }
            return multiscale(img, o)
        }
    }

    /// PixInsight's MultiscaleNoiseReduction mental model: split the image into scale levels, threshold
    /// the noise out of each detail layer, and let `detailProtection` decide how much of the sub-threshold
    /// structure survives. Applied to the luminance and, more aggressively, to the chroma planes.
    public static func multiscale(_ img: Image, _ o: DenoiseOptions) -> Image {
        if o.luminance <= 0 && o.chrominance <= 0 { return img }
        if img.channels == 1 { return channel(img, amount: o.luminance, protect: o.detailProtection) }
        let (y, cb, cr) = YCC.split(img)
        let y2 = o.luminance > 0 ? channel(y, amount: o.luminance, protect: o.detailProtection) : y
        let cb2 = o.chrominance > 0 ? channel(cb, amount: o.chrominance * 1.6, protect: max(0, o.detailProtection - 0.5)) : cb
        let cr2 = o.chrominance > 0 ? channel(cr, amount: o.chrominance * 1.6, protect: max(0, o.detailProtection - 0.5)) : cr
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
            // Soft threshold, then blend back towards the untouched coefficient by `protect`. The old
            // code scaled sub-threshold coefficients by `protect * 0.15`, which is not a threshold at
            // all: it deleted fine structure at every setting and only *looked* like protection.
            let keep = max(0, min(1, protect))
            var layer = d
            layer.mapInPlace { v in
                let a = abs(v)
                let soft = a <= thr ? 0 : v > 0 ? v - thr : v + thr
                return keep * v + (1 - keep) * soft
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
    /// How wide the band of sky is, in σ, over which the deconvolution ramps from "leave the sky alone"
    /// to "deconvolve freely". Bigger = more of the frame is protected from noise amplification.
    public var skyGuard: Float = 0.5
    public init() {}
    enum CodingKeys: String, CodingKey { case deconvolution, iterations, psfFWHM, deconvStrength, detail, structure, skyGuard }
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        deconvolution = try c.decodeIfPresent(Bool.self, forKey: .deconvolution) ?? false
        iterations = try c.decodeIfPresent(Int.self, forKey: .iterations) ?? 15
        psfFWHM = try c.decodeIfPresent(Double.self, forKey: .psfFWHM) ?? 0
        deconvStrength = try c.decodeIfPresent(Float.self, forKey: .deconvStrength) ?? 0.7
        detail = try c.decodeIfPresent(Float.self, forKey: .detail) ?? 0
        structure = try c.decodeIfPresent(Float.self, forKey: .structure) ?? 0
        skyGuard = try c.decodeIfPresent(Float.self, forKey: .skyGuard) ?? 0.5
    }
}

/// The point-spread function of a frame: a Gaussian with its own axis ratio and position angle.
///
/// What changed and why: the old deconvolution took its PSF from `StarDetector.metrics(...).fwhm`, the
/// median over *every* detected star. On a Seestar field that median is dominated by faint, noise-limited
/// stars and comes out much narrower than the bright ones — measured on the library's own stacks, 2.26 px
/// against 3.19–5.17 px for the brightest. Richardson–Lucy given a PSF that narrow removes less blur than
/// the data can support and digs a ring instead. `estimatePSF` measures the bright stars instead.
///
/// The ellipse is honest about what was measured (the bright stars here run to a median eccentricity of
/// 0.27–0.55, and 0.79 at the 90th percentile, from low altitude and off-axis coma), but be aware that an
/// elliptical PSF could **not** be shown to beat a circle of the same mean FWHM: residual star ellipticity
/// after deconvolution came out the same either way (0.86 vs 0.88, 2.44 vs 2.42, 0.72 vs 0.71 on three
/// frames). A single frame-wide ellipse is not the right model for a field whose PSF varies across it;
/// per-star PSFs would be, and that is a larger change than this was.
public struct PSF: Sendable {
    public var sx: Float, sy: Float     // standard deviations along the principal axes
    public var angle: Double            // position angle of the major axis, radians
    public var fwhm: Double             // mean FWHM, pixels (for reporting and for the star masks)
    public var stars: Int               // how many stars the estimate came from (0 = forced/fallback)
    public init(sx: Float, sy: Float, angle: Double, fwhm: Double, stars: Int) {
        self.sx = sx; self.sy = sy; self.angle = angle; self.fwhm = fwhm; self.stars = stars
    }
    public var meanSigma: Float { (sx + sy) / 2 }
}

public enum Sharpen {
    /// The PSF the most recent `deconvolve` measured, for the inspector to report. The preview and a
    /// full-resolution export can render at the same time, so this is guarded.
    public static var lastPSF: PSF? {
        get { psfLock.withLock { storedPSF } }
        set { psfLock.withLock { storedPSF = newValue } }
    }
    private static var storedPSF: PSF?
    private static let psfLock = NSLock()

    /// Richardson–Lucy deconvolution of the luminance with the frame's measured PSF, masked to signal
    /// areas and applied to RGB by luminance ratio. Linear data only.
    ///
    /// Three changes over the previous version. The first is the one the measurements support:
    ///
    /// * **The PSF is measured from the bright stars.** See `PSF` — the old all-star median was 1.5–2.7×
    ///   too narrow on these frames, and at the app's default settings the halo 5th-percentile ratio goes
    ///   from 0.32 to 0.59 (IC 434) while stars still tighten to 61–67% of their original width.
    /// * **The sky is held out of the iteration.** Plain RL fits whatever it is pointed at, sky noise
    ///   included, and the old code only masked the *result*. The update is now weighted per pixel by how
    ///   much signal is really there (`skyGuard`). Worth being straight about this one: against the
    ///   metrics that were measured it changed nothing, because the application mask already zeroes the
    ///   sky — it is there because it is the right algorithm, not because it was shown to help.
    /// * **It stops when it has converged.** Past convergence RL only digs the ring deeper, so raising the
    ///   iteration count no longer keeps going once the relative change per iteration falls away.
    public static func deconvolve(_ img: Image, _ o: SharpenOptions) -> Image {
        let lum = img.luminance()
        let (stars, bg) = StarDetector.detect(lum, sigma: 5, maxStars: 4000)
        let psf = estimatePSF(lum, stars: stars, background: bg, forcedFWHM: o.psfFWHM)
        lastPSF = psf
        let (kernel, kr) = kernel2d(psf)
        let floorV = max(1e-6, bg.median * 0.01)
        let obs = lum.data.map { max($0, floorV) }
        let obsImg = Image(width: lum.width, height: lum.height, channels: 1, data: obs)
        // Per-pixel reliability of the data: how far above the sky, in σ, this pixel really is.
        let snrMap = GPU.shared.gaussianBlur(lum, sigma: 2)
        let noise = max(Double(bg.noise), 1e-9)
        let span = max(1, Double(o.skyGuard) * 12)
        var rel = [Float](repeating: 0, count: lum.planeSize)
        for i in 0..<rel.count {
            let s = (Double(snrMap.data[i]) - Double(bg.median)) / noise
            rel[i] = Float(min(1, max(0, (s - 1) / span)))
        }
        var est = obsImg
        for _ in 0..<max(1, o.iterations) {
            let blurred = GPU.shared.convolve2d(est, kernel: kernel, radius: kr)
            var ratio = obsImg
            for i in 0..<ratio.data.count { ratio.data[i] = obsImg.data[i] / max(blurred.data[i], floorV) }
            let corr = GPU.shared.convolve2d(ratio, kernel: kernel, radius: kr)
            var delta: Double = 0
            est.data.withUnsafeMutableBufferPointer { E in
                corr.data.withUnsafeBufferPointer { C in
                    for i in 0..<E.count {
                        // Reliability-weighted multiplicative step: 1 at full signal, no change in the sky.
                        let g = 1 + rel[i] * (C[i] - 1)
                        let next = min(Float(4), max(floorV, E[i] * g))
                        delta += abs(Double(next - E[i])) / max(Double(obs[i]), Double(floorV))
                        E[i] = next
                    }
                }
            }
            if delta / Double(est.data.count) < 2e-4 { break }
        }
        // Mask: deconvolve only where there is signal (avoids amplifying sky noise).
        let (protect, exclude) = starSupport(lum, psfSigma: Double(psf.meanSigma))
        var out = img
        let n = img.planeSize
        for i in 0..<n {
            let s = (snrMap.data[i] - bg.median) / (6 * bg.noise)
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

    /// The frame's PSF from the second moments of its brightest, unsaturated, isolated stars.
    ///
    /// Each star contributes its flux-weighted covariance (with the 1/12 px² of variance a sampled pixel
    /// spreads on its own removed), and the covariances are averaged. The eigenvalues of that average are
    /// the squared semi-axes. Falls back to a circle of the median measured FWHM when there are too few
    /// usable stars, or when the caller asked for a specific FWHM.
    public static func estimatePSF(_ lum: Image, stars: [Star], background bg: BackgroundModel, forcedFWHM: Double) -> PSF {
        let fallback = forcedFWHM > 0.5 ? forcedFWHM : max(1.0, StarDetector.metrics(stars: stars, background: bg).fwhm)
        guard forcedFWHM <= 0.5 else {
            let s = Float(fallback / 2.3548)
            return PSF(sx: s, sy: s, angle: 0, fwhm: fallback, stars: 0)
        }
        let w = lum.width, h = lum.height
        let cand = stars.filter { !$0.saturated && $0.peak > 25 * Double(bg.noise) && $0.fwhm > 1.5 &&
            $0.x > 24 && $0.y > 24 && $0.x < Double(w - 24) && $0.y < Double(h - 24) }
            .sorted { $0.flux > $1.flux }
        var used = [Star]()
        var sxx = 0.0, syy = 0.0, sxy = 0.0, n = 0
        for s in cand {
            if used.contains(where: { hypot($0.x - s.x, $0.y - s.y) < 3 * max($0.fwhm, s.fwhm) }) { continue }
            used.append(s)
            if used.count > 40 { break }
            let r = Int(ceil(2.5 * s.fwhm)), r2 = Int(ceil(3.8 * s.fwhm))
            var ring = [Float]()
            for y in max(0, Int(s.y) - r2)...min(h - 1, Int(s.y) + r2) {
                for x in max(0, Int(s.x) - r2)...min(w - 1, Int(s.x) + r2) {
                    let d = hypot(Double(x) - s.x, Double(y) - s.y)
                    if d > 2.6 * s.fwhm && d < 3.6 * s.fwhm { ring.append(lum[x, y, 0]) }
                }
            }
            guard ring.count > 50 else { continue }
            let sky = Double(Stats.clippedMedianSigma(ring, kappa: 2.5).median)
            var a = 0.0, b = 0.0, c = 0.0, t = 0.0
            for y in max(0, Int(s.y) - r)...min(h - 1, Int(s.y) + r) {
                for x in max(0, Int(s.x) - r)...min(w - 1, Int(s.x) + r) {
                    let v = Double(lum[x, y, 0]) - sky
                    guard v > 0 else { continue }
                    let dx = Double(x) - s.x, dy = Double(y) - s.y
                    a += v * dx * dx; b += v * dy * dy; c += v * dx * dy; t += v
                }
            }
            guard t > 0 else { continue }
            sxx += a / t; syy += b / t; sxy += c / t; n += 1
        }
        guard n >= 5 else {
            let s = Float(fallback / 2.3548)
            return PSF(sx: s, sy: s, angle: 0, fwhm: fallback, stars: 0)
        }
        sxx /= Double(n); syy /= Double(n); sxy /= Double(n)
        // A pixel samples its point over 1/12 px² of variance; the PSF itself is narrower than that.
        let vx = max(0.09, sxx - 1.0 / 12), vy = max(0.09, syy - 1.0 / 12)
        let mid = (vx + vy) / 2
        let spread = sqrt(max(0, ((vx - vy) / 2) * ((vx - vy) / 2) + sxy * sxy))
        var e1 = mid + spread, e2 = max(0.09, mid - spread)
        var angle = 0.5 * atan2(2 * sxy, vx - vy)
        if e1 < e2 { swap(&e1, &e2); angle += .pi / 2 }
        let sx = Float(sqrt(min(e1, 400))), sy = Float(sqrt(min(e2, 400)))
        return PSF(sx: sx, sy: sy, angle: angle, fwhm: 2.3548 * Double((sx + sy) / 2), stars: n)
    }

    /// The PSF sampled as a normalised 2-D kernel, row-major, odd side.
    public static func kernel2d(_ p: PSF, tail: Double = 3.2) -> (kernel: [Float], radius: Int) {
        let r = max(1, Int(ceil(tail * Double(max(p.sx, p.sy)))))
        let side = 2 * r + 1
        var k = [Float](repeating: 0, count: side * side)
        let cs = cos(p.angle), sn = sin(p.angle)
        let ix = 2 * Double(p.sx) * Double(p.sx), iy = 2 * Double(p.sy) * Double(p.sy)
        var sum = 0.0
        for j in -r...r { for i in -r...r {
            // Rotate the offset into the PSF's principal frame before evaluating the ellipse.
            let u = Double(i) * cs + Double(j) * sn
            let v = -Double(i) * sn + Double(j) * cs
            let g = exp(-(u * u) / ix - (v * v) / iy)
            k[(j + r) * side + (i + r)] = Float(g); sum += Double(g)
        } }
        if sum > 0 { for i in 0..<k.count { k[i] /= Float(sum) } }
        return (k, r)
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

// MARK: - HDR wavelets (multi-scale local contrast)

/// PixInsight's MultiscaleLinearTransform: the starlet decomposition split into scale levels, each detail
/// layer given its own gain, and the boosted layers added back. Where `Sharpen.detail` is a single fixed
/// two-knob sharpen, this is the whole scale stack under control — the finest levels carry stars and
/// resolution, the middle ones carry nebula structure, the coarsest carry the large tonal masses.
///
/// Runs on stretched data, like the tone map, and works on the luminance so colour is untouched: the
/// luminance delta is applied to every channel as a ratio, which keeps hues and saturations where they were.
public struct MultiscaleOptions: Codable, Hashable, Sendable {
    /// Gain per scale level, finest first. Zero (the default everywhere) leaves the image untouched.
    public var gains: [Float] = [0, 0, 0, 0, 0]
    /// How much the gain is held back around stars, 0...1. Stars are the finest scales, so an unguarded
    /// boost bloats every star in the frame.
    public var starProtection: Float = 0.6
    public init() {}

    /// Scale levels available. Five covers stars (1) through to the largest nebula masses (5).
    public static let levels = 5

    enum CodingKeys: String, CodingKey { case gains, starProtection }
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        gains = try c.decodeIfPresent([Float].self, forKey: .gains) ?? [0, 0, 0, 0, 0]
        starProtection = try c.decodeIfPresent(Float.self, forKey: .starProtection) ?? 0.6
        while gains.count < MultiscaleOptions.levels { gains.append(0) }
        if gains.count > MultiscaleOptions.levels { gains = Array(gains.prefix(MultiscaleOptions.levels)) }
    }

    public var isOff: Bool { gains.allSatisfy { $0 == 0 } }
}

public enum Multiscale {
    /// Boost the named detail layers and add them back to the luminance, scaling RGB by the ratio.
    public static func run(_ img: Image, _ o: MultiscaleOptions) -> Image {
        guard !o.isOff else { return img }
        let lum = img.luminance()
        let (det, _) = Wavelets.decompose(lum, levels: MultiscaleOptions.levels)
        // Star mask: where a star lives, the fine scales are held back so the boost sharpens the nebula
        // instead of fattening every star. Built from the same detector the star tool uses.
        var protect = [Float](repeating: 0, count: lum.planeSize)
        if o.starProtection > 0 {
            let (stars, bg) = StarDetector.detect(lum, sigma: 5, maxStars: 6000)
            let noise = max(Double(bg.noise), 1e-9)
            for st in stars {
                guard st.peak > 4 * noise else { continue }
                let sg = max(st.fwhm / 2.3548, 0.8)
                let R = max(2.0, 2.2 * sg) + 2
                let ri = Int(ceil(R))
                for y in max(0, Int(st.y) - ri)...min(lum.height - 1, Int(st.y) + ri) {
                    for x in max(0, Int(st.x) - ri)...min(lum.width - 1, Int(st.x) + ri) {
                        let d = hypot(Double(x) - st.x, Double(y) - st.y)
                        guard d < R else { continue }
                        let v = Float(1 - d / R)
                        let i = y * lum.width + x
                        protect[i] = max(protect[i], v)
                    }
                }
            }
        }
        let hold = max(0, min(1, o.starProtection))
        // A star's light spreads over the first two or three scales; past that the layer is nebula and
        // must be boosted freely.
        let guardPerLevel: [Float] = [1, 0.8, 0.4, 0, 0]
        var add = [Float](repeating: 0, count: lum.planeSize)
        for (j, d) in det.enumerated() where j < o.gains.count && o.gains[j] != 0 {
            let gw = j < guardPerLevel.count ? guardPerLevel[j] : 0
            if gw == 0 {
                for i in 0..<add.count { add[i] += d.data[i] * o.gains[j] }
            } else {
                let h = hold * gw
                for i in 0..<add.count { add[i] += d.data[i] * o.gains[j] * (1 - h * protect[i]) }
            }
        }
        var out = img
        let n = img.planeSize
        let w = lum.width
        lum.data.withUnsafeBufferPointer { L in
            add.withUnsafeBufferPointer { A in
                out.data.withUnsafeMutableBufferPointer { O in
                    parallelRows(lum.height) { y in
                        for i in (y * w)..<((y + 1) * w) {
                            let l = L[i]
                            let nl = max(0, l + A[i])
                            // Ratio, so a black sky stays black and hues survive; capped so a huge boost
                            // cannot turn the frame into white noise.
                            let k = l > 1e-5 ? min(3, nl / l) : 1
                            for c in 0..<img.channels { O[c * n + i] = min(1, max(0, img.data[c * n + i] * k)) }
                        }
                    }
                }
            }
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
    /// Split a (stretched) image into starless and stars layers using star detection + harmonic
    /// inpainting.
    ///
    /// What changed and why: the old fill replaced each star's disc with the ring *median* — a
    /// constant — and then ran a short relaxation. A constant fill flattens any nebula gradient that
    /// crosses the mask: the starless layer keeps a flat patch where structure ran under the star,
    /// and the erased structure reappears in the stars layer as a negative halo. The fill now starts
    /// from a least-squares *plane* fitted to a wide ring around the mask, so the local sky gradient
    /// survives the inpainting, and relaxes with enough Gauss–Seidel sweeps to reach the boundary on
    /// large masks (the old cap of 80 sweeps left big stars unconverged). Saturated stars also get a
    /// wider mask: a clipped core spreads light further than the moment-based size assumes, and an
    /// undersized mask there is what leaves rings around the brightest stars.
    public static func separate(_ img: Image, growth: Float = 1) -> (starless: Image, stars: Image) {
        let lum = img.luminance()
        let (stars, bg) = StarDetector.detect(lum, sigma: 5, maxStars: 6000)
        var starless = img
        var rng = SystemRandomNumberGenerator()
        // Small stars first so big ones use already-cleaned surroundings.
        let sorted = stars.sorted { $0.flux < $1.flux }
        for s in sorted {
            let r = maskRadius(s, noise: bg.noise, growth: growth)
            fillDisk(&starless, star: s, radius: r, rng: &rng)
        }
        var starsLayer = img
        for i in 0..<starsLayer.data.count { starsLayer.data[i] = max(0, img.data[i] - starless.data[i]) }
        return (starless, starsLayer)
    }

    /// The mask radius for one star: its PSF size plus enough reach for the faint outer wings the
    /// detector's peak implies, scaled by the user's mask size. Saturated stars get a generous extra
    /// margin — a clipped core spreads light the moment-based size underestimates.
    static func maskRadius(_ s: Star, noise: Float, growth: Float) -> Double {
        let snr = max(1.0, Double(s.peak) / Double(max(noise, 1e-9)))
        var r = (s.fwhm * 0.9 + 1.4 * log2(snr)) * Double(max(0.1, growth))
        if s.saturated { r = max(r * 1.6, r + 8) }
        return min(s.saturated ? 100.0 : 60.0, max(2.5, r))
    }

    /// Replace the pixels under one star's mask with the harmonic inpainting of the surrounding sky,
    /// initialised from a plane fit so gradients survive, then restore grain matched to the
    /// surrounding sky so the filled area does not look smeared.
    static func fillDisk(_ img: inout Image, star: Star, radius: Double, rng: inout some RandomNumberGenerator) {
        let w = img.width, h = img.height, n = img.planeSize
        let ri = Int(ceil(radius)) + 5
        let cx = Int(star.x.rounded()), cy = Int(star.y.rounded())
        let x0 = max(1, cx - ri), x1 = min(w - 2, cx + ri), y0 = max(1, cy - ri), y1 = min(h - 2, cy + ri)
        if x1 <= x0 || y1 <= y0 { return }
        let bw = x1 - x0 + 1, bh = y1 - y0 + 1
        var inside = [Bool](repeating: false, count: bw * bh)
        // Ring: the annulus (radius, radius + 4]. Far enough from the mask edge that a well-sized
        // mask leaves it star-free, wide enough to fit a plane across.
        var ringPts = [(Int, Int)]()
        ringPts.reserveCapacity(bw * bh / 8)
        for y in 0..<bh { for x in 0..<bw {
            let d = hypot(Double(x0 + x) - star.x, Double(y0 + y) - star.y)
            if d <= radius { inside[y * bw + x] = true }
            else if d <= radius + 4 { ringPts.append((x0 + x, y0 + y)) }
        } }
        guard ringPts.count >= 8 else { return }
        for c in 0..<img.channels {
            let base = c * n
            var ringVals = [Float](repeating: 0, count: ringPts.count)
            for k in 0..<ringPts.count { ringVals[k] = img.data[base + ringPts[k].1 * w + ringPts[k].0] }
            let rm = Stats.median(ringVals)
            // Robust plane fit through the ring: the wings of a bright star (or a neighbour's)
            // can touch the ring, and a plain least-squares plane tilts towards even a few bright
            // pixels. Fit, clip the outliers by sigma, refit.
            var keep = [Bool](repeating: true, count: ringVals.count)
            var (a0, a1, a2) = planeFit(ringPts, ringVals, keep: nil, fallback: rm)
            for _ in 0..<2 {
                var resid = [Double](repeating: 0, count: ringVals.count)
                var idx = [Int]()
                for k in 0..<ringVals.count where keep[k] {
                    let fit = Double(a0) + Double(a1) * Double(ringPts[k].0) + Double(a2) * Double(ringPts[k].1)
                    resid[k] = Double(ringVals[k]) - fit
                    idx.append(k)
                }
                guard idx.count >= 8 else { break }
                let dev = idx.map { abs(Float(resid[$0])) }
                let sigma = max(Stats.medianSigma(dev).sigma, 1e-6)
                var any = false
                for k in idx where abs(Float(resid[k])) > 2.5 * sigma { keep[k] = false; any = true }
                guard any else { break }
                (a0, a1, a2) = planeFit(ringPts, ringVals, keep: keep, fallback: rm)
            }
            // Grain level from the plane residuals of the kept ring pixels, not from the raw ring
            // values: on a steep sky gradient the raw spread is the gradient itself, and matching
            // grain to it would sprinkle visible noise over the fill. Residuals are what is left
            // after the sky model — the noise the fill has to reproduce.
            var resid2 = [Float]()
            resid2.reserveCapacity(ringVals.count)
            for k in 0..<ringVals.count where keep[k] {
                let fit = a0 + a1 * Float(ringPts[k].0) + a2 * Float(ringPts[k].1)
                resid2.append(ringVals[k] - fit)
            }
            let rs = resid2.count >= 8 ? Stats.medianSigma(resid2).sigma : 0
            for y in 0..<bh { for x in 0..<bw where inside[y * bw + x] {
                img.data[base + (y0 + y) * w + x0 + x] = a0 + a1 * Float(x0 + x) + a2 * Float(y0 + y)
            } }
            // Gauss–Seidel with the ring fixed: converges to the harmonic solution. From a plane
            // start the residual is smooth and small, so a few dozen sweeps per radius is enough;
            // the cap keeps huge masks bounded.
            let iters = min(400, max(48, Int(radius * 4)))
            for _ in 0..<iters {
                for y in y0...y1 { for x in x0...x1 where inside[(y - y0) * bw + (x - x0)] {
                    let i = base + y * w + x
                    img.data[i] = 0.25 * (img.data[i - 1] + img.data[i + 1] + img.data[i - w] + img.data[i + w])
                } }
            }
            // Restore grain so filled areas don't look smeared.
            if rs > 0 {
                for y in y0...y1 { for x in x0...x1 where inside[(y - y0) * bw + (x - x0)] {
                    let g = Float.random(in: -1...1, using: &rng) + Float.random(in: -1...1, using: &rng)
                    img.data[base + y * w + x] += g * rs * 0.5
                } }
            }
        }
    }

    /// Least-squares plane `a0 + a1·x + a2·y` through scattered samples, optionally restricted to
    /// the points where `keep` is true. Falls back to a constant (`fallback`) when the points do
    /// not span the plane (degenerate normal equations).
    static func planeFit(_ pts: [(Int, Int)], _ vals: [Float], keep: [Bool]?, fallback: Float) -> (Float, Float, Float) {
        var n = 0.0, sx = 0.0, sy = 0.0, sxx = 0.0, sxy = 0.0, syy = 0.0
        var sv = 0.0, sxv = 0.0, syv = 0.0
        for k in 0..<pts.count {
            if let keep, !keep[k] { continue }
            let x = Double(pts[k].0), y = Double(pts[k].1), v = Double(vals[k])
            n += 1; sx += x; sy += y; sxx += x * x; sxy += x * y; syy += y * y
            sv += v; sxv += x * v; syv += y * v
        }
        guard n > 0 else { return (fallback, 0, 0) }
        // Solve the 3×3 normal-equation system by Cramer's rule:
        //   [ n  sx  sy ] [a0]   [sv ]
        //   [ sx sxx sxy] [a1] = [sxv]
        //   [ sy sxy syy] [a2]   [syv]
        let det = n * (sxx * syy - sxy * sxy) - sx * (sx * syy - sy * sxy) + sy * (sx * sxy - sxx * sy)
        guard abs(det) > 1e-12 else { return (fallback, 0, 0) }
        let a0 = (sv * (sxx * syy - sxy * sxy) - sx * (sxv * syy - sxy * syv) + sy * (sxv * sxy - sxx * syv)) / det
        let a1 = (n * (sxv * syy - sxy * syv) - sv * (sx * syy - sy * sxy) + sy * (sx * syv - sxv * sy)) / det
        let a2 = (n * (sxx * syv - sxv * sxy) - sx * (sx * syv - sxv * sy) + sv * (sx * sxy - sxx * sy)) / det
        guard a0.isFinite, a1.isFinite, a2.isFinite else { return (fallback, 0, 0) }
        return (Float(a0), Float(a1), Float(a2))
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
