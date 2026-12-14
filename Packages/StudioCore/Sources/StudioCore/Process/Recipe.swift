import Foundation

public enum StretchMode: String, Codable, CaseIterable, Sendable, Identifiable {
    case auto = "Auto (screen stretch)"
    case ghs = "Generalized hyperbolic"
    case arcsinh = "Arcsinh (colour-preserving)"
    public var id: String { rawValue }
}

public struct StretchOptions: Codable, Hashable, Sendable {
    public var mode: StretchMode = .auto
    public var targetBackground: Float = 0.15
    // Unlinked stretch normalises each channel to its own background median, which erases the colour
    // calibration, so colour images default to linked.
    public var linked = true
    // GHS
    public var ghsD: Float = 3.5
    public var ghsB: Float = 6
    public var ghsSP: Float = -1          // -1 = automatic (background level)
    public var ghsLP: Float = 0
    public var ghsHP: Float = 1
    // arcsinh
    public var asinhFactor: Float = 80
    public var asinhBlack: Float = -1     // -1 = automatic
    public init() {}
}

/// A non-destructive edit: everything applied on top of the linear master, in a fixed, sensible order.
public struct EditRecipe: Codable, Hashable, Sendable {
    public var rotation = 0               // quarter turns, clockwise on screen: 0/90/180/270
    public var flipHorizontal = false
    /// Free rotation, degrees clockwise (before the mirror and quarter turns), applied first; −180…180.
    public var angle: Double = 0
    /// In the coordinates of the master after `angle` (data order, rows top-down), before mirror/quarter turns.
    public var crop: PixelRect? = nil

    public var backgroundEnabled = true
    public var background = BackgroundOptions()

    public var colorEnabled = true
    public var colorMode: ColorCalibrationMode = .photometric

    public var deconvEnabled = false
    public var sharpen = SharpenOptions()

    public var stretch = StretchOptions()

    public var starsEnabled = false
    public var stars = StarOptions()

    public var denoiseEnabled = true
    public var denoise = DenoiseOptions()

    /// Multi-scale local contrast (PixInsight's MultiscaleLinearTransform), after the tone map.
    public var multiscale = MultiscaleOptions()

    public var toneMap = ToneMapOptions()

    public var tone = ToneOptions()

    public init() {}

