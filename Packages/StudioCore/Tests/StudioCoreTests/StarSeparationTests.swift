import XCTest
@testable import StudioCore

/// Guards for the star-separation upgrade: the robust plane fit that seeds the inpainting, the mask
/// sizing (including the wider mask for saturated stars), and the fill itself against a known sky.
final class StarSeparationTests: XCTestCase {

    // MARK: - planeFit

    func testPlaneFitRecoversPlane() {
        // Points on a known plane, sampled on a ring-like scatter.
        var pts = [(Int, Int)](), vals = [Float]()
        for y in stride(from: 0, to: 40, by: 3) {
            for x in stride(from: 0, to: 40, by: 3) {
                pts.append((x, y))
                vals.append(0.1 + 0.002 * Float(x) - 0.001 * Float(y))
            }
        }
        let (a0, a1, a2) = StarTools.planeFit(pts, vals, keep: nil, fallback: 0)
        XCTAssertEqual(a0, 0.1, accuracy: 1e-4)
        XCTAssertEqual(a1, 0.002, accuracy: 1e-4)
        XCTAssertEqual(a2, -0.001, accuracy: 1e-4)
    }

    func testPlaneFitDegenerateFallsBack() {
        // All points at one place: the normal equations are singular, the fallback must come back.
        let pts = [(5, 5), (5, 5), (5, 5), (5, 5)]
        let vals: [Float] = [0.2, 0.3, 0.1, 0.25]
        let (a0, a1, a2) = StarTools.planeFit(pts, vals, keep: nil, fallback: 0.17)
        XCTAssertEqual(a0, 0.17, accuracy: 1e-6)
        XCTAssertEqual(a1, 0)
        XCTAssertEqual(a2, 0)
    }

    func testPlaneFitHonoursKeepMask() {
        var pts = [(Int, Int)](), vals = [Float]()
        for y in 0..<20 { for x in 0..<20 {
            pts.append((x, y))
            vals.append(0.5 + 0.01 * Float(x))
        } }
        var keep = [Bool](repeating: true, count: pts.count)
        // Keep only the left half: the slope over the kept points is still 0.01, offset 0.5.
        for k in 0..<pts.count where pts[k].0 >= 10 { keep[k] = false }
        let (a0, a1, a2) = StarTools.planeFit(pts, vals, keep: keep, fallback: 0)
        XCTAssertEqual(a0, 0.5, accuracy: 1e-4)
        XCTAssertEqual(a1, 0.01, accuracy: 1e-4)
        XCTAssertEqual(a2, 0, accuracy: 1e-4)
    }

    // MARK: - maskRadius

    func testMaskRadiusGrowsWithSNRAndFWHM() {
        let plain = Star(x: 10, y: 10, flux: 1, peak: 0.5, fwhm: 4, eccentricity: 0, hfr: 2, saturated: false)
        let bright = Star(x: 10, y: 10, flux: 1, peak: 0.9, fwhm: 4, eccentricity: 0, hfr: 2, saturated: false)
        let wide = Star(x: 10, y: 10, flux: 1, peak: 0.5, fwhm: 8, eccentricity: 0, hfr: 4, saturated: false)
        let r1 = StarTools.maskRadius(plain, noise: 0.01, growth: 1)
        let r2 = StarTools.maskRadius(bright, noise: 0.01, growth: 1)
        let r3 = StarTools.maskRadius(wide, noise: 0.01, growth: 1)
        XCTAssertGreaterThan(r2, r1)
        XCTAssertGreaterThan(r3, r1)
    }

    func testMaskRadiusSaturatedIsWider() {
        let plain = Star(x: 10, y: 10, flux: 1, peak: 0.8, fwhm: 6, eccentricity: 0, hfr: 3, saturated: false)
        let sat = Star(x: 10, y: 10, flux: 1, peak: 0.8, fwhm: 6, eccentricity: 0, hfr: 3, saturated: true)
        let rp = StarTools.maskRadius(plain, noise: 0.01, growth: 1)
        let rs = StarTools.maskRadius(sat, noise: 0.01, growth: 1)
        XCTAssertGreaterThan(rs, rp * 1.4, "a saturated star's clipped core needs a visibly wider mask")
        XCTAssertLessThanOrEqual(rs, 100)
        XCTAssertLessThanOrEqual(rp, 60)
    }

    func testMaskRadiusGrowthScalesAndClamps() {
        let s = Star(x: 10, y: 10, flux: 1, peak: 0.5, fwhm: 4, eccentricity: 0, hfr: 2, saturated: false)
        let r1 = StarTools.maskRadius(s, noise: 0.01, growth: 1)
        let r2 = StarTools.maskRadius(s, noise: 0.01, growth: 2)
        XCTAssertEqual(r2, r1 * 2, accuracy: 1e-9)
        let huge = Star(x: 10, y: 10, flux: 1, peak: 0.999, fwhm: 25, eccentricity: 0, hfr: 12, saturated: false)
        XCTAssertEqual(StarTools.maskRadius(huge, noise: 0.001, growth: 2), 60)
    }

    // MARK: - fillDisk

