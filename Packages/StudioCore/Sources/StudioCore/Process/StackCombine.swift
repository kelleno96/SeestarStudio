import Foundation

public enum CombineMode: String, Codable, CaseIterable, Sendable, Identifiable {
    case haRGB = "Ha-boosted RGB"
    case lpLuminance = "LP as luminance"
    case bicolor = "Bicolor (HOO) from LP"
    case lpRed = "LP red + IR-cut green & blue"
    public var id: String { rawValue }

    public var explanation: String {
        switch self {
        case .haRGB: return "Keeps the natural colour and stars of the IR-cut stack, and adds the hydrogen-alpha nebula signal from the LP stack's red channel wherever it is brighter."
        case .lpLuminance: return "Uses the LP stack's clean nebula brightness as the detail layer and the IR-cut stack for colour."
        case .bicolor: return "False-colour narrowband from the LP stack alone: hydrogen-alpha → red, oxygen-III → teal."
        case .lpRed: return "Red comes from the LP stack (hydrogen-alpha nebula, low light pollution); green and blue come from the IR-cut stack. Strength blends from the IR-cut red (0) to all LP (1)."
        }
    }
}

public struct CombineOptions: Codable, Hashable, Sendable {
    public var mode: CombineMode = .haRGB
    public var strength: Float = 0.8         // 0…1.5
    public var oiiiBoost: Float = 1.0        // bicolor: OIII relative brightness
    public init() {}
}

/// Put one master onto another master's pixel grid. Shared by the IR-cut + LP combine and by the
/// night-wise stack, which has to line every night's own master up with the base night's.
public enum StackAlignment {
    public struct Result: Sendable {
        public var map: Affine          // base pixel → overlay pixel
        public var scale: Float         // photometric ratio base ÷ overlay, from matched unsaturated stars
        public var how: String
    }

    /// 1) Star matching (sub-pixel), 2) fall back to the two plate solutions. `scale` follows the same
    /// convention as the integration path's `photometricScale`: multiply the overlay by it to bring its
    /// brightness onto the base's.
    public static func ontoBase(base: Image, baseHeader: FITSHeader, overlay: Image, overlayHeader: FITSHeader) -> Result? {
        var map: Affine? = nil          // base pixel → overlay pixel
        var how = ""
        var scale: Float = 1
        let bs = StarDetector.detect(base.luminance(), sigma: 6, maxStars: 1200).stars
        let os = StarDetector.detect(overlay.luminance(), sigma: 6, maxStars: 1200).stars
        if let m = StarMatcher.match(from: bs.map { ($0.x, $0.y) }, to: os.map { ($0.x, $0.y) }, maxStars: 80,
                                     tolerance: 0.008, inlierRadius: 3, scaleRange: 0.3...3.5), m.inliers >= 12 {
            map = m.transform
            how = String(format: "Aligned on %d stars (%.2f px RMS, rotation %.1f°)", m.inliers, m.rms, m.transform.rotationDegrees)
            var ratios = [Float]()
            for (fi, ti) in m.pairs where !bs[fi].saturated && !os[ti].saturated && os[ti].flux > 0 {
                ratios.append(Float(bs[fi].flux / os[ti].flux))
            }
            if ratios.count >= 5 { scale = Stats.median(ratios) }
        } else if let wb = WCS(header: baseHeader), let wo = WCS(header: overlayHeader) {
            var src = [(Double, Double)](), dst = [(Double, Double)]()
            for fy in stride(from: 0.1, through: 0.9, by: 0.2) { for fx in stride(from: 0.1, through: 0.9, by: 0.2) {
                let x = fx * Double(base.width), y = fy * Double(base.height)
                if let p = wo.skyToPixel(wb.pixelToSky(x, y)) { src.append((x, y)); dst.append(p) }
            } }
            if let t = StarMatcher.fitAffine(src, dst) { map = t; how = "Aligned using the plate solutions" }
        }
        guard let map else { return nil }
        return Result(map: map, scale: scale, how: how)
    }
}

public enum CombineError: Error, LocalizedError {
    case notColour, alignmentFailed
    public var errorDescription: String? {
        switch self {
        case .notColour: return "Both stacks need to be colour images."
        case .alignmentFailed: return "Couldn't line the two stacks up — they may not overlap, or one has too few stars."
        }
    }
}

