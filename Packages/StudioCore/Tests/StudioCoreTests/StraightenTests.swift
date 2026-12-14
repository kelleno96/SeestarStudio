import XCTest
@testable import StudioCore

final class StraightenTests: XCTestCase {
    func testQuarterTurnIsClockwiseOnScreen() {
        // One bright pixel near the top-middle; a clockwise turn moves it to the right-middle.
        let w = 41, h = 41
        var d = [Float](repeating: 0, count: w * h); d[2 * w + 20] = 1
        let r = Straighten.rotate(Image(width: w, height: h, channels: 1, data: d), degrees: 90)
        let i = r.data.indices.max { r.data[$0] < r.data[$1] }!
        XCTAssertEqual(i % w, 38, accuracy: 1); XCTAssertEqual(i / w, 20, accuracy: 1)
        let f = Straighten.forward(20, 2, width: w, height: h, degrees: 90)
        XCTAssertEqual(f.x, 38, accuracy: 0.01); XCTAssertEqual(f.y, 20, accuracy: 0.01)
    }

    func testForwardMatchesTheRotatedPixels() {
        let w = 120, h = 80
        var d = [Float](repeating: 0, count: w * h); d[30 * w + 70] = 1
        let r = Straighten.rotate(Image(width: w, height: h, channels: 1, data: d), degrees: 17)
        let f = Straighten.forward(70, 30, width: w, height: h, degrees: 17)
        // Centroid of the spread-out pixel.
        var sx = 0.0, sy = 0.0, s = 0.0
        for y in 0..<h { for x in 0..<w { let v = Double(r.data[y * w + x]); sx += v * Double(x); sy += v * Double(y); s += v } }
        XCTAssertEqual(sx / s, f.x, accuracy: 0.3); XCTAssertEqual(sy / s, f.y, accuracy: 0.3)
    }

    func testInscribedCropIsCoveredAndTight() {
        let w = 2000, h = 3600
        for a in [-170.0, -95, -30, -3, 0.5, 12, 45, 120, 180] {
            let r = Straighten.inscribed(width: w, height: h, degrees: a)
            XCTAssertTrue(Straighten.contains(r, width: w, height: h, degrees: a), "\(a)")
            let bigger = PixelRect(x: r.x - 6, y: r.y - 10, width: r.width + 12, height: r.height + 20)
            XCTAssertFalse(Straighten.contains(bigger, width: w, height: h, degrees: a), "\(a)")
            XCTAssertEqual(Double(r.width) / Double(r.height), Double(w) / Double(h), accuracy: 0.01)
        }
        let full = PixelRect(x: 0, y: 0, width: w, height: h)
        let f = Straighten.fit(full, width: w, height: h, degrees: 8)
        XCTAssertTrue(Straighten.contains(f, width: w, height: h, degrees: 8))
        XCTAssertGreaterThan(f.width, Straighten.inscribed(width: w, height: h, degrees: 8).width - 4)
    }

    func testOldRecipesStillOpen() throws {
        let r = try JSONDecoder().decode(EditRecipe.self, from: Data(#"{"rotation":90,"crop":{"x":1,"y":2,"width":30,"height":40}}"#.utf8))
        XCTAssertEqual(r.angle, 0); XCTAssertEqual(r.rotation, 90)
        var n = r; n.angle = 3.5
        XCTAssertEqual(try JSONDecoder().decode(EditRecipe.self, from: JSONEncoder().encode(n)).angle, 3.5)
    }
}
