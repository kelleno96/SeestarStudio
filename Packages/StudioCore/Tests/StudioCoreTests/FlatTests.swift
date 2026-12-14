import XCTest
@testable import StudioCore

final class FlatTests: XCTestCase {
    let w = 200, h = 120
    let bias = FlatCapture.bias

    /// Optics response: falls to 70% in the corners, plus a dust shadow; red sites a little less sensitive.
    func response(_ x: Int, _ y: Int) -> Float {
        let dx = Float(x) / Float(w) - 0.5, dy = Float(y) / Float(h) - 0.5
        var r = 1 - 0.6 * (dx * dx + dy * dy) * 2
        let ddx = Float(x - 150), ddy = Float(y - 40)
        if ddx * ddx + ddy * ddy < 64 { r *= 0.9 }
        if y % 2 == 0 && x % 2 == 1 { r *= 0.8 }      // GRBG: R at (1, 0)
        return r
    }

    func frame(level: Float, noise: Float = 0, seed: UInt64 = 1) -> Image {
        var s = seed
        var d = [Float](repeating: 0, count: w * h)
        for y in 0..<h { for x in 0..<w {
            s = s &* 6364136223846793005 &+ 1442695040888963407
            let n = (Float(s >> 40) / Float(1 << 24) - 0.5) * noise
            d[y * w + x] = bias + level * response(x, y) + n
        } }
        return Image(width: w, height: h, channels: 1, data: d)
    }

    func testMasterFlatTakesOutTheFalloffAndKeepsColourBalance() {
        let flat = frame(level: 0.4).data
        let dark = [Float](repeating: bias, count: w * h)
        let master = MasterFlat.make(flat: flat, dark: dark, width: w, height: h)
        let mf = MasterFlat(info: FlatInfo(url: URL(fileURLWithPath: "/x"), filter: "LP", date: Date(), exposure: 1, frames: 1, focus: nil), image: master)
        // A light of the same scope: sky 0.05 everywhere, through the same response; dark-subtracted.
        var light = frame(level: 0.05)
        light.mapInPlace { $0 - self.bias }
        XCTAssertTrue(mf.apply(to: &light))
        // Green sites: flat to within 0.1% everywhere (corners and the dust shadow included).
        var g = [Float]()
        for y in stride(from: 1, to: h, by: 2) { for x in stride(from: 1, to: w, by: 2) { g.append(light.data[y * w + x]) } }
        XCTAssertLessThan((g.max()! - g.min()!) / g.min()!, 0.001)
        // Red stays 0.8 of green: the flat corrects shape, not colour.
        XCTAssertEqual(light.data[0 * w + 101] / light.data[1 * w + 101], 0.8, accuracy: 0.01)
    }

    func testPanelDetection() {
        XCTAssertTrue(FlatCapture.measure(frame(level: 0.3, noise: 0.01)).lit)
        // Night sky at a short exposure: next to nothing above the bias.
        XCTAssertFalse(FlatCapture.measure(frame(level: 0.002, noise: 0.001)).lit)
        // Light on only part of the frame (a torch, a passing car): too uneven to be the panel.
        var part = frame(level: 0.0)
        for y in 0..<h { for x in 0..<(w / 3) { part.data[y * w + x] = bias + 0.5 } }
        XCTAssertFalse(FlatCapture.measure(part).lit)
        XCTAssertTrue(FlatCapture.measure(frame(level: 2)).saturated)
    }

    func testFlickerBandsAreNoticed() {
        let clean = frame(level: 0.4, noise: 0.002)
        var banded = clean
        for y in 0..<h where (y / 6) % 2 == 0 { for x in 0..<w { banded.data[y * w + x] += 0.012 } }
        XCTAssertLessThan(FlatCapture.flickerBanding(clean), 0.01)
        XCTAssertGreaterThan(FlatCapture.flickerBanding(banded), 0.01)
    }

    func testPicksTheFlatForTheFilterAndNight() {
        func info(_ f: String, _ day: Double) -> FlatInfo {
            FlatInfo(url: URL(fileURLWithPath: "/\(f)\(day)"), filter: f, date: Date(timeIntervalSince1970: day * 86400), exposure: 1, frames: 1, focus: nil)
        }
        let flats = [info("LP", 10), info("LP", 20), info("IRCUT", 15)]
        XCTAssertEqual(FlatLibrary.best(filter: "LP", date: Date(timeIntervalSince1970: 25 * 86400), in: flats)?.date, flats[1].date)
        XCTAssertEqual(FlatLibrary.best(filter: "LP", date: Date(timeIntervalSince1970: 15 * 86400), in: flats)?.date, flats[0].date)
        XCTAssertEqual(FlatLibrary.best(filter: "LP", date: Date(timeIntervalSince1970: 5 * 86400), in: flats)?.date, flats[0].date)
        XCTAssertEqual(FlatLibrary.best(filter: "IR", date: nil, in: flats)?.filter, "IRCUT")
        XCTAssertNil(FlatLibrary.best(filter: "Dark", date: nil, in: flats))
    }
}
