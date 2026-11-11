import Foundation

public struct MosaicPanel: Sendable {
    public var index: Int
    public var center: SkyCoord
    public var frames: [StackFrame]
}

public struct MosaicResult: Sendable {
    public var image: Image
    public var header: FITSHeader
    public var reports: [FrameReport]
    public var totalExposure: Double
    public var panels: Int
    public var failedPanels: [String]
}

/// Builds a mosaic: clusters subs into panels by pointing, stacks and plate-solves each panel, then reprojects
/// everything onto one tangent plane with background matching and feathered seams.
public final class MosaicBuilder: @unchecked Sendable {
    let settings: StackSettings
    let cacheDir: URL
    let cancel: CancelToken
    let progress: (StackProgress) -> Void

    public init(settings: StackSettings, cacheDir: URL, cancel: CancelToken, progress: @escaping (StackProgress) -> Void) {
        self.settings = settings; self.cacheDir = cacheDir; self.cancel = cancel; self.progress = progress
    }

    /// Group frames whose pointing is within `radius` degrees.
    public static func panels(_ frames: [StackFrame], radius: Double) -> [MosaicPanel] {
        var items = [(StackFrame, SkyCoord)]()
        for f in frames {
            guard let h = try? FITS.readHeader(f.url), let ra = h.ra, let dec = h.dec else { continue }
            items.append((f, SkyCoord(ra: ra, dec: dec)))
        }
        var panels = [MosaicPanel]()
        for (f, c) in items {
            if let i = panels.firstIndex(where: { $0.center.separation(c) < radius }) {
                panels[i].frames.append(f)
            } else {
                panels.append(MosaicPanel(index: panels.count, center: c, frames: [f]))
            }
        }
        // Recompute centres and re-assign once (k-means style) for stability.
        for i in panels.indices {
            let hs = panels[i].frames.compactMap { try? FITS.readHeader($0.url) }
            let ras = hs.compactMap { $0.ra }, decs = hs.compactMap { $0.dec }
            if !ras.isEmpty { panels[i].center = SkyCoord(ra: SeestarDevice.circularMeanDegrees(ras), dec: decs.reduce(0, +) / Double(decs.count)) }
        }
        return panels.filter { $0.frames.count >= 3 }.enumerated().map { var p = $0.element; p.index = $0.offset; return p }
    }