/// Aligns an LP (dual-band) stack onto an IR-cut stack and blends them.
public final class StackCombiner: @unchecked Sendable {
    public let base: Image            // IR-cut, background-flattened, linear
    public let overlay: Image         // LP, aligned to `base`'s pixel grid (NaN where not covered)
    public let overlayNative: Image   // LP, flattened, its own framing (for bicolor)
    public let header: FITSHeader     // base header (its WCS stays valid)
    public let overlayHeader: FITSHeader
    public let alignment: String
    public let overlap: Double        // fraction of the base covered by the overlay

    init(base: Image, overlay: Image, overlayNative: Image, header: FITSHeader, overlayHeader: FITSHeader, alignment: String, overlap: Double) {
        self.base = base; self.overlay = overlay; self.overlayNative = overlayNative
        self.header = header; self.overlayHeader = overlayHeader; self.alignment = alignment; self.overlap = overlap
    }

    public convenience init(base b: (Image, FITSHeader), overlay o: (Image, FITSHeader)) throws {
        guard b.0.channels == 3, o.0.channels == 3 else { throw CombineError.notColour }
        var bo = BackgroundOptions(); bo.degree = 2; bo.gridSize = 14
        let baseFlat = BackgroundExtraction.run(b.0, options: bo).corrected
        let ovFlat = BackgroundExtraction.run(o.0, options: bo).corrected

        guard let a = StackAlignment.ontoBase(base: baseFlat, baseHeader: b.1, overlay: ovFlat, overlayHeader: o.1) else {
            throw CombineError.alignmentFailed
        }
        let t = a.map, how = a.how
        let aligned = GPU.shared.warpLanczos(ovFlat, inverse: t, outWidth: baseFlat.width, outHeight: baseFlat.height)
        var covered = 0
        for i in 0..<aligned.planeSize where aligned.data[i].isFinite { covered += 1 }
        let overlap = Double(covered) / Double(aligned.planeSize)
        if overlap < 0.05 { throw CombineError.alignmentFailed }
        self.init(base: baseFlat, overlay: aligned, overlayNative: ovFlat, header: b.1, overlayHeader: o.1,
                  alignment: how + String(format: " · %.0f%% overlap", overlap * 100), overlap: overlap)
    }

    /// Smaller copy for interactive previews.
    public func preview(maxEdge: Int) -> StackCombiner {
        func shrink(_ img: Image) -> Image {
            // Box-shrink while treating NaN as missing.
            var filled = img
            for i in 0..<filled.data.count where !filled.data[i].isFinite { filled.data[i] = -1000 }
            var s = filled.downsampled(maxEdge: maxEdge)
            for i in 0..<s.data.count where s.data[i] < -1 { s.data[i] = .nan }
            return s
        }
        return StackCombiner(base: base.downsampled(maxEdge: maxEdge), overlay: shrink(overlay),
                             overlayNative: overlayNative.downsampled(maxEdge: maxEdge),
                             header: header, overlayHeader: overlayHeader, alignment: alignment, overlap: overlap)
    }

    /// Robust (sky level, signal level) of a plane: median and a high percentile.
    static func levels(_ v: ArraySlice<Float>, mask: ((Int) -> Bool)? = nil) -> (Float, Float) {
        var s = [Float]()
        let step = max(1, v.count / 300_000)
        var i = v.startIndex
        while i < v.endIndex {
            let x = v[i]
            if x.isFinite && (mask?(i - v.startIndex) ?? true) { s.append(x) }
            i += step
        }
        guard s.count > 100 else { return (0, 1) }
        s.sort()
        return (s[s.count / 2], s[min(s.count - 1, Int(Double(s.count) * 0.995))])
    }

    public func combine(_ o: CombineOptions) -> Image {
        switch o.mode {
        case .bicolor: return bicolor(o)
        case .haRGB: return haRGB(o)
        case .lpLuminance: return lpLuminance(o)
        case .lpRed: return lpRed(o)
        }
    }

