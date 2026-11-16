import Foundation

public struct PlateSolution: Sendable {
    public var wcs: WCS
    public var matchedStars: Int
    public var rmsArcsec: Double
    public var pixelScale: Double
    public var center: SkyCoord
    public var rotation: Double
    /// Detected image stars paired with catalogue stars (for photometric colour calibration).
    public var pairs: [(star: Star, catalog: CatalogStar)]

    public func write(into h: inout FITSHeader) {
        wcs.write(into: &h)
        h.set("PLTSOLVD", "T", comment: "Plate solved by SeestarStudio")
        h.set("SOLVRMS", rmsArcsec, comment: "Solution RMS, arcsec")
        h.set("SOLVSTAR", matchedStars, comment: "Stars matched to Tycho-2")
    }
}

public enum PlateSolveError: Error, LocalizedError {
    case noCatalog, noHint, tooFewStars, noMatch
    public var errorDescription: String? {
        switch self {
        case .noCatalog: return "The star catalogue isn't installed."
        case .noHint: return "No approximate coordinates in the image header."
        case .tooFewStars: return "Too few stars detected to plate-solve."
        case .noMatch: return "Couldn't match the stars to the catalogue near the expected position."
        }
    }
}

/// A hinted plate solver: uses the approximate pointing (RA/DEC header, or a named target) and the known
/// Seestar pixel scale, then matches star triangles against Tycho-2 and fits a TAN(+SIP) solution.
public enum PlateSolver {
    public static func expectedScale(_ h: FITSHeader) -> Double {
        let focal = h.double("FOCALLEN") ?? 250, pix = h.double("XPIXSZ") ?? 2.9
        let drizzle = h.double("DRIZZLE") ?? 1
        return 206.265 * pix / focal / drizzle
    }

    public static func hint(_ h: FITSHeader) -> SkyCoord? {
        if let r = h.ra, let d = h.dec, !(r == 0 && d == 0) { return SkyCoord(ra: r, dec: d) }
        if let o = h.object, let obj = Catalogs.shared.resolve(o) { return obj.coord }
        return nil
    }

    public static func solve(_ image: Image, hint h: FITSHeader, searchRadius: Double = 2.5,
                             stars precomputed: [Star]? = nil) throws -> PlateSolution {
        guard Catalogs.shared.hasStarCatalog else { throw PlateSolveError.noCatalog }
        guard let hint = hint(h) else { throw PlateSolveError.noHint }
        let scale = expectedScale(h)   // arcsec / px
        let lum = image.channels == 3 ? image.luminance() : image
        let stars = precomputed ?? StarDetector.detect(lum, sigma: 6, maxStars: 800).stars
        guard stars.count >= 8 else { throw PlateSolveError.tooFewStars }
        let imgPts = stars.filter { !$0.saturated || true }.map { ($0.x, $0.y) }
        let fovDeg = Double(max(image.width, image.height)) * scale / 3600
        let cx = Double(image.width) / 2, cy = Double(image.height) / 2

        // Try the hint first, then a spiral of offsets.
        var offsets: [(Double, Double)] = [(0, 0)]
        let step = fovDeg * 0.35
        var r = step
        while r <= searchRadius {
            let n = max(6, Int(2 * .pi * r / step))
            for k in 0..<n { let a = 2 * .pi * Double(k) / Double(n); offsets.append((r * cos(a), r * sin(a))) }
            r += step
        }
        for (dx, dy) in offsets {
            let center = WCS.deproject(dx, dy, center: hint)
            if let sol = try? attempt(stars: stars, imgPts: imgPts, center: center, scale: scale,
                                      width: image.width, height: image.height, cx: cx, cy: cy) {
                return sol
            }
        }
        throw PlateSolveError.noMatch
    }

