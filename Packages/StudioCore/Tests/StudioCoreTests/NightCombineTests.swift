import XCTest
@testable import StudioCore

/// Night-wise background removal: when several nights go into one filter group, each night is stacked on
/// its own, its own sky gradient is removed, and the nights are then combined — instead of pooling every
/// frame into one integration and flattening that single master once.
final class NightCombineTests: XCTestCase {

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

    /// A star field both synthetic nights share, so they line up exactly and the only thing that differs
    /// between them is the sky. Jittered: a perfect grid is degenerate for the triangle matcher.
    static let stars: [(Double, Double, Double)] = {
        var rng = Rng(5)
        var out = [(Double, Double, Double)]()
        for j in 0..<7 { for i in 0..<9 {
            let x = 0.07 + 0.107 * Double(i) + (rng.u() - 0.5) * 0.06
            let y = 0.09 + 0.137 * Double(j) + (rng.u() - 0.5) * 0.08
            out.append((x, y, 0.35 + 0.3 * rng.u()))
        } }
        return out
    }()

    /// A synthetic night master: a known sky, the shared stars, noise, and optionally only part of the
    /// frame covered (a night that never imaged the whole field).
    func master(sky: (Double, Double) -> Double, w: Int = 480, h: Int = 360,
                covered: (Double, Double) -> Bool = { _, _ in true }, noise: Float = 0.0003, seed: UInt64 = 11,
                starAmp: Double = 1) -> Image {
        var rng = Rng(seed)
        var img = Image(width: w, height: h, channels: 3, fill: .nan)
        for y in 0..<h { for x in 0..<w {
            let xn = Double(x) / Double(w), yn = Double(y) / Double(h)
            guard covered(xn, yn) else { continue }
            var v = Float(sky(xn, yn))
            for (sx, sy, amp) in Self.stars {
                let dx = Double(x) - sx * Double(w), dy = Double(y) - sy * Double(h)
                v += Float(amp * starAmp * exp(-(dx * dx + dy * dy) / (2 * 1.6 * 1.6)))
            }
            for c in 0..<3 { img.data[c * w * h + y * w + x] = v + noise * rng.g() }
        } }
        return img
    }

    func report(exposure: Double, fwhm: Double, accepted: Bool = true) -> FrameReport {
        FrameReport(name: "f\(Int(exposure))_\(Int(fwhm * 100)).fits", url: URL(fileURLWithPath: "/tmp/fits"), date: nil,
                    exposure: exposure, temperature: 10, metrics: FrameMetrics(starCount: 200, fwhm: fwhm, eccentricity: 0.1,
                                                                              hfr: 3, background: 0.02, noise: 0.001, snr: 40),
                    dark: nil, darkScale: nil, transform: nil, rotation: nil, registrationRMS: nil, photometricScale: nil,
                    weight: nil, accepted: accepted, reason: nil)
    }

    func night(_ label: String, _ image: Image, subs: Int, exposure: Double, fwhm: Double) -> NightMaster {
        NightMaster(label: label, image: image, header: FITSHeader(),
                    reports: (0..<subs).map { _ in report(exposure: exposure, fwhm: fwhm) })
    }

    /// The sky across a horizontal range as one robust median per vertical strip: what a gradient removal
    /// leaves behind, with the stars taken out by the median.
    func skyProfile(_ img: Image, x: ClosedRange<Double>, bins: Int = 14) -> [Double] {
        let w = img.width, h = img.height
        let x0 = max(0, Int(x.lowerBound * Double(w))), x1 = min(w - 1, Int(x.upperBound * Double(w)))
        let bw = max(1, (x1 - x0 + 1) / bins)
        var out = [Double]()
        var b = 0
        while x0 + b * bw <= x1 {
            let a = x0 + b * bw, e = min(x1, a + bw - 1)
            var strip = [Float]()
            for y in stride(from: Int(0.05 * Double(h)), to: Int(0.95 * Double(h)), by: 2) {
                for c in 0..<img.channels {
                    for i in a...e {
                        let v = img.data[c * w * h + y * w + i]
                        if v.isFinite { strip.append(v) }
                    }
                }
            }
            if strip.count > 20 { out.append(Double(Stats.median(strip))) }
            b += 1
        }
        return out
    }

