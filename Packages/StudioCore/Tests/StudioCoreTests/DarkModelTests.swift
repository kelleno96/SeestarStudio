import XCTest
@testable import StudioCore

final class DarkModelTests: XCTestCase {
    func testRecoversSyntheticThermalSensor() throws {
        let w = 64, h = 48, n = w * h
        var r = SplitMix(seed: 9)
        let B = (0..<n).map { _ in Float(2070 + 5 * r.uniform()) / 65535 }
        let C = (0..<n).map { i -> Float in (i % 97 == 0 ? 40 : 0.4) * Float(r.uniform()) / 65535 }   // a few hot pixels
        let trueD = 5.5, tref = 20.0
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dm-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var darks = [DarkInfo]()
        for (t, T) in [(5.0, 16.0), (5.0, 24.0), (10.0, 18.0), (10.0, 27.0), (20.0, 17.0), (20.0, 23.0)] {
            let f = Float(t * pow(2, (T - tref) / trueD))
            var img = Image(width: w, height: h, channels: 1)
            for i in 0..<n { img.data[i] = B[i] + C[i] * f + 1.5 / 65535 * r.gauss() }
            let u = dir.appendingPathComponent("MasterDark_5_\(t)s_\(T)C_20261101-000000.fit")
            try FITS.write(img, to: u)
            darks.append(DarkInfo(url: u, exposure: t, temperature: T, date: nil))
        }
        let m = try DarkModel.fit(darks)
        XCTAssertEqual(m.doublingTemperature, trueD, accuracy: 0.4)
        // Predict an unseen condition: 10 s at 21.3 °C.
        let pred = m.synthesize(exposure: 10, temperature: 21.3)
        let f = Float(10 * pow(2, (21.3 - tref) / trueD))
        var maxErr: Float = 0
        for i in 0..<n { maxErr = max(maxErr, abs(pred.data[i] - (B[i] + C[i] * f))) }
        XCTAssertLessThan(maxErr * 65535, 12, "worst pixel error \(maxErr * 65535) ADU")
    }
}