    /// Every field is optional on the wire, so a recipe saved by an older build still opens — a missing
    /// key means "whatever this build considers the default", never "the whole edit is lost".
    enum CodingKeys: String, CodingKey {
        case rotation, flipHorizontal, angle, crop, backgroundEnabled, background, colorEnabled, colorMode
        case deconvEnabled, sharpen, stretch, starsEnabled, stars, denoiseEnabled, denoise
        case multiscale, toneMap, tone
    }
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        rotation = try c.decodeIfPresent(Int.self, forKey: .rotation) ?? 0
        flipHorizontal = try c.decodeIfPresent(Bool.self, forKey: .flipHorizontal) ?? false
        angle = try c.decodeIfPresent(Double.self, forKey: .angle) ?? 0
        crop = try c.decodeIfPresent(PixelRect.self, forKey: .crop)
        backgroundEnabled = try c.decodeIfPresent(Bool.self, forKey: .backgroundEnabled) ?? true
        background = try c.decodeIfPresent(BackgroundOptions.self, forKey: .background) ?? BackgroundOptions()
        colorEnabled = try c.decodeIfPresent(Bool.self, forKey: .colorEnabled) ?? true
        colorMode = try c.decodeIfPresent(ColorCalibrationMode.self, forKey: .colorMode) ?? .photometric
        deconvEnabled = try c.decodeIfPresent(Bool.self, forKey: .deconvEnabled) ?? false
        sharpen = try c.decodeIfPresent(SharpenOptions.self, forKey: .sharpen) ?? SharpenOptions()
        stretch = try c.decodeIfPresent(StretchOptions.self, forKey: .stretch) ?? StretchOptions()
        starsEnabled = try c.decodeIfPresent(Bool.self, forKey: .starsEnabled) ?? false
        stars = try c.decodeIfPresent(StarOptions.self, forKey: .stars) ?? StarOptions()
        denoiseEnabled = try c.decodeIfPresent(Bool.self, forKey: .denoiseEnabled) ?? true
        denoise = try c.decodeIfPresent(DenoiseOptions.self, forKey: .denoise) ?? DenoiseOptions()
        multiscale = try c.decodeIfPresent(MultiscaleOptions.self, forKey: .multiscale) ?? MultiscaleOptions()
        toneMap = try c.decodeIfPresent(ToneMapOptions.self, forKey: .toneMap) ?? ToneMapOptions()
        tone = try c.decodeIfPresent(ToneOptions.self, forKey: .tone) ?? ToneOptions()
    }

    enum Stage: Int, CaseIterable { case geometry, background, color, deconv, stretch, stars, denoise, tonemap, multiscale, detail, tone }

    /// Hash of the recipe up to and including a stage (for caching).
    func key(through s: Stage) -> Int {
        var h = Hasher()
        h.combine(rotation); h.combine(flipHorizontal); h.combine(angle); h.combine(crop)
        if s.rawValue >= Stage.background.rawValue { h.combine(backgroundEnabled); if backgroundEnabled { h.combine(background) } }
        if s.rawValue >= Stage.color.rawValue { h.combine(colorEnabled); if colorEnabled { h.combine(colorMode) } }
        if s.rawValue >= Stage.deconv.rawValue { h.combine(deconvEnabled); if deconvEnabled { h.combine(sharpen.iterations); h.combine(sharpen.psfFWHM); h.combine(sharpen.deconvStrength); h.combine(sharpen.skyGuard) } }
        if s.rawValue >= Stage.stretch.rawValue { h.combine(stretch) }
        if s.rawValue >= Stage.stars.rawValue { h.combine(starsEnabled); if starsEnabled { h.combine(stars) } }
        if s.rawValue >= Stage.denoise.rawValue { h.combine(denoiseEnabled); if denoiseEnabled { h.combine(denoise) } }
        if s.rawValue >= Stage.tonemap.rawValue { h.combine(toneMap) }
        if s.rawValue >= Stage.multiscale.rawValue { h.combine(multiscale) }
        if s.rawValue >= Stage.detail.rawValue { h.combine(sharpen.detail); h.combine(sharpen.structure) }
        if s.rawValue >= Stage.tone.rawValue { h.combine(tone) }
        return h.finalize()
    }
}

public struct ProcessInfoReport: Sendable {
    public var colorMethod: String?
    public var colorFactors: [Float]?
    public var backgroundSamples: [BackgroundSample] = []
    public var backgroundDegree: Int = 0
    public var stretchParams: String?
    public var toneMapParams: String?
    public var deconvParams: String?
    public init() {}
}

/// Applies an EditRecipe to a linear master with per-stage caching, so moving a late slider is instant.
public final class StudioPipeline: @unchecked Sendable {
    public let source: Image                 // linear master (possibly a preview proxy)
    public let header: FITSHeader
    public let solution: PlateSolution?
    private var cache: [EditRecipe.Stage: (Int, Image)] = [:]
    private var starLayers: (Int, Image, Image)? = nil
    public private(set) var report = ProcessInfoReport()
    private let lock = NSLock()
    /// Ratio between this pipeline's pixels and the master's (proxy scale).
    public let scale: Double

    public init(source: Image, header: FITSHeader, solution: PlateSolution?, scale: Double = 1) {
        self.source = source; self.header = header; self.solution = solution; self.scale = scale
    }

    /// Geometry applied to the image (crop happens in master coordinates, scaled for proxies).
    func geometry(_ img: Image, _ r: EditRecipe) -> Image {
        var out = img
        if r.angle != 0 { out = Straighten.rotate(out, degrees: r.angle) }
        if let c = r.crop {
            out = out.cropped(PixelRect(x: Int(Double(c.x) * scale), y: Int(Double(c.y) * scale),
                                        width: Int(Double(c.width) * scale), height: Int(Double(c.height) * scale)))
        }
        return out
    }

