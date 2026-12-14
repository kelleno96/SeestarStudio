import XCTest
@testable import StudioCore

final class SkyFlatteningTests: XCTestCase {
    public struct RNG { var s: UInt64; mutating func next() -> Double { s = s &* 6364136223846793005 &+ 1442695040888963407; return Double(s >> 11) / Double(1 << 53) } }

    /// A falloff like the Seestar's: not round — 6% down at the long edges, 1.5% at the short ones.
    public func vignette(_ x: Double, _ y: Double) -> Float {
        let dx = (x - 0.5) * 2, dy = (y - 0.5) * 2
        return Float(1 - 0.015 * pow(dx, 4) - 0.06 * pow(dy, 4))
    }

    /// One camera frame (single channel): sky × vignetting, noise, stars somewhere new each frame, and a
    /// nebula that stays at the centre of the camera (the target), all × vignetting.
    public func frame(_ w: Int, _ h: Int, seed: UInt64, nebula: Float) -> Image {
        var r = RNG(s: seed)
        var d = [Float](repeating: 0, count: w * h)
        for y in 0..<h { for x in 0..<w {
            let fx = (Double(x) + 0.5) / Double(w), fy = (Double(y) + 0.5) / Double(h)
            let neb = nebula * Float(exp(-(pow(fx - 0.5, 2) + pow((fy - 0.5) * Double(h) / Double(w), 2)) / (2 * 0.08 * 0.08)))
            let u1 = max(1e-12, r.next()), u2 = r.next()
            d[y * w + x] = (0.3 + neb) * vignette(fx, fy) + 0.002 * Float(sqrt(-2 * log(u1)) * cos(2 * .pi * u2))
        } }
        for _ in 0..<150 {
            let cx = Int(r.next() * Double(w)), cy = Int(r.next() * Double(h))
            for dy in -3...3 { for dx in -3...3 where cx + dx >= 0 && cy + dy >= 0 && cx + dx < w && cy + dy < h {
                d[(cy + dy) * w + cx + dx] += 0.3 * Float(exp(-Double(dx * dx + dy * dy) / 2))
            } }
        }
        return Image(width: w, height: h, channels: 1, data: d)
    }

    public func boxMedian(_ img: Image, _ x0: Int, _ y0: Int, _ s: Int = 20) -> Float {
        var v = [Float]()
        for y in y0..<(y0 + s) { for x in x0..<(x0 + s) { v.append(img.data[y * img.width + x]) } }
        return Stats.clippedMedianSigma(v, kappa: 2).median
    }

    func testFlatFromTheLightsTakesOutVignettingButNotTheTarget() throws {
        let w = 360, h = 640
        let frames = (0..<8).map { frame(w, h, seed: UInt64($0 + 1), nebula: 0.02) }
        let grids = frames.map { SkyFlattening.sensorGrid($0) }
        let (flat, note) = try XCTUnwrap(SkyFlattening.flat(from: grids, width: w, height: h))
        XCTAssertTrue(note.contains("8 frames"), note)
        var f = frames[0]
        flat.apply(to: &f)
        // Before: the long edges sit ~6% below the middle of the sky. After: within 0.5% everywhere.
        let mid = boxMedian(f, w / 2 - 10, h / 4)                          // sky, clear of the nebula
        for (x, y) in [(5, 5), (w / 2 - 10, 2), (w - 25, h - 25), (2, h / 2 - 10), (w - 22, h / 4)] {
            XCTAssertEqual(boxMedian(f, x, y) / mid, 1, accuracy: 0.005, "at \(x),\(y)")
        }
        // The target (2% bump at the centre) is still there: at least 3/4 of it.
        let centre = boxMedian(f, w / 2 - 10, h / 2 - 10)
        XCTAssertGreaterThan(centre / mid - 1, 0.75 * 0.02 / 0.3)
    }

    func testTooFewFramesMakeNoFlat() {
        let grids = (0..<2).map { SkyFlattening.sensorGrid(frame(200, 300, seed: UInt64($0), nebula: 0)) }
        XCTAssertNil(SkyFlattening.flat(from: grids, width: 200, height: 300))
    }

    func testSmoothSurfaceFollowsALightPollutionDomeAPolynomialCannot() {
        let w = 400, h = 700
        var r = RNG(s: 7)
        var d = [Float](repeating: 0, count: w * h * 3)
        for c in 0..<3 { for y in 0..<h { for x in 0..<w {
            let fx = Double(x) / Double(w), fy = Double(y) / Double(h)
            // A light-pollution dome low on one side that flattens out (tanh), which no quadratic follows.
            let dome = 0.05 * Float(1 - tanh((fy - 0.15) * 4)) + 0.02 * Float(fx)
            let neb: Float = c == 0 ? 0.01 * Float(exp(-(pow(fx - 0.5, 2) + pow(fy - 0.6, 2)) / (2 * 0.05 * 0.05))) : 0
            let u1 = max(1e-12, r.next()), u2 = r.next()
            d[c * w * h + y * w + x] = 0.2 + dome + neb + 0.002 * Float(sqrt(-2 * log(u1)) * cos(2 * .pi * u2))
        } } }
        let img = Image(width: w, height: h, channels: 3, data: d)
        func spread(_ im: Image) -> Float {
            // Sky only (away from the nebula), green channel: p95 − p5 of box medians.
            let g = Image(width: w, height: h, channels: 1, data: Array(im.data[(w * h)..<(2 * w * h)]))
            var meds = [Float]()
            for y in stride(from: 0, to: h - 20, by: 25) { for x in stride(from: 0, to: w - 20, by: 25) { meds.append(boxMedian(g, x, y)) } }
            meds.sort()
            return meds[meds.count * 19 / 20] - meds[meds.count / 20]
        }
        var o = BackgroundOptions()
        let poly = BackgroundExtraction.run(img, options: o).corrected
        o.smooth = true
        let smooth = BackgroundExtraction.run(img, options: o)
        XCTAssertEqual(smooth.degree, 0)
        XCTAssertLessThan(spread(smooth.corrected), 0.25 * spread(poly), "smooth \(spread(smooth.corrected)) vs polynomial \(spread(poly))")
        XCTAssertLessThan(spread(smooth.corrected), 0.0015)
        // The nebula (red only, 0.01) is kept.
        let rC = Image(width: w, height: h, channels: 1, data: Array(smooth.corrected.data[0..<(w * h)]))
        XCTAssertGreaterThan(boxMedian(rC, w / 2 - 10, Int(0.6 * Double(h)) - 10) - boxMedian(rC, w / 2 - 10, Int(0.9 * Double(h))), 0.007)
    }
}