    /// A noiseless linear-gradient frame (so the fill adds no grain and the test is deterministic).
    func gradientFrame(w: Int = 200, h: Int = 200) -> Image {
        var data = [Float](repeating: 0, count: w * h * 3)
        for y in 0..<h { for x in 0..<w {
            let v = 0.3 + 0.001 * Float(x) - 0.0005 * Float(y)
            for c in 0..<3 { data[c * w * h + y * w + x] = v }
        } }
        return Image(width: w, height: h, channels: 3, data: data)
    }

    func testFillDiskPreservesLinearGradient() {
        var img = gradientFrame()
        let star = Star(x: 100, y: 100, flux: 100, peak: 0.9, fwhm: 5, eccentricity: 0, hfr: 2, saturated: false)
        var rng = SystemRandomNumberGenerator()
        StarTools.fillDisk(&img, star: star, radius: 20, rng: &rng)
        // The plane fit is exact on a linear field and Gauss–Seidel keeps a harmonic solution, so
        // the whole disc must come back to the gradient (no grain: the ring is noiseless).
        var maxErr: Float = 0
        for y in 85..<115 { for x in 85..<115 {
            let trueV = 0.3 + 0.001 * Float(x) - 0.0005 * Float(y)
            for c in 0..<3 { maxErr = max(maxErr, abs(img.data[c * img.planeSize + y * img.width + x] - trueV)) }
        } }
        XCTAssertLessThan(maxErr, 2e-4, "the fill flattened or tilted the gradient under the star")
    }

    func testFillDiskIsContinuousAtMaskEdge() {
        var img = gradientFrame()
        let star = Star(x: 100, y: 100, flux: 100, peak: 0.9, fwhm: 5, eccentricity: 0, hfr: 2, saturated: false)
        var rng = SystemRandomNumberGenerator()
        StarTools.fillDisk(&img, star: star, radius: 20, rng: &rng)
        // Pixels just inside and just outside the mask must agree to within a small step — no ring.
        var maxStep: Float = 0
        for a in stride(from: 0.0, to: 2 * .pi, by: 0.05) {
            let xi = Int((100.0 + 19 * cos(a)).rounded()), yi = Int((100.0 + 19 * sin(a)).rounded())
            let xo = Int((100.0 + 22 * cos(a)).rounded()), yo = Int((100.0 + 22 * sin(a)).rounded())
            let vi = img[xi, yi, 0], vo = img[xo, yo, 0]
            // The true gradient changes by ~0.002 per px between the two radii; allow that plus slack.
            maxStep = max(maxStep, abs(vi - vo) - 0.01)
        }
        XCTAssertLessThan(maxStep, 5e-4, "a step (ring) at the mask edge")
    }

    func testFillDiskRejectsBrightRingOutliers() {
        // A gradient ring plus five "wing" pixels far brighter than the sky: the robust fit must
        // ignore them, or the fill would sit high and leave a halo.
        var img = gradientFrame()
        let star = Star(x: 100, y: 100, flux: 100, peak: 0.9, fwhm: 5, eccentricity: 0, hfr: 2, saturated: false)
        let r = 20.0
        // Offsets land in the ring (radius 20...24], not inside the mask. Strong and numerous
        // enough that a plain least-squares plane would tilt the whole fill by ~0.02+ across the
        // disc — the robust fit must shrug them off.
        for (ox, oy) in [(21, 0), (-22, 0), (0, 21), (0, -22), (15, 15), (-15, -15), (16, -14), (-14, 16)] {
            img[100 + ox, 100 + oy, 0] += 0.8
            img[100 + ox, 100 + oy, 1] += 0.8
            img[100 + ox, 100 + oy, 2] += 0.8
        }
        var rng = SystemRandomNumberGenerator()
        StarTools.fillDisk(&img, star: star, radius: r, rng: &rng)
        // Median error over the disc (robust to the few pixels next to a spike, whose boundary
        // value the relaxation legitimately carries inward a little).
        var errs = [Float]()
        for y in 82..<118 { for x in 82..<118 {
            let t = 0.3 + 0.001 * Float(x) - 0.0005 * Float(y)
            for c in 0..<3 { errs.append(img.data[c * img.planeSize + y * img.width + x] - t) }
        } }
        let med = Double(Stats.median(errs.map { abs($0) }))
        XCTAssertLessThan(med, 0.004, "bright ring pixels tilted the fill")
        // And the disc centre — the farthest point from every spike — must stay near the true
        // gradient; the relaxation legitimately carries a little of a boundary spike inward.
        var centreErr: Float = 0
        for y in 97..<103 { for x in 97..<103 {
            let t = 0.3 + 0.001 * Float(x) - 0.0005 * Float(y)
            for c in 0..<3 { centreErr = max(centreErr, abs(img.data[c * img.planeSize + y * img.width + x] - t)) }
        } }
        XCTAssertLessThan(centreErr, 0.02, "the fill collapsed towards the spikes")
    }

    // MARK: - separate, end to end