    /// The tilt a sky surface still leaves behind: the height the least-squares line through
    /// `skyProfile` loses across the range.
    func residualTilt(_ img: Image, x: ClosedRange<Double>, bins: Int = 14) -> Double {
        let pts = skyProfile(img, x: x, bins: bins).enumerated().map { (Double($0.offset) / Double(max(1, bins - 1)), $0.element) }
        guard pts.count > 4 else { return 0 }
        let n = Double(pts.count)
        let mx = pts.reduce(0) { $0 + $1.0 } / n, my = pts.reduce(0) { $0 + $1.1 } / n
        var num = 0.0, den = 0.0
        for p in pts { num += (p.0 - mx) * (p.1 - my); den += (p.0 - mx) * (p.0 - mx) }
        guard den > 0 else { return 0 }
        return abs(num / den) * (x.upperBound - x.lowerBound)
    }

    /// How far the sky moves across the frame in any direction the profile can see — a leftover gradient,
    /// or a step between two nights that were not levelled with each other before combining.
    func skyStep(_ img: Image, x: ClosedRange<Double> = 0.02...0.98) -> Double {
        let p = skyProfile(img, x: x)
        guard let lo = p.min(), let hi = p.max() else { return 0 }
        return hi - lo
    }

    // MARK: - Per-night flattening

    /// Two nights of the same target, each carrying its own gradient in its own direction, stacked and
    /// flattened separately and then combined. Both skies have to be gone from the master: the residual
    /// tilt and the sky scatter of the result are measured against the tilt each night went in with.
    ///
    /// (A synthetic pair of *linear* skies does not by itself prove per-night flattening better than one
    /// fit over the blend — a single surface takes a linear blend of linear skies too. What this pins down
    /// is the observable outcome the change is for: one master, both nights in it, each night's own sky
    /// removed, and no step left between nights of different brightness.)
    func testNightsAreFlattenedSeparatelyThenCombined() throws {
        func deepSky(_ x: Double, _ y: Double) -> Double { 0.020 + 0.012 * (x * 2 - 1) }
        func shallowSky(_ x: Double, _ y: Double) -> Double { 0.050 - 0.012 * (x * 2 - 1) }
        let deepImg = master(sky: deepSky)
        let shallowImg = master(sky: shallowSky, seed: 23)
        let deep = night("2025-01-02", deepImg, subs: 4, exposure: 900, fwhm: 2.4)
        let shallow = night("2025-01-03", shallowImg, subs: 1, exposure: 900, fwhm: 2.6)
        let tiltSpan = 0.024        // each night's own corner-to-corner sky tilt

        let out = try NightCombiner.combine([shallow, deep])      // deliberately in the other order
        XCTAssertEqual(out.base, "2025-01-02", "the deeper integration is the base")
        XCTAssertEqual(out.nights.count, 2)
        XCTAssertTrue(out.nights.allSatisfy { $0.included }, "both nights should combine: \(out.note)")
        XCTAssertTrue(out.nights.allSatisfy { $0.degree >= 1 }, "every night gets its own fitted surface")

        for (name, img) in [("deep", deepImg), ("shallow", shallowImg)] {
            XCTAssertGreaterThan(residualTilt(img, x: 0.02...0.98), tiltSpan * 0.8,
                                 "\(name) night needs a real gradient for this to mean anything")
        }
        XCTAssertLessThan(residualTilt(out.image, x: 0.02...0.98), tiltSpan * 0.1,
                          "a night's own gradient survived into the combined master")
        XCTAssertLessThan(skyStep(out.image), tiltSpan * 0.25,
                          "the nights were not levelled with each other before combining")
        XCTAssertTrue(out.note.contains("2025-01-02"), out.note)
    }

