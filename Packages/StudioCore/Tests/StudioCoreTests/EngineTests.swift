import XCTest
@testable import StudioCore

/// Synthetic star field with known truth.
func starField(width: Int = 800, height: Int = 600, stars: [(Double, Double, Double)], noise: Float = 0.002, seed: UInt64 = 1) -> Image {
    var img = Image(width: width, height: height, channels: 1, fill: 0.05)
    var rng = SplitMix(seed: seed)
    for i in 0..<img.data.count { img.data[i] += noise * rng.gauss() }
    let sigma = 1.6
    for (sx, sy, amp) in stars {
        for y in max(0, Int(sy) - 8)...min(height - 1, Int(sy) + 8) {
            for x in max(0, Int(sx) - 8)...min(width - 1, Int(sx) + 8) {
                let d2 = (Double(x) - sx) * (Double(x) - sx) + (Double(y) - sy) * (Double(y) - sy)
                img.data[y * width + x] += Float(amp * exp(-d2 / (2 * sigma * sigma)))
            }
        }
    }
    return img
}

struct SplitMix {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
    mutating func uniform() -> Double { Double(next() >> 11) / Double(1 << 53) }
    mutating func gauss() -> Float {
        let u = max(1e-12, uniform()), v = uniform()
        return Float(sqrt(-2 * log(u)) * cos(2 * .pi * v))
    }
}

func randomStars(_ n: Int, width: Double, height: Double, seed: UInt64) -> [(Double, Double, Double)] {
    var r = SplitMix(seed: seed)
    return (0..<n).map { _ in (20 + r.uniform() * (width - 40), 20 + r.uniform() * (height - 40), 0.05 + 0.6 * pow(r.uniform(), 2)) }
}

final class EngineTests: XCTestCase {
    func testFITSRoundTrip() throws {
        var img = Image(width: 37, height: 23, channels: 3)
        for i in 0..<img.data.count { img.data[i] = Float(i % 1000) / 999 }
        var h = FITSHeader(); h.setString("OBJECT", "M 42"); h.set("EXPTIME", 10.0)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rt.fits")
        try FITS.write(img, header: h, to: url)
        let (back, h2) = try FITS.read(url)
        XCTAssertEqual(back.data, img.data)
        XCTAssertEqual(h2.object, "M 42")
        XCTAssertEqual(h2.exposure, 10)
        try FITS.write(img, header: h, to: url, depth: .uint16)
        let (b16, _) = try FITS.read(url)
        for i in 0..<img.data.count { XCTAssertEqual(b16.data[i], img.data[i], accuracy: 1 / 65535) }
    }

    func testRegistrationRecoversRotationAndShift() {
        let truthStars = randomStars(250, width: 800, height: 600, seed: 7)
        let ref = starField(stars: truthStars, seed: 1)
        // Moved frame: rotate 0.7° about the centre and shift (12.3, -7.8).
        let t = Affine(a: cos(0.7 * .pi / 180), b: -sin(0.7 * .pi / 180), c: 0, d: sin(0.7 * .pi / 180), e: cos(0.7 * .pi / 180), f: 0)
        let center = Affine(a: 1, b: 0, c: 400, d: 0, e: 1, f: 300).compose(t).compose(Affine(a: 1, b: 0, c: -400, d: 0, e: 1, f: -300))
        let moved = center.compose(Affine(a: 1, b: 0, c: 12.3, d: 0, e: 1, f: -7.8))
        let movedStars = truthStars.map { s -> (Double, Double, Double) in let (x, y) = moved.apply(s.0, s.1); return (x, y, s.2) }
        let frame = starField(stars: movedStars, seed: 2)
        let a = StarDetector.detect(ref).stars, b = StarDetector.detect(frame).stars
        guard let m = StarMatcher.match(from: b.map { ($0.x, $0.y) }, to: a.map { ($0.x, $0.y) }) else { return XCTFail("no match") }
        // Expected: frame → ref is the inverse of `moved`.
        let inv = moved.inverse
        var worst = 0.0
        for (x, y) in [(50.0, 50.0), (750, 50), (400, 300), (50, 550), (750, 550)] {
            let (ex, ey) = inv.apply(x, y), (gx, gy) = m.transform.apply(x, y)
            worst = max(worst, hypot(ex - gx, ey - gy))
        }
        XCTAssertLessThan(worst, 0.05, "registration error \(worst) px")
    }

    func testSigmaClippingRemovesSatelliteTrail() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("clip-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var inputs = [NormalizedInput]()
        for k in 0..<12 {
            var img = Image(width: 64, height: 64, channels: 1, fill: 0.1)
            var r = SplitMix(seed: UInt64(k + 10))
            for i in 0..<img.data.count { img.data[i] += 0.005 * r.gauss() }
            if k == 3 { for x in 0..<64 { img.data[32 * 64 + x] = 0.9 } }   // trail in one frame
            let cf = try CachedFrame.write(img, to: dir.appendingPathComponent("\(k).f16"))
            inputs.append(NormalizedInput(frame: cf, offset: [0], scale: 1, target: [0], weight: 1))
        }
        var o = IntegrationOptions(); o.rejection = .winsorized
        let r = try Integrator.integrate(inputs, options: o)
        for x in 0..<64 { XCTAssertEqual(r.image.data[32 * 64 + x], 0.1, accuracy: 0.01) }
        XCTAssertGreaterThan(r.rejectedHigh.data[32 * 64 + 10], 0)
    }

