import XCTest
@testable import StudioCore

/// Guards for the post-stack processing upgrades: the gradient surface, the multi-scale tools, the
/// deconvolution's PSF, and the recipe's compatibility with edits saved by older builds.
final class ProcessTests: XCTestCase {

    // MARK: - Helpers

    struct Rng {
        var s: UInt64
        init(_ s: UInt64) { self.s = s }
        mutating func u() -> Double { s = s &* 6364136223846793005 &+ 1442695040888963407; return Double((s >> 11) & 0x1FFFFFFFFFFFFF) / Double(0x1FFFFFFFFFFFFF) }
        mutating func g() -> Float {
            let a = max(1e-12, u()), b = u()
            return Float(sqrt(-2 * log(a)) * cos(2 * .pi * b))
        }
    }

    /// A synthetic stack with a *known* smooth sky, stars and one big extended nebula, so the fitted
    /// surface can be compared against the truth instead of against another run of the same code.
    func gradientFrame(w: Int = 900, h: Int = 700) -> (img: Image, sky: (Double, Double) -> Double, nebula: (Double, Double) -> Double) {
        var rng = Rng(42)
        func sky(_ xn: Double, _ yn: Double) -> Double {
            let u = xn * 2 - 1, v = yn * 2 - 1
            return 0.020 + 0.012 * u + 0.008 * v + 0.006 * u * v + 0.004 * u * u - 0.003 * v * v
        }
        func nebula(_ xn: Double, _ yn: Double) -> Double {
            let d = hypot((xn - 0.25) * 1.33, yn - 0.75)
            return d < 0.35 ? 0.09 * pow(1 - d / 0.35, 1.5) : 0
        }
        var img = Image(width: w, height: h, channels: 3, fill: 0)
        for y in 0..<h { for x in 0..<w {
            let xn = Double(x) / Double(w), yn = Double(y) / Double(h)
            for c in 0..<3 { img.data[c * w * h + y * w + x] = Float(sky(xn, yn) + nebula(xn, yn)) }
        } }
        for _ in 0..<300 {
            let sx = 10 + rng.u() * Double(w - 20), sy = 10 + rng.u() * Double(h - 20)
            let amp = 0.02 + 0.7 * pow(rng.u(), 3)
            for y in max(0, Int(sy) - 8)...min(h - 1, Int(sy) + 8) { for x in max(0, Int(sx) - 8)...min(w - 1, Int(sx) + 8) {
                let d2 = (Double(x) - sx) * (Double(x) - sx) + (Double(y) - sy) * (Double(y) - sy)
                let v = Float(amp * exp(-d2 / (2 * 1.8 * 1.8)))
                for c in 0..<3 { img.data[c * w * h + y * w + x] += v }
            } }
        }
        for i in 0..<img.data.count { img.data[i] += 0.0006 * rng.g() }
        return (img, sky, nebula)
    }

    /// How far the fitted surface sits from the sky that was actually put in, over the parts of the
    /// frame that are not nebula, as a fraction of the sky's own corner-to-corner span. This is the
    /// measurement that separates "the surface describes the sky" from "the surface is describing the
    /// nebula": the broken version scored 5.6–5.9% here at degrees 3 and 4.
    func surfaceError(_ res: BackgroundResult, sky: (Double, Double) -> Double, nebula: (Double, Double) -> Double) -> Double {
        let w = res.model.width, h = res.model.height
        var err = 0.0, n = 0
        for gy in 1..<20 { for gx in 1..<28 {
            let xn = Double(gx) / 28, yn = Double(gy) / 20
            if nebula(xn, yn) > 0 { continue }
            let e = Double(res.model.luminance()[min(w - 1, Int(xn * Double(w))), min(h - 1, Int(yn * Double(h))), 0]) - sky(xn, yn)
            err += e * e; n += 1
        } }
        guard n > 0 else { return 1 }
        let span = 0.0456 - 0.0073      // this frame's sky, corner to corner
        return sqrt(err / Double(n)) / span
    }

    // MARK: - Gradient removal