    /// Flattening a shallow night is noisier, so its fit gets fewer degrees of freedom, a tighter sky mask
    /// and a bigger sample floor than the deep night's. The degree is still chosen by cross-validation —
    /// depth only sets the ceiling — and a cautious fit never cuts into signal where the judgement is
    /// delicate.
    func testShallowerNightsGetTheMoreConservativeFit() {
        let deep = NightCombiner.backgroundOptions(ratio: 1)
        let half = NightCombiner.backgroundOptions(ratio: 0.5)
        let shallow = NightCombiner.backgroundOptions(ratio: 0.1)
        for o in [deep, half, shallow] {
            XCTAssertTrue(o.autoDegree, "the degree must be chosen by cross-validation, never fixed")
        }
        XCTAssertGreaterThan(deep.degree, shallow.degree, "a shallow night gets fewer degrees of freedom")
        XCTAssertGreaterThanOrEqual(half.degree, shallow.degree)
        XCTAssertLessThan(shallow.tolerance, deep.tolerance, "a shallow night keeps a tighter sky mask")
        XCTAssertGreaterThan(shallow.conservative, deep.conservative, "a shallow night needs more samples per coefficient")
        XCTAssertEqual(deep.conservative, 0, "the deepest night is fitted exactly as before")
    }

    // MARK: - Choosing the base night

    /// The base night is picked automatically and the pick is a function of the nights, not of the order
    /// they arrived in: integration first, then sky quality, then sharpness.
    func testBaseNightChoiceIsDeterministic() {
        func sky(_ level: Double) -> (Double, Double) -> Double { { _, _ in level } }
        let deep = night("2025-01-02", master(sky: sky(0.020)), subs: 4, exposure: 900, fwhm: 3.4)
        let clean = night("2025-01-03", master(sky: sky(0.012)), subs: 2, exposure: 900, fwhm: 2.2)
        let shallow = night("2025-01-04", master(sky: sky(0.030)), subs: 1, exposure: 300, fwhm: 2.0)
        let all = [clean, shallow, deep]

        let a = NightCombiner.choose(all)
        let b = NightCombiner.choose(all.reversed())
        let c = NightCombiner.choose([shallow, deep, clean])
        XCTAssertEqual(a.base, "2025-01-02", "deepest integration wins even with the worst sky and the worst stars")
        XCTAssertEqual(a.ranking.map { $0.label }, b.ranking.map { $0.label })
        XCTAssertEqual(a.ranking.map { $0.label }, c.ranking.map { $0.label })
        XCTAssertEqual(a.reason, b.reason, "the recorded reason must not depend on the input order")
        XCTAssertEqual(a.ranking.filter { $0.isBase }.count, 1)
        XCTAssertTrue(a.reason.contains("2025-01-02"), "the choice has to be readable afterwards: \(a.reason)")

        // Equal integration: the cleaner sky wins over the sharper one.
        let equal = NightCombiner.choose([night("B", master(sky: sky(0.030)), subs: 2, exposure: 900, fwhm: 2.0),
                                          night("A", master(sky: sky(0.010)), subs: 2, exposure: 900, fwhm: 4.0)])
        XCTAssertEqual(equal.base, "A")
        // Equal integration and sky: the sharper night wins.
        let sharp = NightCombiner.choose([night("B", master(sky: sky(0.020), seed: 3), subs: 2, exposure: 900, fwhm: 4.0),
                                          night("A", master(sky: sky(0.020), seed: 3), subs: 2, exposure: 900, fwhm: 2.0)])
        XCTAssertEqual(sharp.base, "A")
    }

    /// A night that cannot be lined up with the base is left out and reported, rather than guessed at or
    /// allowed to fail the whole stack.
    func testUnalignableNightIsLeftOutAndReported() throws {
        let deepImg = master(sky: { _, _ in 0.020 })
        let starless = master(sky: { _, _ in 0.045 }, noise: 0, starAmp: 0)   // no stars to line up on
        let deep = night("2025-01-02", deepImg, subs: 4, exposure: 900, fwhm: 2.4)
        let odd = night("2025-01-03", starless, subs: 1, exposure: 300, fwhm: 2.4)
        let out = try NightCombiner.combine([deep, odd])
        XCTAssertEqual(out.nights.count, 2)
        XCTAssertFalse(out.nights.first { $0.label == "2025-01-03" }!.included)
        XCTAssertTrue(out.nights.first { $0.label == "2025-01-03" }!.alignment.contains("left out"))
        XCTAssertTrue(out.note.contains("2025-01-03"), out.note)
        // With only the base left, the master is that night's own flattened sky — nothing else mixed in.
        let expected = BackgroundExtraction.run(deepImg, options: NightCombiner.backgroundOptions(ratio: 1)).corrected
        XCTAssertEqual(out.image.data, expected.data)
    }