    func testCosmeticCorrectionFixesHotPixelButKeepsStar() {
        var img = starField(width: 200, height: 200, stars: [(100.3, 100.7, 0.5)], noise: 0.001)
        img.data[50 * 200 + 50] = 0.9
        Calibrator.cosmetic(&img, pattern: BayerPattern("GRBG"), sigma: 6)
        XCTAssertLessThan(img.data[50 * 200 + 50], 0.1)
        XCTAssertGreaterThan(img.data[100 * 200 + 100], 0.3)
    }

    func testWCSRoundTrip() {
        var w = WCS(crval: SkyCoord(ra: 83.82, dec: -5.39), crpix1: 1080.5, crpix2: 1920.5,
                    cd: [-0.00062 * cos(0.4), 0.00062 * sin(0.4), 0.00062 * sin(0.4), 0.00062 * cos(0.4)])
        w.sipOrder = 2; w.sipA = ["2_0": 1e-7, "0_2": -5e-8]; w.sipB = ["1_1": 2e-7]
        for (x, y) in [(0.0, 0.0), (2159, 3839), (1000, 200), (1500, 3000)] {
            let s = w.pixelToSky(x, y)
            let p = w.skyToPixel(s)!
            XCTAssertEqual(p.0, x, accuracy: 0.01); XCTAssertEqual(p.1, y, accuracy: 0.01)
        }
    }

    func testDebayerUniformField() {
        var cfa = Image(width: 16, height: 16, channels: 1)
        let pat = BayerPattern("GRBG")
        for y in 0..<16 { for x in 0..<16 { cfa.data[y * 16 + x] = [0.6, 0.4, 0.2][pat.color(x, y)] } }
        let rgb = GPU.shared.debayer(cfa, pattern: "GRBG")
        for c in 0..<3 { XCTAssertEqual(rgb[8, 8, c], [0.6, 0.4, 0.2][c], accuracy: 1e-4) }
    }

    func testCatalogueAndSolverOnSyntheticField() throws {
        try XCTSkipUnless(Catalogs.shared.hasStarCatalog)
        let center = SkyCoord(ra: 83.82, dec: -5.39)
        let scale = 2.3 / 3600
        let w = WCS(crval: center, crpix1: 400.5, crpix2: 300.5, cd: [-scale * cos(0.3), scale * sin(0.3), scale * sin(0.3), scale * cos(0.3)])
        let cat = Catalogs.shared.stars(near: center, radius: 0.5, maxMagnitude: 12)
        let stars = cat.compactMap { s -> (Double, Double, Double)? in
            guard let (x, y) = w.skyToPixel(SkyCoord(ra: s.ra, dec: s.dec)), x > 10, y > 10, x < 790, y < 590 else { return nil }
            return (x, y, min(0.8, 0.03 * pow(2.512, 11.5 - s.vt)))
        }
        let img = starField(stars: stars, seed: 3)
        var h = FITSHeader(); h.set("RA", 83.6); h.set("DEC", -5.2); h.set("FOCALLEN", 260.0); h.set("XPIXSZ", 2.9)
        let sol = try PlateSolver.solve(img, hint: h)
        XCTAssertLessThan(sol.center.separation(w.pixelToSky(400, 300)) * 3600, 3)
        XCTAssertEqual(sol.pixelScale, 2.3, accuracy: 0.02)
    }

    /// A frame whose area is much smaller than the catalogue query circle, with the header's implied
    /// scale off by the framing zoom: out-of-frame catalogue stars have no image counterpart and used to
    /// swamp the pattern vote, and the assumed scale was trusted too tightly.
    func testSolverMatchesSmallFrameWhenAssumedScaleIsOffByZoom() throws {
        try XCTSkipUnless(Catalogs.shared.hasStarCatalog)
        let center = SkyCoord(ra: 303.0232, dec: 38.3547)          // catalog-dense area
        let trueScale = 1.8 / 3600                                 // header below implies 2.30
        let iw = 1200, ih = 900
        let wcs = WCS(crval: center, crpix1: Double(iw) / 2 + 0.5, crpix2: Double(ih) / 2 + 0.5,
                      cd: [-trueScale, 0, 0, trueScale])
        let cat = Catalogs.shared.stars(near: center, radius: hypot(Double(iw), Double(ih)) * 2.3006 / 3600, maxMagnitude: 12.5, limit: 1500)
        let stars = cat.compactMap { s -> (Double, Double, Double)? in
            guard let (x, y) = wcs.skyToPixel(SkyCoord(ra: s.ra, dec: s.dec)), x > 10, y > 10, x < Double(iw) - 10, y < Double(ih) - 10 else { return nil }
            return (x, y, min(0.8, 0.03 * pow(2.512, 11.5 - s.vt)))
        }
        try XCTSkipIf(stars.count < 20, "not enough in-frame stars for pattern matching")
        let img = starField(width: iw, height: ih, stars: stars, seed: 7)
        var h = FITSHeader(); h.set("RA", center.ra); h.set("DEC", center.dec); h.set("FOCALLEN", 260.0); h.set("XPIXSZ", 2.9)
        let sol = try PlateSolver.solve(img, hint: h)
        XCTAssertLessThan(sol.center.separation(center) * 3600, 5, "centre should match the synthetic field")
        // The scale is recovered from the pattern, not taken from the header.
        XCTAssertEqual(sol.pixelScale, 1.8, accuracy: 0.15, "solver should report the true scale")
        XCTAssertGreaterThanOrEqual(sol.pairs.count, 20)
    }
}