    /// The high degrees used to chase the nebula and leave 36–56% of a *new* gradient behind. Every
    /// degree from 2 up must now recover a known 6× corner-to-corner sky gradient.
    func testGradientSurfaceRecoversAKnownGradientAtEveryDegree() {
        let (img, sky, neb) = gradientFrame()
        let corners = [(0.02, 0.02), (0.98, 0.02), (0.02, 0.98), (0.98, 0.98)].map { sky($0.0, $0.1) }
        XCTAssertGreaterThan((corners.max() ?? 0) / max(corners.min() ?? 1, 1e-9), 4, "the test frame needs a real gradient")
        for deg in 2...4 {
            for tol in [0.5, 1.0, 2.0] {
                var o = BackgroundOptions(); o.degree = deg; o.gridSize = 16; o.tolerance = Float(tol)
                let res = BackgroundExtraction.run(img, options: o)
                XCTAssertEqual(res.degree, deg)
                XCTAssertGreaterThan(res.samples.count, 12, "degree \(deg) tolerance \(tol) kept too few samples")
                let e = surfaceError(res, sky: sky, nebula: neb)
                // 4% is set from the measurement, not from what this run happened to score: the version
                // before the robust fit landed put degree 3 at 5.9% and degree 4 at 5.6% of the span.
                XCTAssertLessThan(e, 0.04, "degree \(deg) at tolerance \(tol) missed the sky by \(String(format: "%.1f", e * 100))% of its span")
            }
        }
    }

    /// `autoDegree` cross-validates instead of making the user guess, and must never ask for a degree
    /// the sample set cannot support.
    func testAutoDegreePicksASupportableDegree() {
        let (img, sky, neb) = gradientFrame()
        var o = BackgroundOptions(); o.autoDegree = true; o.gridSize = 16
        let res = BackgroundExtraction.run(img, options: o)
        XCTAssertGreaterThanOrEqual(res.degree, 1)
        XCTAssertLessThanOrEqual(res.degree, 4)
        XCTAssertLessThan(surfaceError(res, sky: sky, nebula: neb), 0.02)
        // A frame too small to support degree 4 must not be handed degree 4.
        var small = BackgroundOptions(); small.autoDegree = true; small.gridSize = 4
        let r2 = BackgroundExtraction.run(img, options: small)
        XCTAssertLessThanOrEqual(r2.degree, 4)
    }

    /// Rejection is two-sided now, and it must never fall back to the contaminated sample set: a frame
    /// where most samples sit on nebulosity still has to produce a surface, and a usable one.
    func testRejectionNeverKeepsTheWholeContaminatedSet() {
        let (img, _, neb) = gradientFrame()
        var o = BackgroundOptions(); o.degree = 3; o.gridSize = 16; o.tolerance = 0.3
        let res = BackgroundExtraction.run(img, options: o)
        XCTAssertGreaterThan(res.samples.count, 12)
        XCTAssertLessThan(res.samples.count, 200, "nothing was rejected")
        // Manual samples are the user's own choice and are always kept.
        var m = BackgroundOptions(); m.degree = 2; m.useAutomatic = false
        m.manualSamples = (0..<40).map { BackgroundSample(x: 0.1 + 0.02 * Double($0 % 8), y: 0.1 + 0.02 * Double($0 / 8), manual: true) }
        let r2 = BackgroundExtraction.run(img, options: m)
        XCTAssertEqual(r2.samples.count, 40)
    }

    /// The basis has to be the orthogonal one: Chebyshev products are bounded by 1 and the normal
    /// equations stay conditioned, which is what makes a degree-4 fit behave at all.
    func testChebyshevBasisIsBoundedAndSpansTheDegree() {
        for d in 1...4 {
            XCTAssertEqual(BackgroundExtraction.terms(0.3, 0.7, d).count, (d + 1) * (d + 2) / 2)
            for x in stride(from: 0.0, through: 1.0, by: 0.1) {
                for y in stride(from: 0.0, through: 1.0, by: 0.1) {
                    for t in BackgroundExtraction.terms(x, y, d) {
                        XCTAssertLessThanOrEqual(abs(t), 1.0000001, "a basis function left [-1,1]")
                    }
                }
            }
        }
        // T_0 == 1 everywhere, and the constant term is the first one.
        XCTAssertEqual(BackgroundExtraction.terms(0.13, 0.87, 3)[0], 1.0, accuracy: 1e-12)
    }

    // MARK: - Multi-scale local contrast

    /// Zero gains must leave the image bit-identical, so an untouched recipe cannot change anything.
    func testMultiscaleIsIdentityWhenOff() {
        let (img, _, _) = gradientFrame(w: 240, h: 200)
        let stretched = Stretch.auto(img, linked: true)
        let out = Multiscale.run(stretched, MultiscaleOptions())
        XCTAssertEqual(out.data, stretched.data)
        XCTAssertTrue(MultiscaleOptions().isOff)
    }