    func haRGB(_ o: CombineOptions) -> Image {
        let n = base.planeSize
        var out = base
        let covered: (Int) -> Bool = { self.overlay.data[$0].isFinite }
        let (rm, rh) = StackCombiner.levels(base.data[0..<n], mask: covered)
        let (hm, hh) = StackCombiner.levels(overlay.data[0..<n])
        let scale = (rh - rm) / max(1e-6, hh - hm)
        for i in 0..<n {
            let ha = overlay.data[i]
            guard ha.isFinite else { continue }
            let haN = (ha - hm) * scale + rm
            let r = base.data[i]
            // "Lighten add": only brighten where Ha exceeds the broadband red.
            let add = max(0, haN - r) * o.strength
            out.data[i] = r + add
            // A little into blue keeps Ha regions pinkish-red rather than pure red (Hβ is ~1/3 of Hα).
            out.data[2 * n + i] = base.data[2 * n + i] + add * 0.12
        }
        return out
    }

    /// Red channel from LP, G and B from IR-cut. The LP red keeps its fine structure (nebula detail, low light
    /// pollution) but takes its broad background level from the IR-cut red — otherwise the dark sky goes teal
    /// wherever LP red runs a touch darker — and the swap fades in near the edge of the LP coverage (no seams).
    func lpRed(_ o: CombineOptions) -> Image {
        let n = base.planeSize, w = base.width, h = base.height
        var out = base
        let covered: (Int) -> Bool = { self.overlay.data[$0].isFinite }
        let (rm, rh) = StackCombiner.levels(base.data[0..<n], mask: covered)
        let (hm, hh) = StackCombiner.levels(overlay.data[0..<n])
        let scale = (rh - rm) / max(1e-6, hh - hm)
        let k = min(1, max(0, o.strength))

        // Low-resolution map of (IR red − scaled LP red), and of coverage, smoothed heavily.
        let f = 8, sw = max(1, w / f), sh = max(1, h / f)
        var diff = [Float](repeating: 0, count: sw * sh), wt = [Float](repeating: 0, count: sw * sh)
        for y in 0..<h {
            let sy = min(sh - 1, y / f)
            for x in 0..<w {
                let i = y * w + x, ha = overlay.data[i]
                guard ha.isFinite else { continue }
                let j = sy * sw + min(sw - 1, x / f)
                diff[j] += base.data[i] - ((ha - hm) * scale + rm); wt[j] += 1
            }
        }
        let cell = Float(f * f)
        for j in 0..<diff.count { wt[j] /= cell; diff[j] = wt[j] > 0 ? diff[j] / (wt[j] * cell) * wt[j] : 0 }
        let sigma = Float(max(4, min(sw, sh) / 12))
        let bd = GPU.shared.gaussianBlur(Image(width: sw, height: sh, channels: 1, data: diff), sigma: sigma)
        let bw = GPU.shared.gaussianBlur(Image(width: sw, height: sh, channels: 1, data: wt), sigma: sigma)
        var offset = [Float](repeating: 0, count: sw * sh), feather = [Float](repeating: 0, count: sw * sh)
        for j in 0..<offset.count {
            offset[j] = bw.data[j] > 1e-3 ? bd.data[j] / bw.data[j] : 0
            feather[j] = min(1, max(0, (bw.data[j] - 0.5) * 2.5))    // 0 at the LP edge, 1 well inside
        }
        let off = Image(width: sw, height: sh, channels: 1, data: offset).resizedBilinear(width: w, height: h)
        let fe = Image(width: sw, height: sh, channels: 1, data: feather).resizedBilinear(width: w, height: h)
        for i in 0..<n {
            let ha = overlay.data[i]
            guard ha.isFinite else { continue }
            let lp = (ha - hm) * scale + rm + off.data[i]
            out.data[i] = base.data[i] + (lp - base.data[i]) * k * fe.data[i]
        }
        return out
    }

    func lpLuminance(_ o: CombineOptions) -> Image {
        let n = base.planeSize
        let lb = base.luminance(), lo = overlay.luminance()
        let (bm, bh) = StackCombiner.levels(lb.data[0..<n], mask: { lo.data[$0].isFinite })
        let (om, oh) = StackCombiner.levels(lo.data[0..<n])
        let scale = (bh - bm) / max(1e-6, oh - om)
        var out = base
        let k = min(1, o.strength)
        for i in 0..<n {
            let l2 = lo.data[i]
            guard l2.isFinite else { continue }
            let l = lb.data[i]
            let target = (l2 - om) * scale + bm
            let nl = l + (max(target, l * 0.5) - l) * k
            // Scale colour around the sky level so the background doesn't change hue.
            let f = (l - bm) > 1e-5 ? max(0, (nl - bm) / (l - bm)) : 1
            for c in 0..<3 {
                out.data[c * n + i] = (l - bm) > 1e-5 ? bm + (base.data[c * n + i] - bm) * min(f, 8) : base.data[c * n + i] + (nl - l)
            }
        }
        return out
    }

