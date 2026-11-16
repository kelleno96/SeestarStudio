import XCTest
@testable import StudioCore

final class PipelineTests: XCTestCase {
    func maxDelta(_ a: Image, _ b: Image) -> Float {
        var mx: Float = 0
        for (x, y) in zip(a.data, b.data) { mx = max(mx, abs(x - y)) }
        return mx
    }

    /// A large bright mass is compressed; an isolated star with the same peak value is not, because its
    /// neighbourhood is sky. Point sources are preserved by construction.
    func testLocalToneMapCompressesBrightMassesButNotStars() {
        let w = 200, h = 200
        var img = Image(width: w, height: h, channels: 3, fill: 0.10)
        for y in 0..<h { for x in 0..<w {
            var v = 0.10
            if hypot(Double(x) - 140, Double(y) - 140) < 45 { v = 0.70 }              // extended mass (≈16% of the frame)
            let d2 = Double(x - 30) * Double(x - 30) + Double(y - 30) * Double(y - 30)
            v += 0.60 * exp(-d2 / (2 * 2 * 2))                                        // isolated star, same peak
            for c in 0..<3 { img.data[c * w * h + y * w + x] = Float(v) }
        } }
        var o = ToneMapOptions(); o.amount = 0.6; o.scale = 0.15
        let (out, report) = ToneMap.run(img, o)
        XCTAssertLessThan(out[140, 140, 0], img[140, 140, 0] * 0.6, "extended mass should be compressed")
        XCTAssertLessThan(abs(out[30, 30, 0] - img[30, 30, 0]), 0.01, "isolated star should be untouched")
        XCTAssertTrue(report.contains("reduced"), report)

        var off = ToneMapOptions(); off.amount = 0
        XCTAssertEqual(ToneMap.run(img, off).report, "off")
        XCTAssertEqual(ToneMap.run(img, off).image.data, img.data)
    }

    /// A frame that is mostly bright still has its dark sky recognised, so the knee stays below the mass.
    func testLocalToneMapFindsTheSkyEvenWhenBrightAreasDominate() {
        let w = 100, h = 100
        var img = Image(width: w, height: h, channels: 1, fill: 0.12)
        for i in 0..<img.planeSize { img.data[i] = 0.12 + (i % 4 == 0 ? 0 : 0.68) }   // 75% bright
        var o = ToneMapOptions(); o.amount = 0.5; o.scale = 0.1
        let (out, report) = ToneMap.run(img, o)
        XCTAssertFalse(report.contains("nothing above"), report)
        XCTAssertLessThan(out[1, 1, 0], img[1, 1, 0], "bright pixels should be pulled down")
    }

    /// White balance has to reach the output: with a linked stretch it does, and these tests guard that.
    /// (Unlinked auto-STF re-normalises each channel to its own background median, which is why colour
    /// calibration defaults to linked — see the comment in StretchOptions.)
    func testColourCalibrationReachesTheOutputUnderALinkedStretch() {
        let stars = randomStars(120, width: 800, height: 600, seed: 11)
        let mono = starField(width: 800, height: 600, stars: stars, noise: 0.002, seed: 4)
        let gains: [Float] = [1.5, 1.0, 0.75]                       // a red cast, as from light pollution
        let cast = Image(width: mono.width, height: mono.height, channels: 3,
                         data: (0..<3).flatMap { c in mono.data.map { $0 * gains[c] } })

        func render(_ mutate: (inout EditRecipe) -> Void) -> (Image, [Float]) {
            let p = StudioPipeline(source: cast, header: FITSHeader(), solution: nil, scale: 1)
            var r = EditRecipe(); r.denoiseEnabled = false; r.toneMap.amount = 0; mutate(&r)
            return (p.render(r), p.report.colorFactors ?? [])
        }
        func ratios(_ f: [Float]) -> [Float] { let m = f.min() ?? 1; return f.map { $0 / m } }

        let linked = render({ $0.stretch.linked = true })
        XCTAssertEqual(linked.1.count, 3, "expected star-based white balance factors")
        // The fit must invert the cast: relative factors ∝ 1/gains.
        let want = ratios(gains.map { 1 / $0 })
        for c in 0..<3 { XCTAssertEqual(ratios(linked.1)[c], want[c], accuracy: 0.15, "factors \(linked.1) vs cast \(want)") }

        var rOff = EditRecipe(); rOff.denoiseEnabled = false; rOff.toneMap.amount = 0; rOff.colorEnabled = false
        let withoutColour = StudioPipeline(source: cast, header: FITSHeader(), solution: nil, scale: 1).render(rOff)
        XCTAssertGreaterThan(maxDelta(linked.0, withoutColour), 0.02, "colour calibration must be visible under a linked stretch")
    }

    /// A changed local-tone-map setting must invalidate the cache for every stage after it.
    func testToneMapOptionsInvalidateLaterStageKeys() {
        var r = EditRecipe()
        let before = r.key(through: EditRecipe.Stage.tone)
        r.toneMap.amount = 0.7
        XCTAssertNotEqual(r.key(through: EditRecipe.Stage.tone), before)
        XCTAssertNotEqual(r.key(through: EditRecipe.Stage.detail), before)
    }

    /// The report must name the real reason for falling back to average-star colour: too few usable
    /// catalogue stars is not the same as no plate solution.
    func testColourMethodNamesTheActualReasonForTheFallback() throws {
        let mono = starField(width: 400, height: 300, stars: randomStars(60, width: 400, height: 300, seed: 5), noise: 0.002, seed: 8)
        // Colour calibration needs three channels; identical planes keep the ratios at 1 so only the
        // branch reporting matters here.
        let img = Image(width: mono.width, height: mono.height, channels: 3, data: (0..<3).flatMap { _ in mono.data })
        let det = StarDetector.detect(img, sigma: 8, maxStars: 400).stars
        try XCTSkipIf(det.count < 12, "not enough measurable stars")
        let c = SkyCoord(ra: 12, dec: 20)
        let wcs = WCS(crval: c, crpix1: 200.5, crpix2: 150.5, cd: [-1, 0, 0, 1])
        var sol = PlateSolution(wcs: wcs, matchedStars: 3, rmsArcsec: 1, pixelScale: 2.3, center: c, rotation: 0,
                                pairs: det.prefix(3).map { (star: $0, catalog: CatalogStar(ra: 12, dec: 20, vt: 9, bt: 10, hip: 1)) })
        let solved = ColorCalibration.calibrate(img, mode: .photometric, solution: sol)
        XCTAssertTrue(solved.method.contains("Plate solved"), solved.method)
        XCTAssertFalse(solved.method.contains("No plate solution"), solved.method)

        let unsolved = ColorCalibration.calibrate(img, mode: .photometric, solution: nil)
        XCTAssertTrue(unsolved.method.contains("No plate solution"), unsolved.method)
    }
}