    public func run(_ frames: [StackFrame]) throws -> MosaicResult {
        progress(StackProgress(phase: .analyzing, fraction: 0, message: "Finding mosaic panels", preview: nil, reports: nil))
        let sample = frames.first.flatMap { try? FITS.readHeader($0.url) } ?? FITSHeader()
        let scale = PlateSolver.expectedScale(sample)
        let shortSide = Double(min(sample.int("NAXIS1") ?? 2160, sample.int("NAXIS2") ?? 3840)) * scale / 3600
        let panels = MosaicBuilder.panels(frames, radius: shortSide * 0.5)
        guard !panels.isEmpty else { throw StackError.tooFewAccepted(0) }

        var stacked = [(Image, WCS, MosaicPanel, Image)]()
        var reports = [FrameReport]()
        var failed = [String]()
        var total = 0.0
        for (k, p) in panels.enumerated() {
            try cancel.check()
            let base = Double(k) / Double(panels.count), span = 1 / Double(panels.count)
            var s = settings; s.drizzle = 1; s.autoCrop = false; s.fillGaps = false
            let stacker = Stacker(settings: s, cacheDir: cacheDir.appendingPathComponent("panel\(k)"), cancel: cancel) { pr in
                var q = pr
                q.fraction = base + span * pr.fraction
                q.message = "Panel \(k + 1) of \(panels.count): \(pr.message)"
                if q.phase == .done { q.phase = .integrating }
                self.progress(q)
            }
            do {
                let r = try stacker.run(p.frames)
                reports += r.reports
                total += r.totalExposure
                var h = r.header
                h.set("RA", p.center.ra); h.set("DEC", p.center.dec)
                progress(StackProgress(phase: .finishing, fraction: base + span, message: "Plate solving panel \(k + 1)", preview: nil, reports: nil))
                var filled = r.image
                for c in 0..<filled.channels {
                    let b = c * filled.planeSize
                    let med = Stats.median(Stats.sample(filled, channel: c, maxSamples: 50_000).filter { $0.isFinite })
                    for i in b..<(b + filled.planeSize) where !filled.data[i].isFinite { filled.data[i] = med }
                }
                let sol = try PlateSolver.solve(filled, hint: h, searchRadius: 1.5)
                stacked.append((r.image, sol.wcs, p, r.coverage))
            } catch is CancellationError { throw CancellationError() }
            catch { failed.append("Panel \(k + 1): \(error.localizedDescription)") }
        }
        guard !stacked.isEmpty else { throw StackError.tooFewAccepted(0) }

        // ---------------------------------------------------------------- output canvas
        progress(StackProgress(phase: .finishing, fraction: 0.2, message: "Reprojecting \(stacked.count) panels", preview: nil, reports: nil))
        var sx = 0.0, sy = 0.0, sz = 0.0
        for (img, w, _, _) in stacked {
            let c = w.pixelToSky(Double(img.width) / 2, Double(img.height) / 2)
            sx += cos(rad(c.dec)) * cos(rad(c.ra)); sy += cos(rad(c.dec)) * sin(rad(c.ra)); sz += sin(rad(c.dec))
        }
        var cra = deg(atan2(sy, sx)); if cra < 0 { cra += 360 }
        let center = SkyCoord(ra: cra, dec: deg(atan2(sz, hypot(sx, sy))))
        let pix = stacked.map { $0.1.pixelScale }.sorted()[stacked.count / 2] / 3600
        // Bounds of all footprints on the tangent plane.
        var minX = Double.infinity, maxX = -Double.infinity, minY = Double.infinity, maxY = -Double.infinity
        for (img, w, _, _) in stacked {
            for fx in stride(from: 0.0, through: 1.0, by: 0.25) { for fy in stride(from: 0.0, through: 1.0, by: 0.25) {
                guard fx == 0 || fx == 1 || fy == 0 || fy == 1 else { continue }
                let s = w.pixelToSky(fx * Double(img.width), fy * Double(img.height))
                guard let (xi, eta) = WCS.project(s, center: center) else { continue }
                minX = min(minX, -xi); maxX = max(maxX, -xi); minY = min(minY, eta); maxY = max(maxY, eta)
            } }
        }
        let W = min(20000, Int(ceil((maxX - minX) / pix)) + 4), H = min(20000, Int(ceil((maxY - minY) / pix)) + 4)
        // Canvas WCS: north up, east left (standard orientation), row 0 = south (FITS bottom).
        let crpix1 = -minX / pix + 2.5, crpix2 = -minY / pix + 2.5
        let canvas = WCS(crval: center, crpix1: crpix1, crpix2: crpix2, cd: [-pix, 0, 0, pix])

        // ---------------------------------------------------------------- reproject each panel
        var layers = [(data: Image, weight: [Float])]()
        for (k, (img, w, _, cov)) in stacked.enumerated() {
            try cancel.check()
            layers.append(reproject(img, wcs: w, canvas: canvas, width: W, height: H, coverage: cov))
            progress(StackProgress(phase: .finishing, fraction: 0.2 + 0.5 * Double(k + 1) / Double(stacked.count),
                                   message: "Reprojected panel \(k + 1) of \(stacked.count)", preview: nil, reports: nil))
        }

        // ---------------------------------------------------------------- background matching (offsets)
        let ch = stacked[0].0.channels
        var offsets = [[Float]](repeating: [Float](repeating: 0, count: ch), count: layers.count)
        if layers.count > 1 {
            for c in 0..<ch {
                // Pairwise median differences in overlaps, then least squares with mean-zero constraint.
                var rows = [[Double]](), rhs = [Double]()
                for a in 0..<layers.count { for b in (a + 1)..<layers.count {
                    var diffs = [Float]()
                    let step = max(1, W * H / 400_000)
                    var i = 0
                    while i < W * H {
                        if layers[a].weight[i] > 0, layers[b].weight[i] > 0 {
                            let va = layers[a].data.data[c * W * H + i], vb = layers[b].data.data[c * W * H + i]
                            if va.isFinite && vb.isFinite { diffs.append(va - vb) }
                        }
                        i += step
                    }
                    guard diffs.count > 200 else { continue }
                    var r = [Double](repeating: 0, count: layers.count); r[a] = 1; r[b] = -1
                    rows.append(r); rhs.append(Double(Stats.clippedMedianSigma(diffs).median))
                } }
                rows.append([Double](repeating: 1, count: layers.count)); rhs.append(0)
                if let x = PlateSolver.leastSquares(rows, rhs) { for k in 0..<layers.count { offsets[k][c] = Float(x[k]) } }
            }
        }

        // ---------------------------------------------------------------- blend
        progress(StackProgress(phase: .finishing, fraction: 0.8, message: "Blending seams", preview: nil, reports: nil))
        var out = [Float](repeating: 0, count: W * H * ch)
        var wsum = [Float](repeating: 0, count: W * H)
        for (k, l) in layers.enumerated() {
            for i in 0..<(W * H) where l.weight[i] > 0 {
                let wt = l.weight[i]
                wsum[i] += wt
                for c in 0..<ch { out[c * W * H + i] += (l.data.data[c * W * H + i] - offsets[k][c]) * wt }
            }
        }
        let bgFill: [Float] = (0..<ch).map { c in
            var v = [Float]()
            var i = 0
            while i < W * H { if layers[0].weight[i] > 0 { v.append(layers[0].data.data[c * W * H + i]) }; i += 37 }
            return Stats.clippedMedianSigma(v).median
        }
        for i in 0..<(W * H) {
            for c in 0..<ch { out[c * W * H + i] = wsum[i] > 0 ? out[c * W * H + i] / wsum[i] : bgFill[c] }
        }
        var header = sample
        for k in ["BZERO", "BSCALE", "BAYERPAT", "XORGSUBF", "YORGSUBF", "RA", "DEC"] { header.remove(k) }
        canvas.write(into: &header)
        header.set("RA", center.ra); header.set("DEC", center.dec)
        header.set("MOSAICN", stacked.count, comment: "Mosaic panels")
        header.set("STACKCNT", reports.filter { $0.accepted }.count)
        header.set("TOTALEXP", total)
        header.setString("CREATOR", "SeestarStudio")
        header.setString("IMAGETYP", "Master Light Mosaic")
        var img = Image(width: W, height: H, channels: ch, data: out)
        // Crop away empty borders.
        let cov = Image(width: W, height: H, channels: 1, data: wsum.map { $0 > 0 ? 1 : 0 })
        if let r = AutoCrop.rect(coverage: cov, minFraction: 0.99) {
            img = img.cropped(r)
            canvas.transformed(cropX: Double(r.x), cropY: Double(r.y)).write(into: &header)
        }
        return MosaicResult(image: img, header: header, reports: reports, totalExposure: total, panels: stacked.count, failedPanels: failed)
    }