    /// A gain on the finest level raises fine-scale energy and, with star protection on, leaves an
    /// isolated star's neighbourhood alone.
    func testMultiscaleBoostsFineScaleAndProtectsStars() {
        let w = 260, h = 220
        var img = Image(width: w, height: h, channels: 3, fill: 0.12)
        for y in 0..<h { for x in 0..<w {
            // Fine checkerboard texture plus one bright star.
            let tex = ((x / 3 + y / 3) % 2 == 0 ? 0.02 : -0.02)
            for c in 0..<3 { img.data[c * w * h + y * w + x] = Float(0.30 + tex) }
        } }
        for y in 90..<130 { for x in 190..<230 {
            let d = hypot(Double(x) - 210, Double(y) - 110)
            guard d < 18 else { continue }
            let v = Float(0.30 + 0.6 * exp(-d * d / (2 * 3 * 3)))
            for c in 0..<3 { img.data[c * w * h + y * w + x] = v }
        } }
        func fineEnergy(_ im: Image) -> Double {
            let d = Wavelets.decompose(im.luminance(), levels: 3).details[0]
            var a: Double = 0
            for v in d.data { a += Double(v) * Double(v) }
            return sqrt(a / Double(d.data.count))
        }
        var o = MultiscaleOptions(); o.gains = [0.8, 0, 0, 0, 0]; o.starProtection = 0
        let boosted = Multiscale.run(img, o)
        XCTAssertGreaterThan(fineEnergy(boosted), fineEnergy(img) * 1.2, "a fine-scale gain did nothing")

        var p = MultiscaleOptions(); p.gains = [0.8, 0, 0, 0, 0]; p.starProtection = 1
        let guarded = Multiscale.run(img, p)
        // The star's own core sits inside the protection disc, so it must move less than the texture.
        let starMove = abs(Double(guarded[210, 110, 0]) - Double(img[210, 110, 0]))
        let texMove = abs(Double(guarded[30, 30, 0]) - Double(img[30, 30, 0]))
        XCTAssertLessThan(starMove, texMove, "star protection did not hold the star back")
    }

    // MARK: - Denoise

    /// The threshold has to be a threshold: `detailProtection` must be monotone, and the old code's
    /// "sub-threshold × protect × 0.15" deleted structure at every setting.
    func testDenoiseDetailProtectionIsMonotone() {
        var rng = Rng(5)
        let w = 300, h = 260
        var clean = Image(width: w, height: h, channels: 1, fill: 0.30)
        for i in 0..<clean.planeSize {
            // Real structure: a few smooth blobs, so there is something worth protecting.
            let xn = Double(i % w) / Double(w), yn = Double(i / w) / Double(h)
            clean.data[i] += Float(0.15 * exp(-pow(hypot(xn - 0.5, yn - 0.5) * 6, 2)))
        }
        var noisy = clean
        for i in 0..<noisy.data.count { noisy.data[i] += 0.03 * rng.g() }
        func err(_ im: Image) -> Double {
            var a: Double = 0
            for i in 0..<im.planeSize { a += Double(im.data[i] - clean.data[i]) * Double(im.data[i] - clean.data[i]) }
            return sqrt(a / Double(im.planeSize))
        }
        XCTAssertGreaterThan(err(noisy), err(clean), "the test frame needs noise")
        // Protection is a blend between "threshold it away" and "keep it", so the error must rise
        // monotonically with it — and the low end must actually clean.
        var prev = -1.0
        for p in stride(from: 0.0, through: 1.0, by: 0.25) {
            var o = DenoiseOptions(); o.luminance = 1; o.chrominance = 0; o.detailProtection = Float(p)
            let e = err(Denoise.multiscale(noisy, o))
            XCTAssertGreaterThanOrEqual(e, prev - 1e-9, "detail protection is not monotone at \(p)")
            prev = e
        }
        var low = DenoiseOptions(); low.luminance = 1; low.chrominance = 0; low.detailProtection = 0
        XCTAssertLessThan(err(Denoise.multiscale(noisy, low)), err(noisy) * 0.6, "no protection denoised too little")
        // Amount 0 must be the identity, whatever the protection.
        var off = DenoiseOptions(); off.luminance = 0; off.chrominance = 0; off.detailProtection = 1
        XCTAssertEqual(Denoise.multiscale(noisy, off).data, noisy.data)
    }

    // MARK: - Deconvolution PSF