    /// Sky level and colour are matched between the nights before they are combined, with the same
    /// `v' = (v − offset) · scale + target` the integration path applies to every frame.
    func testPhotometricNormalisationMatchesTheBaseSky() {
        var img = Image(width: 4, height: 1, channels: 3, fill: 0)
        img.data = [0.10, 0.20, 0.30, .nan, 0.10, 0.20, 0.30, .nan, 0.10, 0.20, 0.30, .nan]
        let out = NightCombiner.normalise(img, offset: [0.05, 0.05, 0.05], scale: [2, 2, 2], target: [0.01, 0.02, 0.03])
        // Channel-major: pixels 0…3 are the red plane, 4…7 green, 8…11 blue.
        XCTAssertEqual(out.data[0], 0.11, accuracy: 1e-6)     // (0.10 − 0.05) · 2 + 0.01
        XCTAssertEqual(out.data[1], 0.31, accuracy: 1e-6)
        XCTAssertEqual(out.data[2], 0.51, accuracy: 1e-6)
        XCTAssertTrue(out.data[3].isNaN, "a pixel this night never covered stays out of the combine")
        XCTAssertEqual(out.data[4], 0.12, accuracy: 1e-6)     // the green plane takes the green target
        XCTAssertEqual(out.data[8], 0.13, accuracy: 1e-6)
    }

    // MARK: - Routing

    /// Single-night stacks keep today's single-pass behaviour exactly: the night-wise path is only taken
    /// when more than one night contributes and the setting is on.
    func testSingleNightStacksKeepTheSinglePassPath() {
        var s = StackSettings()
        XCTAssertTrue(s.nightWiseBackground, "night-wise background removal is on by default")
        func sf(_ n: Int) -> [StackFrame] { (0..<n).map { _ in StackFrame(url: URL(fileURLWithPath: "/tmp/\(UUID().uuidString).fits"), darks: []) } }
        func session(_ id: String, _ night: String) -> SessionRecord {
            SessionRecord(id: id, target: "T", night: night, exposure: 30, filter: "IRCUT", isMosaic: false,
                          frameCount: 2, totalExposure: 60, start: nil, end: nil, folder: URL(fileURLWithPath: "/tmp"),
                          ra: nil, dec: nil)
        }

        // One night, two sessions of it: still a single stack.
        let byID = ["a": sf(2), "b": sf(3)]
        let oneNight = [session("a", "2025-01-02"), session("b", "2025-01-02")]
        let grouped = StackRunner.nights(in: oneNight) { byID[$0.id] ?? [] }
        XCTAssertEqual(grouped.count, 1)
        XCTAssertEqual(grouped[0].frames.count, 5)
        XCTAssertFalse(StackRunner.usesNightWiseBackground(grouped, settings: s))

        // Two nights: the night-wise path.
        let twoNights = [session("a", "2025-01-02"), session("b", "2025-01-03")]
        let two = StackRunner.nights(in: twoNights) { byID[$0.id] ?? [] }
        XCTAssertEqual(two.map { $0.label }, ["2025-01-02", "2025-01-03"])
        XCTAssertTrue(StackRunner.usesNightWiseBackground(two, settings: s))

        // …unless the user turns it off, which is exactly today's behaviour.
        s.nightWiseBackground = false
        XCTAssertFalse(StackRunner.usesNightWiseBackground(two, settings: s))
    }

    /// settings.json written before the setting existed must still load, and the new field must not stop
    /// the rest of the file from decoding.
    func testSettingsDecodeTolerantly() throws {
        let legacy = Data("""
        {"drizzle":2,"weighting":false,"fwhmSigma":3.5,"excluded":["a.fits"]}
        """.utf8)
        let s = try JSONDecoder().decode(StackSettings.self, from: legacy)
        XCTAssertEqual(s.nightWiseBackground, true, "a settings file from before the setting defaults to on")
        XCTAssertEqual(s.drizzle, 2)
        XCTAssertFalse(s.weighting)
        XCTAssertEqual(s.fwhmSigma, 3.5, accuracy: 1e-9)
        XCTAssertEqual(s.excluded, ["a.fits"])
        let off = try JSONDecoder().decode(StackSettings.self, from: Data("""
        {"nightWiseBackground":false}
        """.utf8))
        XCTAssertFalse(off.nightWiseBackground)
        XCTAssertEqual(off.integration.rejection, .auto)
    }
}