    static func attempt(stars: [Star], imgPts: [(Double, Double)], center: SkyCoord, scale: Double,
                        width: Int, height: Int, cx: Double, cy: Double) throws -> PlateSolution {
        // Query the circle covering the whole frame, then keep only stars inside it: catalogue stars
        // outside the field have no image counterpart and swamp the pattern vote.
        let radius = hypot(Double(width), Double(height)) * scale / 3600
        let cat = Catalogs.shared.stars(near: center, radius: radius, maxMagnitude: 12.5, limit: 1500)
        guard cat.count >= 8 else { throw PlateSolveError.noMatch }
        // Catalogue stars on the tangent plane, in pixel units (x east-left convention irrelevant: matcher allows flips).
        let catPts = cat.compactMap { s -> (Double, Double)? in
            guard let (xi, eta) = WCS.project(SkyCoord(ra: s.ra, dec: s.dec), center: center) else { return nil }
            let x = xi * 3600 / scale, y = eta * 3600 / scale
            guard abs(x) < Double(width) / 2, abs(y) < Double(height) / 2 else { return nil }
            return (x, y)
        }
        guard catPts.count >= 8 else { throw PlateSolveError.noMatch }
        // Image stars relative to the image centre.
        let rel = imgPts.map { ($0.0 - cx, $0.1 - cy) }
        // The assumed scale can be off by the framing zoom when the header doesn't record it; the
        // triangle fractions are scale-invariant, so this range only rejects implausible fits.
        guard let m = StarMatcher.match(from: rel, to: catPts, maxStars: 70, tolerance: 0.008,
                                        inlierRadius: 3.0, scaleRange: 0.7...1.4),
              m.inliers >= 8 else { throw PlateSolveError.noMatch }

        // Build the WCS: pixel → standard coords (deg) is affine: xi = (a·u + b·v + c)·scale/3600.
        var wcs = linearWCS(m.transform, center: center, scale: scale, cx: cx, cy: cy)
        // Refine with all matches, re-centred on the image.
        var pairs: [(Int, Int)] = []
        let allCat = Catalogs.shared.stars(near: wcs.pixelToSky(cx, cy), radius: radius, maxMagnitude: 13, limit: 1500)
        for _ in 0..<3 {
            pairs = associate(stars: imgPts, catalog: allCat, wcs: wcs, radiusPx: 2.5)
            guard pairs.count >= 8 else { break }
            wcs = fitWCS(pairs: pairs, imgPts: imgPts, catalog: allCat, cx: cx, cy: cy, sipOrder: pairs.count >= 60 ? 2 : 0)
        }
        pairs = associate(stars: imgPts, catalog: allCat, wcs: wcs, radiusPx: 2.0)
        guard pairs.count >= 8 else { throw PlateSolveError.noMatch }
        var se = 0.0
        for (i, j) in pairs {
            let s = wcs.pixelToSky(imgPts[i].0, imgPts[i].1)
            let d = s.separation(SkyCoord(ra: allCat[j].ra, dec: allCat[j].dec)) * 3600
            se += d * d
        }
        let rms = sqrt(se / Double(pairs.count))
        // Sanity: real solutions match many stars with arcsecond-level residuals.
        guard rms < scale * 1.5 else { throw PlateSolveError.noMatch }
        return PlateSolution(wcs: wcs, matchedStars: pairs.count, rmsArcsec: rms, pixelScale: wcs.pixelScale,
                             center: wcs.pixelToSky(cx, cy), rotation: wcs.rotation,
                             pairs: pairs.map { (stars[$0.0], allCat[$0.1]) })
    }

    static func linearWCS(_ t: Affine, center: SkyCoord, scale: Double, cx: Double, cy: Double) -> WCS {
        let k = scale / 3600
        // standard coords of pixel (x,y): xi = k(a(x-cx) + b(y-cy) + c)
        // CRPIX at image centre: CRVAL = deproject(k*c, k*f)
        let crval = WCS.deproject(k * t.c, k * t.f, center: center)
        var w = WCS(crval: crval, crpix1: cx + 1, crpix2: cy + 1, cd: [k * t.a, k * t.b, k * t.d, k * t.e])
        // The CD matrix was defined around `center`; re-centring on crval changes it only negligibly for small offsets.
        w.sipOrder = 0
        return w
    }

    static func associate(stars: [(Double, Double)], catalog: [CatalogStar], wcs: WCS, radiusPx: Double) -> [(Int, Int)] {
        let grid = SpatialGrid(cell: 8)
        for (i, p) in stars.enumerated() { grid.insert(p.0, p.1, i) }
        var used = Set<Int>(), out = [(Int, Int)]()
        for (j, s) in catalog.enumerated() {
            guard let (x, y) = wcs.skyToPixel(SkyCoord(ra: s.ra, dec: s.dec)) else { continue }
            var best = -1, bd = radiusPx * radiusPx
            for q in grid.query(x, y, radius: radiusPx) {
                let d = (q.0 - x) * (q.0 - x) + (q.1 - y) * (q.1 - y)
                if d < bd { bd = d; best = q.2 }
            }
            if best >= 0, used.insert(best).inserted { out.append((best, j)) }
        }
        return out
    }