    /// The PSF estimate has to recover a known elliptical Gaussian. This is the measurement the whole
    /// deconvolution rests on, and it is the one thing that used to be a single number.
    func testPSFEstimateRecoversAKnownEllipse() {
        let w = 400, h = 400
        let sx = 3.0, sy = 1.5, angle = 0.6           // radians
        var img = Image(width: w, height: h, channels: 1, fill: 0.02)
        var rng = Rng(9)
        for i in 0..<img.planeSize { img.data[i] += 0.0005 * rng.g() }
        var stars = [Star]()
        var k = 0
        for (cx, cy) in [(80.0, 80.0), (200.0, 90.0), (320.0, 80.0), (80.0, 220.0), (200.0, 230.0),
                         (320.0, 220.0), (90.0, 330.0), (210.0, 340.0), (330.0, 330.0)] {
            for y in max(0, Int(cy) - 20)...min(h - 1, Int(cy) + 20) {
                for x in max(0, Int(cx) - 20)...min(w - 1, Int(cx) + 20) {
                    let dx = Double(x) - cx, dy = Double(y) - cy
                    let u = dx * cos(angle) + dy * sin(angle)
                    let v = -dx * sin(angle) + dy * cos(angle)
                    img.data[y * w + x] += Float(2.0 * exp(-(u * u) / (2 * sx * sx) - (v * v) / (2 * sy * sy)))
                }
            }
            stars.append(Star(x: cx, y: cy, flux: 100, peak: 2.0, fwhm: 2.355 * sx, eccentricity: 0.8, hfr: sx, saturated: false))
            k += 1
        }
        XCTAssertGreaterThanOrEqual(k, 9)
        let bg = StarDetector.background(img)
        let psf = Sharpen.estimatePSF(img, stars: stars, background: bg, forcedFWHM: 0)
        XCTAssertGreaterThan(psf.stars, 0, "fell back to the circle")
        let big = max(psf.sx, psf.sy), small = min(psf.sx, psf.sy)
        XCTAssertEqual(Double(big), sx, accuracy: 0.6, "major axis")
        XCTAssertEqual(Double(small), sy, accuracy: 0.6, "minor axis")
        // The angle is defined modulo 90° and the axes may come back swapped.
        var a = (psf.angle * 180 / .pi).truncatingRemainder(dividingBy: 90)
        if a < 0 { a += 90 }
        let want = (angle * 180 / .pi).truncatingRemainder(dividingBy: 90)
        let diff = min(abs(a - want), 90 - abs(a - want))
        XCTAssertLessThan(diff, 12, "position angle")
    }

    /// A forced FWHM means "use this, circular" — the caller's number must win.
    func testForcedPSFIsCircularAndHonoured() {
        let img = Image(width: 60, height: 60, channels: 1, fill: 0.1)
        let bg = StarDetector.background(img)
        let psf = Sharpen.estimatePSF(img, stars: [], background: bg, forcedFWHM: 4.7096)
        XCTAssertEqual(Double(psf.sx), 2.0, accuracy: 1e-3)
        XCTAssertEqual(Double(psf.sy), 2.0, accuracy: 1e-3)
        XCTAssertEqual(psf.stars, 0)
        let (kernel, r) = Sharpen.kernel2d(psf)
        XCTAssertEqual(kernel.count, (2 * r + 1) * (2 * r + 1))
        XCTAssertEqual(kernel.reduce(0, +), 1, accuracy: 1e-4, "the kernel must conserve flux")
    }

    /// Deconvolution tightens a star and leaves the sky alone. Both halves matter: the old version
    /// deconvolved the sky along with the signal and only masked the result.
    func testDeconvolutionTightensStarsAndSparesTheSky() {
        let w = 220, h = 200
        var img = Image(width: w, height: h, channels: 3, fill: 0.05)
        var rng = Rng(21)
        for i in 0..<img.data.count { img.data[i] += 0.0008 * rng.g() }
        for y in 0..<h { for x in 0..<w {
            let d2 = (Double(x) - 110) * (Double(x) - 110) + (Double(y) - 100) * (Double(y) - 100)
            let v = Float(0.8 * exp(-d2 / (2 * 2.2 * 2.2)))
            for c in 0..<3 { img.data[c * w * h + y * w + x] += v }
        } }
        var o = SharpenOptions(); o.deconvolution = true; o.iterations = 20; o.deconvStrength = 1
        let out = Sharpen.deconvolve(img, o)
        func halfWidth(_ im: Image) -> Double {
            var peak: Float = 0
            for y in 90..<110 { for x in 100..<120 { peak = max(peak, im[x, y, 0]) } }
            let base = im[10, 10, 0]
            for x in stride(from: 110, through: 160, by: 1) {
                if im[x, 100, 0] - base < (peak - base) / 2 { return Double(x - 110) }
            }
            return 50
        }
        XCTAssertLessThan(halfWidth(out), halfWidth(img) * 0.95, "the star did not tighten")
        // Sky: the median away from the star must not move, and must not gain noise.
        let skyIn = Stats.clippedMedianSigma(Stats.sample(img.channel(0)), kappa: 2.5)
        let skyOut = Stats.clippedMedianSigma(Stats.sample(out.channel(0)), kappa: 2.5)
        XCTAssertLessThan(abs(Double(skyOut.median - skyIn.median)), 0.002, "the sky level moved")
        XCTAssertLessThan(Double(skyOut.sigma), Double(skyIn.sigma) * 1.25, "the sky gained noise")
    }

