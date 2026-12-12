import XCTest
@testable import StudioCore

/// Guards for the GraXpert AI denoise's tiled pipeline. The network itself is a 478 MB download that
/// these tests must not depend on, so `GraXpertDenoise.denoise` takes an injectable per-tile predictor
/// and everything here drives it with a stand-in: a zeroing predictor, an identity predictor, or one
/// that inspects the tile it is handed.
final class GraXpertDenoiseTests: XCTestCase {

    /// Per-channel median over the same 1/4 subsample the algorithm uses, so a test can predict the
    /// denormalised value a zeroed model output produces.
    private func subsampleMedian(_ data: [Float], w: Int, h: Int, channel c: Int) -> Float {
        var s = [Float](); s.reserveCapacity((h / 4 + 1) * (w / 4 + 1))
        let base = c * h * w
        var y = 0
        while y < h { var x = 0; while x < w { s.append(data[base + y * w + x]); x += 4 }; y += 4 }
        return Stats.median(s)
    }

    private func smoothFrame(_ w: Int, _ h: Int, channels: Int) -> Image {
        var data = [Float](repeating: 0, count: h * w * channels)
        for c in 0..<channels {
            let base = c * h * w
            for i in 0..<(h * w) { data[base + i] = 0.4 + 0.2 * Float(i % 97) / 97 }
        }
        return Image(width: w, height: h, channels: channels, data: data)
    }

    // MARK: - Tiling / the axis-order trap

    /// Rows are indexed with the height-derived count and columns with the width-derived count. On a
    /// non-square frame, swapping those leaves source pixels unwritten. A zeroing predictor makes every
    /// model output 0, so a correct tiling denormalises to `median` everywhere and each channel comes
    /// out perfectly flat; a row/column mix-up leaks unwritten (non-flat) source pixels.
    func testTilingCoversNonSquareFrame() throws {
        let w = 512, h = 256  // deliberately not square: ith = 3 tile rows, itw = 5 tile columns
        var data = [Float](repeating: 0, count: h * w * 3)
        for c in 0..<3 {
            let base = c * h * w
            for y in 0..<h { for x in 0..<w {
                data[base + y * w + x] = 0.5 + 0.05 * sin(Float(x) * 0.1) + 0.05 * cos(Float(y) * 0.1)
            }}
        }
        let img = Image(width: w, height: h, channels: 3, data: data)
        let out = try GraXpertDenoise.denoise(img, strength: 1) { [Float](repeating: 0, count: $0.count) }

        XCTAssertEqual(out.channels, 3)
        XCTAssertEqual(out.data.count, h * w * 3)
        for c in 0..<3 {
            let off = c * h * w
            let plane = out.data[off ..< off + h * w]
            let lo = plane.min()!, hi = plane.max()!
            XCTAssertLessThan(hi - lo, 1e-5, "channel \(c) is not flat — the tiling leaked unwritten pixels")
            let med = subsampleMedian(data, w: w, h: h, channel: c)
            XCTAssertEqual(plane.first!, med, accuracy: 1e-4, "channel \(c) did not denoise to its median")
        }
    }

    /// The tile centres must tile the frame exactly once for several awkward sizes, not just the
    /// 512×256 above — small frames, prime-ish counts, and a frame smaller than one tile.
    func testTilingCoversAwkwardSizes() throws {
        for (w, h) in [(256, 256), (384, 256), (256, 384), (300, 200), (200, 300), (512, 384)] {
            let img = smoothFrame(w, h, channels: 1)
            let out = try GraXpertDenoise.denoise(img, strength: 1) { [Float](repeating: 0, count: $0.count) }
            XCTAssertEqual(out.channels, 1)
            XCTAssertEqual(out.data.count, w * h)
            let med = subsampleMedian(img.data, w: w, h: h, channel: 0)
            let lo = out.data.min()!, hi = out.data.max()!
            XCTAssertLessThan(hi - lo, 1e-4, "\(w)×\(h) frame is not flat")
            XCTAssertEqual(out.data[0], med, accuracy: 1e-4)
        }
    }

    // MARK: - Normalisation