    public func render(_ r: EditRecipe, cancel: CancelToken? = nil) -> Image {
        lock.lock(); defer { lock.unlock() }
        func cached(_ s: EditRecipe.Stage, _ make: () -> Image) -> Image {
            let k = r.key(through: s)
            if let c = cache[s], c.0 == k { return c.1 }
            let v = make()
            cache[s] = (k, v)
            return v
        }
        let g = cached(.geometry) { geometry(source, r) }
        let bg = cached(.background) {
            guard r.backgroundEnabled else { return g }
            let res = BackgroundExtraction.run(g, options: r.background)
            report.backgroundSamples = res.samples
            report.backgroundDegree = res.degree
            return res.corrected
        }
        let col = cached(.color) {
            guard r.colorEnabled, bg.channels == 3 else { return bg }
            // The plate solution refers to the uncropped master; shift star positions for crops/proxies.
            var sol = solution
            if let s = solution {
                let cx = Double(r.crop?.x ?? 0), cy = Double(r.crop?.y ?? 0)
                var adj = s
                adj.pairs = s.pairs.map { p in
                    var st = p.star
                    let f = Straighten.forward(st.x, st.y, width: Int(Double(source.width) / scale),
                                               height: Int(Double(source.height) / scale), degrees: r.angle)
                    st.x = (f.x - cx) * scale; st.y = (f.y - cy) * scale; st.fwhm *= scale
                    return (st, p.catalog)
                }.filter { $0.star.x > 5 && $0.star.y > 5 && $0.star.x < Double(bg.width - 5) && $0.star.y < Double(bg.height - 5) }
                sol = adj
            }
            let res = ColorCalibration.calibrate(bg, mode: r.colorMode, solution: sol)
            report.colorMethod = res.method; report.colorFactors = res.factors
            return res.image
        }
        let dc = cached(.deconv) {
            guard r.deconvEnabled else { return col }
            var o = r.sharpen
            if o.psfFWHM > 0 { o.psfFWHM *= scale }
            let out = Sharpen.deconvolve(col, o)
            if let p = Sharpen.lastPSF {
                report.deconvParams = String(format: "PSF %.2f × %.2f px · %.0f° from %d stars",
                                             Double(p.sx) * 2.3548, Double(p.sy) * 2.3548, p.angle * 180 / .pi, p.stars)
            }
            return out
        }
        let st = cached(.stretch) { applyStretch(dc, r.stretch) }
        let stars = cached(.stars) {
            guard r.starsEnabled else { return st }
            let key = r.key(through: .stretch) ^ Int(r.stars.maskGrowth * 1000)
            let layers: (Image, Image)
            if let s = starLayers, s.0 == key { layers = (s.1, s.2) }
            else { let sep = StarTools.separate(st, growth: r.stars.maskGrowth); starLayers = (key, sep.starless, sep.stars); layers = sep }
            let intensity = r.stars.removeStars ? 0 : r.stars.starIntensity
            return StarTools.recombine(starless: layers.0, stars: layers.1, intensity: intensity, reduction: r.stars.reduction)
        }
        let dn = cached(.denoise) { r.denoiseEnabled ? Denoise.run(stars, r.denoise) : stars }
        let tm = cached(.tonemap) {
            let (img, rep) = ToneMap.run(dn, r.toneMap)
            report.toneMapParams = rep
            return img
        }
        let ms = cached(.multiscale) { Multiscale.run(tm, r.multiscale) }
        let dt = cached(.detail) { Sharpen.detail(ms, r.sharpen) }
        let tn = cached(.tone) { Tone.apply(dt, r.tone) }
        return orient(tn, r)
    }

    /// The source with only the recipe's geometry (crop, flip, rotation) applied — the compare
    /// "before" layer, so it stays aligned with the edited render.
    public func geometryRender(_ r: EditRecipe) -> Image {
        lock.lock(); defer { lock.unlock() }
        return orient(geometry(source, r), r)
    }

    /// The image entering the stretch stage (geometry → background → colour → deconvolution), oriented
    /// for display. The stretch tool shows its luminance histogram so you can see what the stretch
    /// starts from. Call `render` first so the stages are cached.
    public func stretchInput(_ r: EditRecipe) -> Image {
        lock.lock(); defer { lock.unlock() }
        let img = cache[.deconv]?.1 ?? cache[.color]?.1 ?? cache[.background]?.1 ?? geometry(source, r)
        return orient(img, r)
    }