    /// Reproject an image onto the canvas. Coordinates are computed on a coarse grid and interpolated.
    func reproject(_ img: Image, wcs: WCS, canvas: WCS, width W: Int, height H: Int, coverage: Image) -> (data: Image, weight: [Float]) {
        let maxCov = max(1, coverage.data.max() ?? 1)
        let g = 16
        let gw = W / g + 2, gh = H / g + 2
        var mapX = [Double](repeating: .nan, count: gw * gh), mapY = [Double](repeating: .nan, count: gw * gh)
        mapX.withUnsafeMutableBufferPointer { MX in
            mapY.withUnsafeMutableBufferPointer { MY in
                DispatchQueue.concurrentPerform(iterations: gh) { j in
                    for i in 0..<gw {
                        let s = canvas.pixelToSky(Double(i * g), Double(j * g))
                        if let (x, y) = wcs.skyToPixel(s) { MX[j * gw + i] = x; MY[j * gw + i] = y }
                    }
                }
            }
        }
        let ch = img.channels, w = img.width, h = img.height
        var out = [Float](repeating: 0, count: W * H * ch)
        var weight = [Float](repeating: 0, count: W * H)
        let feather = Double(min(w, h)) * 0.08
        out.withUnsafeMutableBufferPointer { O in
            weight.withUnsafeMutableBufferPointer { WT in
                img.data.withUnsafeBufferPointer { S in
                    parallelRows(H) { Y in
                        let gy = Y / g, ty = Double(Y % g) / Double(g)
                        for X in 0..<W {
                            let gx = X / g, tx = Double(X % g) / Double(g)
                            let i00 = gy * gw + gx
                            let a = mapX[i00], b = mapX[i00 + 1], c = mapX[i00 + gw], d = mapX[i00 + gw + 1]
                            if !(a.isFinite && b.isFinite && c.isFinite && d.isFinite) { continue }
                            let sx = (a * (1 - tx) + b * tx) * (1 - ty) + (c * (1 - tx) + d * tx) * ty
                            let ay = mapY[i00], by = mapY[i00 + 1], cy = mapY[i00 + gw], dy = mapY[i00 + gw + 1]
                            let sy = (ay * (1 - tx) + by * tx) * (1 - ty) + (cy * (1 - tx) + dy * tx) * ty
                            if sx < 0 || sy < 0 || sx > Double(w - 1) || sy > Double(h - 1) { continue }
                            let edge = min(sx, sy, Double(w - 1) - sx, Double(h - 1) - sy)
                            let cv = coverage.data[min(h - 1, Int(sy.rounded())) * w + min(w - 1, Int(sx.rounded()))] / maxCov
                            let wt = Float(min(1, edge / feather)) * cv
                            if wt <= 0.02 { continue }
                            let x0 = Int(sx), y0 = Int(sy), x1 = min(w - 1, x0 + 1), y1 = min(h - 1, y0 + 1)
                            let fx = Float(sx - Double(x0)), fy = Float(sy - Double(y0))
                            var ok = true
                            for k in 0..<ch {
                                let base = k * w * h
                                let v = (S[base + y0 * w + x0] * (1 - fx) + S[base + y0 * w + x1] * fx) * (1 - fy)
                                    + (S[base + y1 * w + x0] * (1 - fx) + S[base + y1 * w + x1] * fx) * fy
                                if !v.isFinite { ok = false; break }
                                O[k * W * H + Y * W + X] = v
                            }
                            if !ok { continue }
                            WT[Y * W + X] = wt * wt   // smoother transition
                        }
                    }
                }
            }
        }
        return (Image(width: W, height: H, channels: ch, data: out), weight)
    }
}