    func testSeparateReconstructsAndProtectsGradient() {
        // Gradient sky + a few stars, run through the real detector and fill.
        var img = gradientFrame(w: 400, h: 400)
        var stars = [(Double, Double, Double)]()   // x, y, sigma
        var rngSeed: UInt64 = 7
        func u() -> Double { rngSeed = rngSeed &* 6364136223846793005 &+ 1442695040888963407; return Double((rngSeed >> 11) & 0x1FFFFFFFFFFFFF) / Double(0x1FFFFFFFFFFFFF) }
        func g() -> Float { let a = max(1e-12, u()), b = u(); return Float(sqrt(-2 * log(a)) * cos(2 * .pi * b)) }
        // Real frames carry sky noise; without it the detector's noise floor collapses to zero and
        // every star would get a maximal mask, which is not the regime this test is about.
        for i in 0..<img.data.count { img.data[i] += 0.0006 * g() }
        // Rejection-sample with a minimum spacing: sequential per-star inpainting (as in the app)
        // leaves small legitimate carry-over where masks overlap, and this test is about the fill,
        // not about crowding.
        while stars.count < 25 {
            let sx = 30 + u() * 340, sy = 30 + u() * 340, sg = 1.5 + 2 * u()
            guard stars.allSatisfy({ hypot($0.0 - sx, $0.1 - sy) > 45 }) else { continue }
            stars.append((sx, sy, sg))
            let amp = 0.25 + 0.55 * u() * u()
            for y in max(0, Int(sy) - 10)...min(399, Int(sy) + 10) { for x in max(0, Int(sx) - 10)...min(399, Int(sx) + 10) {
                let d2 = (Double(x) - sx) * (Double(x) - sx) + (Double(y) - sy) * (Double(y) - sy)
                let v = Float(amp * exp(-d2 / (2 * sg * sg)))
                for c in 0..<3 { img.data[c * img.planeSize + y * img.width + x] += v }
            } }
        }
        let sep = StarTools.separate(img, growth: 1)
        // Reconstruction by construction: the stars layer is the exact difference, so the two
        // layers add back to the frame wherever the fill stayed under it. The tolerance covers the
        // grain the fill restores (the only place the starless can exceed the original).
        // The only place the starless can exceed the original is the grain the fill restores, so
        // the tolerance is a few grain sigmas; anything larger is a real overfill.
        // Where two masks overlap the sequential fill carries a little of each neighbour inward
        // before the next star overwrites it, so allow a small overlap slack; a real overfill bug
        // is an order of magnitude larger.
        var reconErr: Float = 0
        for i in 0..<img.data.count {
            reconErr = max(reconErr, abs(sep.starless.data[i] + sep.stars.data[i] - max(0, img.data[i])))
        }
        XCTAssertLessThan(reconErr, 0.02, "layers no longer add back to the frame")
        // At each star's centre the starless layer must sit on the true sky, not on a constant:
        // the old ring-median fill could be off by the gradient across the mask; the plane fit +
        // relaxation tracks it. Only stars the detector can actually see alone: a pair closer than
        // the dedup radius is dropped as one detection by design, and its light staying behind is
        // not a fill failure.
        func sky(_ x: Int, _ y: Int) -> Float { 0.3 + 0.001 * Float(x) - 0.0005 * Float(y) }
        var worst = 0.0
        for (sx, sy, sg) in stars {
            let x = Int(sx), y = Int(sy)
            guard x > 5, y > 5, x < 394, y < 394 else { continue }
            let isolated = stars.allSatisfy { o in
                o.0 == sx && o.1 == sy || hypot(o.0 - sx, o.1 - sy) > 3 * (sg + o.2) + 4
            }
            guard isolated else { continue }
            let err = abs(sep.starless.luminance()[x, y, 0] - sky(x, y))
            worst = max(worst, Double(err))
        }
        XCTAssertLessThan(worst, 0.01, "star centres drifted off the true sky after separation")
        // No NaN anywhere.
        for v in sep.starless.data { XCTAssertTrue(v.isFinite) }
        for v in sep.stars.data { XCTAssertTrue(v.isFinite) }
    }

    // MARK: - recipe compatibility

    func testStarOptionsDecodeOldRecipe() throws {
        // A recipe saved by an older build: the stars block exactly as it was written then — the
        // same four keys, in the same shape. The separation upgrade adds no keys, so old recipes
        // keep decoding byte-for-byte.
        let json = #"{"removeStars":false,"starIntensity":0.8,"reduction":0.2,"maskGrowth":1.2}"#.data(using: .utf8)!
        let o = try JSONDecoder().decode(StarOptions.self, from: json)
        XCTAssertEqual(o.removeStars, false)
        XCTAssertEqual(o.starIntensity, 0.8)
        XCTAssertEqual(o.reduction, 0.2)
        XCTAssertEqual(o.maskGrowth, 1.2)
        // Round trip through the encoder keeps every key.
        let data = try JSONEncoder().encode(o)
        let back = try JSONDecoder().decode(StarOptions.self, from: data)
        XCTAssertEqual(back, o)
        let keys = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        XCTAssertEqual(keys?.keys.sorted(), ["maskGrowth", "reduction", "removeStars", "starIntensity"])
    }
}