    /// Only the linear stages (crop, background, colour, deconvolution) — for exporting a linear FITS.
    public func renderLinear(_ r: EditRecipe) -> Image {
        var lin = r
        lin.stretch = StretchOptions()
        let full = render(lin)   // populates caches
        _ = full
        lock.lock(); defer { lock.unlock() }
        let img = cache[.deconv]?.1 ?? cache[.color]?.1 ?? cache[.background]?.1 ?? source
        return orient(img, r)
    }

    func orient(_ img: Image, _ r: EditRecipe) -> Image {
        var out = img
        if r.flipHorizontal { out = out.flippedHorizontally() }
        switch ((r.rotation % 360) + 360) % 360 {
        // `rotated90(clockwise: false)` maps (x, y) → (h−1−y, x): clockwise as displayed (rows top-down).
        case 90: out = out.rotated90(clockwise: false)
        case 180: out = out.rotated90(clockwise: true).rotated90(clockwise: true)
        case 270: out = out.rotated90(clockwise: true)
        default: break
        }
        return out
    }

    func applyStretch(_ img: Image, _ o: StretchOptions) -> Image {
        switch o.mode {
        case .auto:
            let p = Stretch.autoSTF(img, targetBackground: o.targetBackground, linked: o.linked)
            report.stretchParams = "shadows \(p.shadows.map { String(format: "%.4f", $0) }.joined(separator: "/")) · midtones \(p.midtones.map { String(format: "%.4f", $0) }.joined(separator: "/"))"
            return Stretch.apply(img, p)
        case .ghs:
            let lum = img.luminance()
            let (bgm, bgs) = Stats.clippedMedianSigma(Stats.sample(lum))
            let sp = o.ghsSP >= 0 ? o.ghsSP : max(0, bgm)
            // Normalise: black point slightly under the background so the sky isn't clipped.
            let black = max(0, bgm - 3 * bgs)
            let white = max(black + 1e-3, Stats.sample(lum).sorted().last ?? 1)
            var out = img
            let spN = (sp - black) / (white - black)
            out.mapInPlace { v in
                let x = min(1, max(0, (v - black) / (white - black)))
                return Stretch.ghs(x, D: o.ghsD, b: o.ghsB, SP: spN, LP: o.ghsLP * spN, HP: o.ghsHP)
            }
            report.stretchParams = String(format: "D %.2f · b %.1f · SP %.4f", o.ghsD, o.ghsB, spN)
            return out
        case .arcsinh:
            let lum = img.luminance()
            let (bgm, bgs) = Stats.clippedMedianSigma(Stats.sample(lum))
            let black = o.asinhBlack >= 0 ? o.asinhBlack : max(0, bgm - 2.5 * bgs)
            // Normalise to the brightest values first.
            var norm = img
            let hi = max(1e-3, Stats.sample(lum).sorted()[Int(Double(Stats.sample(lum).count - 1) * 0.9995)])
            norm.mapInPlace { $0 / hi }
            let s = Stretch.arcsinh(norm, factor: o.asinhFactor, blackPoint: black / hi)
            // Follow with a gentle auto-STF so the sky lands at a pleasant level.
            let p = Stretch.autoSTF(s, targetBackground: o.targetBackground, shadowsClip: -2.8, linked: true)
            report.stretchParams = String(format: "factor %.0f · black %.5f", o.asinhFactor, black)
            return Stretch.apply(s, p)
        }
    }

    public func clearCache() { lock.lock(); cache = [:]; starLayers = nil; lock.unlock() }
}

extension Image {
    public func flippedHorizontally() -> Image {
        var out = self
        for c in 0..<channels { for y in 0..<height {
            let b = c * planeSize + y * width
            for x in 0..<width { out.data[b + x] = data[b + width - 1 - x] }
        } }
        return out
    }

    /// Rotate 90° in *display* orientation (display flips rows, so directions are swapped in file order).
    public func rotated90(clockwise: Bool) -> Image {
        var out = [Float](repeating: 0, count: data.count)
        let w = width, h = height, nw = h, nh = w
        for c in 0..<channels {
            let sb = c * planeSize, db = c * planeSize
            for y in 0..<h { for x in 0..<w {
                // file-order rotation; display is vertically flipped so swap direction
                let (nx, ny) = clockwise ? (y, w - 1 - x) : (h - 1 - y, x)
                out[db + ny * nw + nx] = data[sb + y * w + x]
            } }
        }
        return Image(width: nw, height: nh, channels: channels, data: out)
    }
}
