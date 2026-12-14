import XCTest
@testable import StudioCore

final class StreakTests: XCTestCase {
    struct RNG { var s: UInt64; mutating func next() -> Double { s = s &* 6364136223846793005 &+ 1442695040888963407; return Double(s >> 11) / Double(1 << 53) } }

    /// A sky frame: background, Gaussian noise, a few hundred stars.
    func sky(_ w: Int, _ h: Int, seed: UInt64 = 1, noise: Float = 0.004) -> [Float] {
        var r = RNG(s: seed)
        var d = [Float](repeating: 0, count: w * h)
        for i in d.indices {
            let u1 = max(1e-12, r.next()), u2 = r.next()
            d[i] = 0.1 + noise * Float(sqrt(-2 * log(u1)) * cos(2 * .pi * u2))
        }
        var sr = RNG(s: 99)       // same stars in every frame
        for _ in 0..<300 {
            let cx = sr.next() * Double(w), cy = sr.next() * Double(h), a = Float(0.02 + 0.5 * sr.next() * sr.next())
            for dy in -6...6 { for dx in -6...6 {
                let x = Int(cx) + dx, y = Int(cy) + dy
                guard x >= 0, y >= 0, x < w, y < h else { continue }
                let rr = pow(Double(x) - cx, 2) + pow(Double(y) - cy, 2)
                d[y * w + x] += a * Float(exp(-rr / (2 * 1.6 * 1.6)))
            } }
        }
        return d
    }

    /// Draw a soft line from (x0,y0) to (x1,y1); `dash` > 0 makes it blink (on for `dash` px, off for `dash`).
    func line(_ d: inout [Float], _ w: Int, _ h: Int, _ x0: Double, _ y0: Double, _ x1: Double, _ y1: Double,
              amp: Float, width: Double = 1.2, dash: Double = 0) {
        let len = hypot(x1 - x0, y1 - y0), ux = (x1 - x0) / len, uy = (y1 - y0) / len
        for y in 0..<h { for x in 0..<w {
            let px = Double(x) - x0, py = Double(y) - y0
            let t = px * ux + py * uy
            guard t >= 0, t <= len else { continue }
            if dash > 0, Int(t / dash) % 2 == 1 { continue }
            let p = abs(-px * uy + py * ux)
            if p < 4 * width { d[y * w + x] += amp * Float(exp(-p * p / (2 * width * width))) }
        } }
    }

    func testFindsSatelliteAeroplaneAndMeteorButNotStarsOrNebula() {
        let w = 1200, h = 800
        // Nothing but stars and noise: nothing found.
        XCTAssertEqual(StreakDetector.detect(Image(width: w, height: h, channels: 1, data: sky(w, h)), bin: 1).count, 0)

        var d = sky(w, h)
        line(&d, w, h, 50, 100, 1150, 500, amp: 0.012)                       // faint satellite: 3σ per pixel
        line(&d, w, h, 100, 750, 900, 50, amp: 0.05, dash: 40)                // blinking aeroplane
        line(&d, w, h, 700, 600, 1100, 700, amp: 0.3, width: 3)               // bright, wide meteor
        let found = StreakDetector.detect(Image(width: w, height: h, channels: 1, data: d), bin: 1)
        XCTAssertEqual(found.count, 3, "\(found)")
        // The satellite's mask covers its middle and its faint wings.
        XCTAssertTrue(found.contains { $0.covers(600, 300) && $0.covers(600, 304) })
        // …and runs (nearly) end to end.
        XCTAssertTrue(found.contains { $0.covers(80, 111) && $0.covers(1120, 489) })
        // The meteor gets a wider mask than the satellite.
        let meteor = found.first { $0.covers(900, 650) }!, sat = found.first { $0.covers(600, 300) }!
        XCTAssertGreaterThan(meteor.halfWidth, sat.halfWidth)
    }

    func testCurvedBroadNebulaIsNotAStreak() {
        let w = 800, h = 600
        var d = sky(w, h)
        // A broad, curved arc of nebulosity (like a bit of the Veil): wide and bent, so not a streak.
        for y in 0..<h { for x in 0..<w {
            let r = hypot(Double(x) - 400, Double(y) - 700)
            let p = abs(r - 450)
            if p < 60 { d[y * w + x] += 0.02 * Float(exp(-p * p / (2 * 18 * 18))) }
        } }
        XCTAssertEqual(StreakDetector.detect(Image(width: w, height: h, channels: 1, data: d), bin: 1).count, 0)
    }

    func testSomethingInEveryFrameIsKept() {
        let s = Streak(x0: 0, y0: 0, x1: 500, y1: 100, halfWidth: 6)
        let other = Streak(x0: 0, y0: 400, x1: 500, y1: 300, halfWidth: 6)
        // In 8 of 10 frames at the same place: in the sky. The other one is in one frame only: a satellite.
        var frames = (0..<10).map { $0 < 8 ? [s] : [] }
        frames[9] = [other]
        let kept = StreakDetector.dropRecurring(frames)
        XCTAssertEqual(kept.flatMap { $0 }, [other])
    }

    func testStackLeavesTheSatelliteOut() throws {
        let w = 600, h = 400, n = 8
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("streak-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var inputs = [NormalizedInput]()
        var perFrame = [[Streak]]()
        for k in 0..<n {
            var d = sky(w, h, seed: UInt64(k + 1))
            if k == 3 { line(&d, w, h, 20, 50, 580, 350, amp: 0.08) }     // one frame has a satellite
            let img = Image(width: w, height: h, channels: 1, data: d)
            perFrame.append(StreakDetector.detect(img, bin: 1))
            let cf = try CachedFrame.write(img, to: dir.appendingPathComponent("f\(k).f16"))
            inputs.append(NormalizedInput(frame: cf, offset: [0], scale: 1, target: [0], weight: 1))
        }
        XCTAssertEqual(perFrame[3].count, 1)
        let cleaned = StreakDetector.dropRecurring(perFrame)
        for k in 0..<n { inputs[k].streaks = cleaned[k] }
        var opts = IntegrationOptions(); opts.rejection = .none           // prove the mask does it, not the clipping
        let out = try Integrator.integrate(inputs, options: opts)
        // On the satellite's path the stack is plain sky (the 0.08 line would add 0.01 if it got through).
        let y = 50 + Int(Double(300 - 20) * 300 / 560), x = 300
        var onPath: Float = 0
        for dy in -1...1 { onPath += out.image.data[(y + dy) * w + x] }
        XCTAssertEqual(onPath / 3, 0.1, accuracy: 0.003)
    }
}