    func bicolor(_ o: CombineOptions) -> Image {
        let src = overlayNative
        let n = src.planeSize
        var oiii = [Float](repeating: 0, count: n)
        for i in 0..<n { oiii[i] = 0.5 * (src.data[n + i] + src.data[2 * n + i]) }
        let (hm, hh) = StackCombiner.levels(src.data[0..<n])
        let (om, oh) = StackCombiner.levels(oiii[0..<n])
        let s = (hh - hm) / max(1e-6, oh - om) * o.oiiiBoost
        var out = Image(width: src.width, height: src.height, channels: 3)
        for i in 0..<n {
            let ha = src.data[i] - hm
            let o3 = (oiii[i] - om) * s
            out.data[i] = ha + hm
            out.data[n + i] = o3 * 0.9 + ha * 0.1 * o.strength + hm
            out.data[2 * n + i] = o3 + hm
        }
        return out
    }

    /// Header for the combined result.
    public func resultHeader(_ o: CombineOptions) -> FITSHeader {
        var h = o.mode == .bicolor ? overlayHeader : header
        h.setString("COMBINE", o.mode.rawValue, comment: "SeestarStudio stack combination")
        h.setString("FILTER", o.mode == .bicolor ? "LP" : "IRCUT+LP")
        let te = (header.double("TOTALEXP") ?? 0) + (o.mode == .bicolor ? 0 : (overlayHeader.double("TOTALEXP") ?? 0))
        if te > 0 { h.set("TOTALEXP", te) }
        return h
    }
}

extension Library {
    /// Save a combined image as a new stack in the library.
    public func saveCombined(_ image: Image, combiner: StackCombiner, options o: CombineOptions,
                             base: StackRecord, overlay: StackRecord) throws -> StackRecord {
        let (id, folder) = newStackFolder(target: base.target)
        let hdr = combiner.resultHeader(o)
        let fits = folder.appendingPathComponent("master.fits")
        try FITS.write(image, header: hdr, to: fits)
        let previewURL = folder.appendingPathComponent("preview.jpg")
        if let cg = ImageExport.cgImage(Stretch.auto(image)) {
            try? ImageExport.write(cg, to: previewURL, type: .jpeg, quality: 0.88)
        }
        // Narrowband false colour shouldn't be "corrected" back to natural colour.
        var recipe = EditRecipe()
        if o.mode == .bicolor { recipe.colorMode = .backgroundOnly }
        recipe.backgroundEnabled = false   // already flattened during the combine
        try? JSONEncoder().encode(recipe).write(to: folder.appendingPathComponent("edit.json"))
        let wcs = WCS(header: hdr)
        let c = wcs?.pixelToSky(Double(image.width) / 2, Double(image.height) / 2)
        let both = o.mode != .bicolor
        let rec = StackRecord(id: id, target: base.target,
                              title: "\(o.mode.rawValue)" + (both ? " · IR-cut + LP" : " · LP"),
                              kind: .stack, created: Date(),
                              frameCount: (both ? base.frameCount : 0) + overlay.frameCount,
                              totalExposure: (both ? base.totalExposure : 0) + overlay.totalExposure,
                              folder: folder, fits: fits, preview: previewURL,
                              fwhm: base.fwhm, sessions: Array(Set(base.sessions + overlay.sessions)),
                              notes: "Combined from “\(base.title)” and “\(overlay.title)”. \(combiner.alignment)",
                              ra: c?.ra ?? base.ra, dec: c?.dec ?? base.dec, drizzle: base.drizzle)
        try saveStack(rec)
        return rec
    }

    /// The filter a stack was shot with (from its FITS header).
    public func filter(of stack: StackRecord) -> String? {
        (try? FITS.readHeader(stack.fits))?.filter
    }
}