    /// Least-squares TAN (+ optional SIP order 2) fit with CRPIX at the image centre.
    static func fitWCS(pairs: [(Int, Int)], imgPts: [(Double, Double)], catalog: [CatalogStar], cx: Double, cy: Double, sipOrder: Int) -> WCS {
        // Tangent point: current best guess for the centre.
        let center0 = { () -> SkyCoord in
            // average sky of matched stars, shifted by their mean pixel offset (good enough as projection centre)
            var sx = 0.0, sy = 0.0, sz = 0.0
            for (_, j) in pairs {
                let r = rad(catalog[j].ra), d = rad(catalog[j].dec)
                sx += cos(d) * cos(r); sy += cos(d) * sin(r); sz += sin(d)
            }
            var ra = deg(atan2(sy, sx)); if ra < 0 { ra += 360 }
            return SkyCoord(ra: ra, dec: deg(atan2(sz, hypot(sx, sy))))
        }()
        // Fit pixel → standard coordinates (degrees) as an affine, then move the tangent point to the image centre.
        var src = [(Double, Double)](), dst = [(Double, Double)]()
        for (i, j) in pairs {
            guard let (xi, eta) = WCS.project(SkyCoord(ra: catalog[j].ra, dec: catalog[j].dec), center: center0) else { continue }
            src.append((imgPts[i].0 - cx, imgPts[i].1 - cy)); dst.append((xi, eta))
        }
        guard let t = StarMatcher.fitAffine(src, dst) else { return WCS(crval: center0, crpix1: cx + 1, crpix2: cy + 1, cd: [1, 0, 0, 1]) }
        let crval = WCS.deproject(t.c, t.f, center: center0)
        // Re-project about the new centre and refit (removes the small tangent-point error).
        src = []; dst = []
        for (i, j) in pairs {
            guard let (xi, eta) = WCS.project(SkyCoord(ra: catalog[j].ra, dec: catalog[j].dec), center: crval) else { continue }
            src.append((imgPts[i].0 - cx, imgPts[i].1 - cy)); dst.append((xi, eta))
        }
        guard let t2 = StarMatcher.fitAffine(src, dst) else { return WCS(crval: crval, crpix1: cx + 1, crpix2: cy + 1, cd: [t.a, t.b, t.d, t.e]) }
        var w = WCS(crval: WCS.deproject(t2.c, t2.f, center: crval), crpix1: cx + 1, crpix2: cy + 1, cd: [t2.a, t2.b, t2.d, t2.e])
        if sipOrder == 2 && src.count >= 30 { fitSIP(&w, src: src, dst: dst) }
        return w
    }

    /// Fit second-order SIP distortion terms to the residuals of a linear solution.
    static func fitSIP(_ w: inout WCS, src: [(Double, Double)], dst: [(Double, Double)]) {
        let cd = w.cd
        let det = cd[0] * cd[3] - cd[1] * cd[2]
        // For each star, the "true" intermediate pixel offset (u', v') = CD^-1 · (xi, eta) relative to the new crval.
        var rows = [[Double]](), ru = [Double](), rv = [Double]()
        for (k, s) in src.enumerated() {
            let (xi, eta) = dst[k]
            // dst was computed about the old crval; small difference ignored (sub-arcsec for tiny shifts)
            let up = (cd[3] * xi - cd[1] * eta) / det, vp = (-cd[2] * xi + cd[0] * eta) / det
            let u = s.0, v = s.1
            rows.append([u * u, u * v, v * v]); ru.append(up - u); rv.append(vp - v)
        }
        guard let a = leastSquares(rows, ru), let b = leastSquares(rows, rv) else { return }
        w.sipOrder = 2
        w.sipA = ["2_0": a[0], "1_1": a[1], "0_2": a[2]]
        w.sipB = ["2_0": b[0], "1_1": b[1], "0_2": b[2]]
        w.sipAP = ["2_0": -a[0], "1_1": -a[1], "0_2": -a[2]]
        w.sipBP = ["2_0": -b[0], "1_1": -b[1], "0_2": -b[2]]
    }

    /// Solve min |A x − y|² via normal equations (small systems).
    static func leastSquares(_ A: [[Double]], _ y: [Double]) -> [Double]? {
        guard let n = A.first?.count else { return nil }
        var M = [[Double]](repeating: [Double](repeating: 0, count: n), count: n), v = [Double](repeating: 0, count: n)
        for (k, r) in A.enumerated() { for i in 0..<n { v[i] += r[i] * y[k]; for j in 0..<n { M[i][j] += r[i] * r[j] } } }
        return gaussSolve(M, v)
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
}

extension PlateSolver {
    /// Build a PlateSolution (with star/catalogue pairs) from an existing WCS — e.g. the Seestar's own solve.
    public static func solution(for image: Image, wcs: WCS) -> PlateSolution? {
        guard Catalogs.shared.hasStarCatalog else { return nil }
        let lum = image.channels == 3 ? image.luminance() : image
        let stars = StarDetector.detect(lum, sigma: 6, maxStars: 1500).stars
        let cx = Double(image.width) / 2, cy = Double(image.height) / 2
        let center = wcs.pixelToSky(cx, cy)
        let fov = Double(max(image.width, image.height)) * wcs.pixelScale / 3600
        let cat = Catalogs.shared.stars(near: center, radius: fov * 0.75, maxMagnitude: 13, limit: 2000)
        let pts = stars.map { ($0.x, $0.y) }
        let pairs = associate(stars: pts, catalog: cat, wcs: wcs, radiusPx: 3)
        guard pairs.count >= 5 else { return nil }
        var se = 0.0
        for (i, j) in pairs { let d = wcs.pixelToSky(pts[i].0, pts[i].1).separation(SkyCoord(ra: cat[j].ra, dec: cat[j].dec)) * 3600; se += d * d }
        return PlateSolution(wcs: wcs, matchedStars: pairs.count, rmsArcsec: sqrt(se / Double(pairs.count)), pixelScale: wcs.pixelScale,
                             center: center, rotation: wcs.rotation, pairs: pairs.map { (stars[$0.0], cat[$0.1]) })
    }
}