    /// An identity predictor returns the tile it was given, so denormalising it must reproduce the
    /// input wherever the unclipped value stayed inside the ±10 bound: the per-channel
    /// `(x - median)/mad * 0.04` normalisation and its inverse have to agree.
    func testNormalisationRoundTrips() throws {
        let img = smoothFrame(320, 192, channels: 3)
        let out = try GraXpertDenoise.denoise(img, strength: 1) { $0 }
        var worst: Float = 0
        for i in 0..<(img.data.count) { worst = max(worst, abs(out.data[i] - img.data[i])) }
        XCTAssertLessThan(worst, 1e-3, "normalisation does not round-trip (worst \(worst))")
    }

    /// One extreme pixel drives the unclipped normalisation far past the clip bound; the predictor must
    /// only ever be handed the clipped value, never the raw one.
    func testPredictorSeesClippedNormalisedTile() throws {
        let w = 320, h = 192
        var data = [Float](repeating: 0.5, count: h * w * 3)
        data[0] = 50  // an outlier at the first subsampled pixel
        let img = Image(width: w, height: h, channels: 3, data: data)
        var sawClipped = false
        _ = try GraXpertDenoise.denoise(img, strength: 0) { tile in
            for v in tile {
                XCTAssertGreaterThanOrEqual(v, -GraXpertDenoise.modelThreshold)
                XCTAssertLessThanOrEqual(v, GraXpertDenoise.modelThreshold)
                if abs(v) == GraXpertDenoise.modelThreshold { sawClipped = true }
            }
            return [Float](repeating: 0, count: tile.count)
        }
        XCTAssertTrue(sawClipped, "the ±10 clip bound never engaged on an extreme frame")
    }

    // MARK: - Blending

    /// `strength` blends the denoise back towards the original: 0 hands the frame straight back,
    /// 1 returns the denoise, and a zeroed denoise is the per-channel median.
    func testBlendStrength() throws {
        let w = 320, h = 192
        let img = smoothFrame(w, h, channels: 3)
        let zero: ([Float]) -> [Float] = { [Float](repeating: 0, count: $0.count) }

        let off = try GraXpertDenoise.denoise(img, strength: 0, predict: zero)
        for i in 0..<img.data.count {
            XCTAssertEqual(off.data[i], img.data[i], accuracy: 1e-6, "strength 0 did not hand the frame back")
        }

        let medians = (0..<3).map { subsampleMedian(img.data, w: w, h: h, channel: $0) }
        let full = try GraXpertDenoise.denoise(img, strength: 1, predict: zero)
        for c in 0..<3 {
            let off = c * h * w
            let plane = full.data[off ..< off + h * w]
            XCTAssertEqual(plane.first!, medians[c], accuracy: 1e-4, "strength 1 did not return the median")
            XCTAssertLessThan(plane.max()! - plane.min()!, 1e-5)
        }

        let half = try GraXpertDenoise.denoise(img, strength: 0.5, predict: zero)
        for c in 0..<3 {
            let off = c * h * w
            for p in 0..<(h * w) {
                let expected = min(1, max(0, medians[c] * 0.5 + img.data[off + p] * 0.5))
                XCTAssertEqual(half.data[off + p], expected, accuracy: 1e-4)
            }
        }
    }

    /// The final blend clamps to 0…1, so an over-bright denoise can never push a pixel out of range.
    func testBlendClampsToUnitRange() throws {
        let img = smoothFrame(320, 192, channels: 3)
        // A predictor that returns a large normalised value denormalises far above 1 (mad here is a
        // real spread, not the degenerate 1e-8 guard); the final clamp must pull every pixel into 0…1.
        let out = try GraXpertDenoise.denoise(img, strength: 1) { [Float](repeating: 100, count: $0.count) }
        for v in out.data {
            XCTAssertGreaterThanOrEqual(v, 0)
            XCTAssertLessThanOrEqual(v, 1)
        }
    }

    // MARK: - Mono frames

    /// A mono frame is replicated to RGB, denoised, and averaged back to a single channel.
    func testMonoRoundTrip() throws {
        let img = smoothFrame(320, 192, channels: 1)
        let out = try GraXpertDenoise.denoise(img, strength: 1) { $0 }
        XCTAssertEqual(out.channels, 1)
        XCTAssertEqual(out.data.count, img.data.count)
        var worst: Float = 0
        for i in 0..<img.data.count { worst = max(worst, abs(out.data[i] - img.data[i])) }
        XCTAssertLessThan(worst, 1e-3, "mono round-trip drifted (worst \(worst))")
    }
}