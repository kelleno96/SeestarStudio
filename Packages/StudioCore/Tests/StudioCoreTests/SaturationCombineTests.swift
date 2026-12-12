import XCTest
@testable import StudioCore

/// Saturation-aware combine: a frame's clipped pixels are excluded from that pixel's result while
/// unclipped frames still contribute, with the existing weights and rejection untouched.
final class SaturationCombineTests: XCTestCase {
    private func tmpDir(_ tag: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sat-\(tag)-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// One integration input. `clip` marks the raw frame's clipped pixels (values at the top of the
    /// normalised range), from which the ClipMask is derived exactly as the pipeline does.
    private func input(_ img: Image, clip: Image? = nil, dir: URL, name: String, weight: Float = 1) throws -> NormalizedInput {
        let cf = try CachedFrame.write(img, to: dir.appendingPathComponent("\(name).f16"))
        var inp = NormalizedInput(frame: cf, offset: [Float](repeating: 0, count: img.channels), scale: 1,
                                  target: [Float](repeating: 0, count: img.channels), weight: weight)
        if let clip { inp.clip = ClipMask.derive(from: clip) }
        return inp
    }

    func testOptionDefaultsOff() {
        XCTAssertFalse(IntegrationOptions().excludeClipped, "existing stacks must be unchanged by default")
    }

    /// The core case: a pixel clipped in the long exposure but clean in the short one comes from the
    /// short exposure, while background pixels still average both.
    func testClippedLongFramePixelComesFromCleanShortFrame() throws {
        let dir = try tmpDir("core")
        let w = 32
        var long = Image(width: w, height: w, channels: 1, fill: 0.05)     // "long" sub: blown core
        var short = Image(width: w, height: w, channels: 1, fill: 0.04)    // "short" sub: healthy core
        var longClip = Image(width: w, height: w, channels: 1, fill: 0)
        for y in 14...17 { for x in 14...17 {
            long.data[y * w + x] = 1.0
            short.data[y * w + x] = 0.5
            longClip.data[y * w + x] = 1.0
        } }
        let a = try input(long, clip: longClip, dir: dir, name: "long")
        let b = try input(short, dir: dir, name: "short")
        var o = IntegrationOptions(); o.excludeClipped = true; o.rejection = .none
        let r = try Integrator.integrate([a, b], options: o)
        for y in 14...17 { for x in 14...17 {
            XCTAssertEqual(r.image.data[y * w + x], 0.5, accuracy: 1e-6, "clipped value must not contribute")
        } }
        XCTAssertEqual(r.coverage.data[15 * w + 15], 1, "only the clean frame contributes at the core")
        XCTAssertEqual(r.image.data[0], 0.045, accuracy: 1e-3, "unsaturated pixels still average both frames")
        XCTAssertEqual(r.coverage.data[0], 2)
        XCTAssertEqual(r.rescuedPixels, 16, "the 4×4 blown core is exactly what got rescued")
    }

    /// Where every frame is clipped at a pixel, today's behaviour is kept: the pixel still gets a
    /// value (the usual combine of everything available) and is not counted as rescued.
    func testAllFramesClippedKeepsCurrentBehaviour() throws {
        let dir = try tmpDir("allclip")
        let w = 32
        var a = Image(width: w, height: w, channels: 1, fill: 0.05)
        var b = Image(width: w, height: w, channels: 1, fill: 0.05)
        var clipA = Image(width: w, height: w, channels: 1, fill: 0)
        var clipB = Image(width: w, height: w, channels: 1, fill: 0)
        for y in 14...17 { for x in 14...17 {
            a.data[y * w + x] = 1.0; b.data[y * w + x] = 0.8
            clipA.data[y * w + x] = 1.0; clipB.data[y * w + x] = 1.0
        } }
        let ia = try input(a, clip: clipA, dir: dir, name: "a")
        let ib = try input(b, clip: clipB, dir: dir, name: "b")
        var o = IntegrationOptions(); o.excludeClipped = true; o.rejection = .none
        let r = try Integrator.integrate([ia, ib], options: o)
        XCTAssertEqual(r.image[15, 15, 0], 0.9, accuracy: 1e-3, "fallback keeps today's average of all frames")
        XCTAssertEqual(r.coverage.data[15 * w + 15], 2)
        XCTAssertEqual(r.rescuedPixels, 0, "nothing was rescued when every frame is clipped there")
    }

    /// Clipping is per channel: a channel that does not clip still contributes everywhere.
    func testSingleChannelClippingOnlyAffectsThatChannel() throws {
        let dir = try tmpDir("1ch")
        let w = 32, n = w * w
        var long = Image(width: w, height: w, channels: 3, fill: 0.1)
        var short = Image(width: w, height: w, channels: 3, fill: 0.5)
        var longClip = Image(width: w, height: w, channels: 3, fill: 0)
        for y in 14...17 { for x in 14...17 {
            let i = y * w + x
            long.data[n + i] = 1.0            // only the green plane clips
            longClip.data[n + i] = 1.0
        } }
        let a = try input(long, clip: longClip, dir: dir, name: "long")
        let b = try input(short, dir: dir, name: "short")
        var o = IntegrationOptions(); o.excludeClipped = true; o.rejection = .none
        let r = try Integrator.integrate([a, b], options: o)
        let core = 15 * w + 15
        for c in 0..<3 {
            let expected: Float = c == 1 ? 0.5 : 0.3     // green from the short sub only; others average 0.1 & 0.5
            XCTAssertEqual(r.image.data[c * n + core], expected, accuracy: 1e-3, "channel \(c)")
        }
        XCTAssertEqual(r.rescuedPixels, 16, "a pixel counts once even when one channel rescued it")
    }

    /// With the option off, masks are ignored entirely: the result is bit-for-bit what the same
    /// inputs produce without any clip information.
    func testOptionOffIsBitForBitUnchanged() throws {
        let dir = try tmpDir("off")
        let w = 32
        var long = Image(width: w, height: w, channels: 1, fill: 0.05)
        var short = Image(width: w, height: w, channels: 1, fill: 0.04)
        var longClip = Image(width: w, height: w, channels: 1, fill: 0)
        for y in 14...17 { for x in 14...17 {
            long.data[y * w + x] = 1.0; short.data[y * w + x] = 0.5; longClip.data[y * w + x] = 1.0
        } }
        let withMask = try input(long, clip: longClip, dir: dir, name: "m")
        let noMask = try input(long, dir: dir, name: "n")
        let b = try input(short, dir: dir, name: "s")
        var o = IntegrationOptions(); o.rejection = .none   // excludeClipped defaults to false
        let rMasked = try Integrator.integrate([withMask, b], options: o)
        let rPlain = try Integrator.integrate([noMask, b], options: o)
        XCTAssertEqual(rMasked.image.data, rPlain.image.data)
        XCTAssertEqual(rMasked.rejectedHigh.data, rPlain.rejectedHigh.data)
        XCTAssertEqual(rMasked.coverage.data, rPlain.coverage.data)
        XCTAssertEqual(rMasked.image[15, 15, 0], 0.75, accuracy: 1e-6, "off: the clipped value still averages in")
        XCTAssertEqual(rMasked.rescuedPixels, 0)
    }

    /// Interaction with rejection: with clipping excluded first, the outlier never reaches the
    /// statistics, so sigma clipping has nothing left to reject there; with the option off the
    /// trail is still rejected as before.
    func testInteractionWithSigmaRejection() throws {
        let dir = try tmpDir("sigma")
        let w = 64
        func frames(clip: Bool) throws -> [NormalizedInput] {
            var inputs = [NormalizedInput]()
            for k in 0..<12 {
                var img = Image(width: w, height: w, channels: 1, fill: 0.1)
                var r = SplitMix(seed: UInt64(k + 10))
                for i in 0..<img.data.count { img.data[i] += 0.005 * r.gauss() }
                var clipImg: Image? = nil
                if k == 3 {
                    for x in 0..<w { img.data[32 * w + x] = 1.0 }   // saturated trail
                    if clip {
                        clipImg = Image(width: w, height: w, channels: 1, fill: 0)
                        for x in 0..<w { clipImg!.data[32 * w + x] = 1.0 }
                    }
                }
                inputs.append(try input(img, clip: clipImg, dir: dir, name: "s\(clip ? 1 : 0)-\(k)"))
            }
            return inputs
        }
        var o = IntegrationOptions(); o.rejection = .sigma; o.excludeClipped = true
        let r = try Integrator.integrate(try frames(clip: true), options: o)
        for x in 0..<w { XCTAssertEqual(r.image.data[32 * w + x], 0.1, accuracy: 0.01) }
        XCTAssertEqual(r.rejectedHigh.data[32 * w + 10], 0, "the clipped outlier was excluded before statistics")
        XCTAssertEqual(r.rescuedPixels, w, "the whole trail row was rescued")
        // Option off: unchanged legacy behaviour — the trail is rejected by sigma clipping.
        var o2 = IntegrationOptions(); o2.rejection = .sigma
        let r2 = try Integrator.integrate(try frames(clip: false), options: o2)
        XCTAssertGreaterThan(r2.rejectedHigh.data[32 * w + 10], 0)
        XCTAssertEqual(r2.rescuedPixels, 0)
    }

    /// ClipMask derives from the frame data itself at the top of the normalised range: uint16 maximum
    /// (exactly 1.0 from the FITS reader) clips, values below the tolerance do not.
    func testClipMaskDerivation() {
        var img = Image(width: 8, height: 4, channels: 3, fill: 0.5)
        img[3, 1, 1] = 1.0                                    // uint16 maximum
        img[5, 2, 2] = ClipMask.clipThreshold - 0.01          // just below tolerance
        let m = ClipMask.derive(from: img)
        XCTAssertTrue(m.isSet(channel: 1, pixel: 1 * 8 + 3))
        XCTAssertFalse(m.isSet(channel: 0, pixel: 1 * 8 + 3))
        XCTAssertFalse(m.isSet(channel: 2, pixel: 2 * 8 + 5))
        XCTAssertEqual(m.bits.count, (8 * 4 * 3 + 7) / 8)
    }
}