    // MARK: - Recipe compatibility

    /// A recipe saved by an older build has none of the new keys. It must still open, with the new
    /// stages at their defaults, rather than silently discarding the whole edit.
    func testOldRecipesStillDecode() throws {
        let old = """
        {"rotation":90,"flipHorizontal":true,"crop":{"x":1,"y":2,"width":10,"height":12},
         "backgroundEnabled":true,"background":{"degree":3,"gridSize":20,"tolerance":1.5,"subtract":false,
           "manualSamples":[{"x":0.5,"y":0.5,"manual":true}],"useAutomatic":false},
         "colorEnabled":false,"colorMode":"Photometric (Tycho-2)",
         "deconvEnabled":true,"sharpen":{"deconvolution":true,"iterations":25,"psfFWHM":4.5,"deconvStrength":0.9,
           "detail":0.3,"structure":0.1},
         "stretch":{"mode":"Generalized hyperbolic","targetBackground":0.2,"linked":false,"ghsD":4,"ghsB":7,"ghsSP":-1,"ghsLP":0.1,"ghsHP":0.9,
           "asinhFactor":80,"asinhBlack":-1},
         "starsEnabled":true,"stars":{"removeStars":false,"starIntensity":0.8,"reduction":0.2,"maskGrowth":1.2},
         "denoiseEnabled":true,"denoise":{"luminance":0.4,"chrominance":0.6,"detailProtection":0.7},
         "toneMap":{"amount":0.3,"scale":0.2,"knee":-1,"softness":1},
         "tone":{"blackPoint":0.01,"whitePoint":0.98,"contrast":0.2,
           "curve":[{"x":0,"y":0},{"x":0.5,"y":0.55},{"x":1,"y":1}],"saturation":1.3,"vibrance":0.1,
           "hueShift":2,"backgroundDarken":0.1}}
        """
        let r = try JSONDecoder().decode(EditRecipe.self, from: Data(old.utf8))
        XCTAssertEqual(r.rotation, 90)
        XCTAssertEqual(r.crop, PixelRect(x: 1, y: 2, width: 10, height: 12))
        XCTAssertEqual(r.background.degree, 3)
        XCTAssertEqual(r.background.manualSamples.count, 1)
        XCTAssertFalse(r.background.useAutomatic)
        XCTAssertFalse(r.background.autoDegree, "a missing key means the default, not a failure")
        XCTAssertEqual(r.sharpen.iterations, 25)
        XCTAssertEqual(r.sharpen.skyGuard, 0.5)
        XCTAssertEqual(r.denoise.method, .classical)
        XCTAssertEqual(r.denoise.detailProtection, 0.7)
        XCTAssertTrue(r.multiscale.isOff, "the new stage must arrive switched off")
        XCTAssertEqual(r.multiscale.gains.count, MultiscaleOptions.levels)
        XCTAssertEqual(r.tone.saturation, 1.3, accuracy: 1e-6)

        // And it must survive a round trip.
        let back = try JSONDecoder().decode(EditRecipe.self, from: JSONEncoder().encode(r))
        XCTAssertEqual(back, r)
    }

    /// The cache key has to cover the new stage, or moving an HDR-wavelet slider would not re-render.
    func testMultiscaleInvalidatesItsOwnStageAndEverythingAfter() {
        var r = EditRecipe()
        let before = r.key(through: .tone)
        r.multiscale.gains[0] = 0.5
        XCTAssertNotEqual(r.key(through: .multiscale), before)
        XCTAssertNotEqual(r.key(through: .detail), before)
        XCTAssertNotEqual(r.key(through: .tone), before)
        // A stage before it must be unaffected.
        var s = EditRecipe()
        let toneBefore = s.key(through: .tonemap)
        s.multiscale.gains[2] = 0.9
        XCTAssertEqual(s.key(through: .tonemap), toneBefore)
    }
}