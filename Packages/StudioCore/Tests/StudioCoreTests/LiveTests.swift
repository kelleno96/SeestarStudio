import XCTest
@testable import StudioCore

final class LiveTests: XCTestCase {
    /// ImageBytes sends the first index (x) slowest; we must produce row-major output.
    func testImageBytesOrdering() throws {
        let W = 3, H = 2
        var d = Data()
        for v: Int32 in [1, 0, 0, 0, 44, 2, 8, 2, Int32(W), Int32(H), 0] { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        // pixel(x, y) = 10*x + y, sent x-major
        for x in 0..<W { for y in 0..<H { withUnsafeBytes(of: UInt16(10 * x + y).littleEndian) { d.append(contentsOf: $0) } } }
        let img = try AlpacaClient.parseImageBytes(d)
        XCTAssertEqual(img.width, W); XCTAssertEqual(img.height, H)
        for y in 0..<H { for x in 0..<W { XCTAssertEqual(img[x, y, 0] * 65535, Float(10 * x + y), accuracy: 0.01) } }
    }

    func testImageBytesError() {
        var d = Data()
        for v: Int32 in [1, 1031, 0, 0, 44, 0, 0, 0, 0, 0, 0] { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        d.append(contentsOf: Array("Not connected".utf8))
        XCTAssertThrowsError(try AlpacaClient.parseImageBytes(d)) { e in
            XCTAssertEqual((e as? AlpacaError)?.errorDescription, "Not connected")
        }
    }

    func testAltAzRoundTrip() {
        let site = Site(latitude: 37.3414, longitude: -121.6429)
        let date = Date(timeIntervalSince1970: 1_794_000_000)
        for (ra, dec) in [(10.0, 20.0), (200.0, -10.0), (38.9, 61.6), (300.0, 80.0)] {
            let h = Astro.altAz(SkyCoord(ra: ra, dec: dec), site: site, date: date)
            let back = Astro.equatorial(h, site: site, date: date)
            XCTAssertEqual(back.separation(SkyCoord(ra: ra, dec: dec)), 0, accuracy: 1e-6)
        }
    }

    /// Polaris sits at roughly the site latitude, due north.
    func testPolaris() {
        let site = Site(latitude: 37.3414, longitude: -121.6429)
        let h = Astro.altAz(SkyCoord(ra: 37.95, dec: 89.264), site: site, date: Date())
        XCTAssertEqual(h.alt, 37.34, accuracy: 0.8)
        XCTAssertTrue(h.az < 2 || h.az > 358)
    }

    /// Reference: at Lick Observatory on 2026-06-21 the Sun sets ≈ 03:32 UTC (20:32 PDT), sun altitude ≈ −0.8°.
    func testSunset() {
        let site = Site(latitude: 37.3414, longitude: -121.6429)
        let noonUTC = ISO8601DateFormatter().date(from: "2026-06-21T19:00:00Z")!
        let set = Astro.nextSunCrossing(altitude: -0.833, rising: false, site: site, from: noonUTC)!
        let expected = ISO8601DateFormatter().date(from: "2026-06-22T03:33:00Z")!
        XCTAssertEqual(set.timeIntervalSince(expected), 0, accuracy: 240)
    }
}

final class HorizonTests: XCTestCase {
    func testCameraModelCentreAndEdges() {
        let cam = WideCameraModel()
        let p = AltAz(alt: 30, az: 100)
        let c = cam.altAz(x: 1080, y: 1920, pointing: p)
        XCTAssertEqual(c.alt, 30, accuracy: 1e-6); XCTAssertEqual(c.az, 100, accuracy: 1e-6)
        let top = cam.altAz(x: 1080, y: 0, pointing: p)
        XCTAssertEqual(top.alt, 30 + cam.fieldHeight / 2, accuracy: 1e-6)    // up in the image = higher
        let right = cam.altAz(x: 2160, y: 1920, pointing: AltAz(alt: 0, az: 100))
        XCTAssertEqual(right.az, 100 + cam.fieldWidth / 2, accuracy: 1e-6)  // right = increasing azimuth
    }

    /// Synthetic frame: bright sky over a dark wall, with a small bright lamp on the wall.
    func frame(skyRows: Int, skyLevel: Float, lamp: Bool, exposure: Double, time: Date) -> HorizonSurvey.Frame {
        let W = 2160, H = 3840
        var d = [Float](repeating: 0.15, count: W * H)
        for y in 0..<skyRows { for x in 0..<W { d[y * W + x] = skyLevel } }
        if lamp { for y in 2400..<2480 { for x in 1000..<1080 { d[y * W + x] = 0.99 } } }
        return HorizonSurvey.Frame(cfa: Image(width: W, height: H, channels: 1, data: d), pointing: AltAz(alt: 18, az: 0), exposure: exposure, time: time)
    }

    func testSkyMaskDropsLampKeepsSky() {
        let f = frame(skyRows: 1200, skyLevel: 0.8, lamp: true, exposure: 0.01, time: Date())
        let m = HorizonSurvey.skyMask(f, floor: HorizonSurvey.skyFloor(for: f, among: [f]))
        let W = f.width
        XCTAssertTrue(m[20 * W + 100])                       // sky
        XCTAssertFalse(m[(2440 / 8) * W + 1040 / 8])         // lamp removed
        XCTAssertFalse(m[400 * W + 100])                     // wall
    }

    /// A frame that's all tree must not be called sky just because its brightest pixels are bright-ish.
    func testObstructedFrameUsesNeighbourSkyLevel() {
        let t = Date()
        let open = frame(skyRows: 1200, skyLevel: 0.7, lamp: false, exposure: 0.01, time: t)
        var tree = frame(skyRows: 0, skyLevel: 0, lamp: false, exposure: 0.12, time: t.addingTimeInterval(40))
        for i in stride(from: 0, to: tree.lum.count, by: 3) { tree.lum[i] = 0.45 }    // lit bark
        tree.p97 = 0.45; tree.skyLevel = 0.45
        let floor = HorizonSurvey.skyFloor(for: tree, among: [open, tree])
        XCTAssertGreaterThan(floor, 0.9)                     // real sky would be ~12× brighter at this exposure
        XCTAssertFalse(HorizonSurvey.skyMask(tree, floor: floor).contains(true))
    }

    /// Once the sweep outlives the ±5-minute window, the reference brightens to the whole sweep —
    /// a tree frame 20 minutes in must still see the sky frames from the start of the sweep.
    func testSkyFloorFallsBackToWholeSweep() {
        let t = Date()
        let open = frame(skyRows: 1200, skyLevel: 0.7, lamp: false, exposure: 0.01, time: t)
        var tree = frame(skyRows: 0, skyLevel: 0, lamp: false, exposure: 0.12, time: t.addingTimeInterval(1200))
        for i in stride(from: 0, to: tree.lum.count, by: 3) { tree.lum[i] = 0.45 }
        tree.p97 = 0.45; tree.skyLevel = 0.45
        let floor = HorizonSurvey.skyFloor(for: tree, among: [open, tree])
        XCTAssertGreaterThan(floor, 0.9)
    }

    func testMapQueries() {
        var m = HorizonMap()
        for alt in stride(from: 0.25, to: 90, by: 0.5) {
            for az in stride(from: 0.25, to: 360, by: 0.5) {
                // a 30°-high tree between azimuth 90 and 120, open elsewhere above 10°
                let blocked = alt < 10 || (az >= 90 && az < 120 && alt < 30)
                m.set(alt: alt, az: az, clear: blocked ? 0 : 1)
            }
        }
        XCTAssertTrue(m.isClear(AltAz(alt: 45, az: 100)))
        XCTAssertFalse(m.isClear(AltAz(alt: 20, az: 100)))
        XCTAssertTrue(m.isClear(AltAz(alt: 20, az: 200)))
        XCTAssertFalse(m.isClear(AltAz(alt: 5, az: 200)))
        let prof = m.horizonProfile()
        XCTAssertEqual(prof[100], 30, accuracy: 0.6)
        XCTAssertEqual(prof[200], 10, accuracy: 0.6)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("hz-test.json")
        try? m.save(url)
        let back = HorizonMap.load(url)
        XCTAssertEqual(back?.cells == m.cells, true)
        XCTAssertEqual(back?.resolution, m.resolution)
    }
}

final class PlannerTests: XCTestCase {
    func testPlanAvoidsObstruction() {
        let site = Site(latitude: 37.3414, longitude: -121.6429)
        // A 40°-tall tree across the whole east (az 45–135); open above 15° elsewhere.
        var hz = HorizonMap()
        for alt in stride(from: 0.25, to: 90, by: 0.5) {
            for az in stride(from: 0.25, to: 360, by: 0.5) {
                hz.set(alt: alt, az: az, clear: (az > 45 && az < 135 && alt < 40) ? 0 : 1)
            }
        }
        let now = ISO8601DateFormatter().date(from: "2026-11-12T03:00:00Z")!   // 7 pm PST
        let m42 = PlanTarget(name: "M 42", coord: SkyCoord(ra: 83.82, dec: -5.39), wantedMinutes: 600)   // rises in the east
        let plan = NightPlanner.plan(targets: [m42], site: site, horizon: hz, now: now)
        XCTAssertFalse(plan.blocks.isEmpty)
        for b in plan.blocks {
            // every scheduled moment must be in clear sky
            var t = b.start
            while t < b.end {
                let h = Astro.altAz(m42.coord, site: site, date: t.addingTimeInterval(150))
                XCTAssertTrue(hz.isClear(h), "scheduled behind the tree at \(t): alt \(h.alt) az \(h.az)")
                t = t.addingTimeInterval(plan.step)
            }
        }
        // Without the tree it would start earlier.
        let open = NightPlanner.plan(targets: [m42], site: site, horizon: nil, now: now)
        XCTAssertLessThan(open.blocks.first!.start, plan.blocks.first!.start)
        XCTAssertLessThan(plan.end.timeIntervalSince(plan.start), 14 * 3600)
    }
}

final class RigStatusTests: XCTestCase {
    /// In equatorial mode the parked pose points at the pole (altitude ≈ −latitude), not −90°,
    /// so AtHome is what marks the arm folded there.
    func testArmClosedCoversEquatorialPark() {
        var equatorialPark = RigStatus()
        equatorialPark.atHome = true
        equatorialPark.altitude = -37.34
        XCTAssertTrue(equatorialPark.armClosed)
        var altAzPark = RigStatus()
        altAzPark.altitude = -89.9
        XCTAssertTrue(altAzPark.armClosed)
        var open = RigStatus()
        open.altitude = 45; open.azimuth = 180
        XCTAssertFalse(open.armClosed)
        XCTAssertFalse(RigStatus().armClosed)          // nothing reported yet
    }
}

final class MoonPlanTests: XCTestCase {
    /// A target sitting on a full moon must not be scheduled while moon avoidance is on, and must be
    /// when it's off. Uses the same full-moon instant the phase test pins down.
    func testAvoidMoonBlocksTargetOnTheMoon() {
        let site = Site(latitude: 37.3414, longitude: -121.6429)
        let full = ISO8601DateFormatter().date(from: "2026-10-26T04:12:00Z")!
        XCTAssertGreaterThan(Astro.moonIllumination(full), 0.9)
        let moonUp = Astro.altAz(Astro.moon(full), site: site, date: full)
        XCTAssertGreaterThan(moonUp.alt, 15, "test premise: the full moon must be well up at this site & time")
        let onMoon = PlanTarget(name: "OnTheMoon", coord: Astro.moon(full), wantedMinutes: 600)
        var o = NightPlanner.Options()
        o.avoidMoon = true; o.step = 60; o.minBlockMinutes = 1; o.endAt = full.addingTimeInterval(3600)
        let blocked = NightPlanner.plan(targets: [onMoon], site: site, horizon: nil, now: full, options: o)
        XCTAssertTrue(blocked.blocks.isEmpty, "a target on a 90 %+ lit moon within 30° must not be scheduled")
        o.avoidMoon = false
        let open = NightPlanner.plan(targets: [onMoon], site: site, horizon: nil, now: full, options: o)
        XCTAssertFalse(open.blocks.isEmpty)
    }

    /// Far from the moon, avoidance must not change anything.
    func testAvoidMoonIgnoresDistantTargets() {
        let site = Site(latitude: 37.3414, longitude: -121.6429)
        let full = ISO8601DateFormatter().date(from: "2026-10-26T04:12:00Z")!
        let m31 = PlanTarget(name: "M 31", coord: SkyCoord(ra: 10.68, dec: 41.27), wantedMinutes: 60)
        var o = NightPlanner.Options()
        o.avoidMoon = true; o.step = 300
        let a = NightPlanner.plan(targets: [m31], site: site, horizon: nil, now: full, options: o)
        o.avoidMoon = false
        let b = NightPlanner.plan(targets: [m31], site: site, horizon: nil, now: full, options: o)
        XCTAssertEqual(a.blocks.map(\.minutes), b.blocks.map(\.minutes))
    }
}

final class SettleTests: XCTestCase {
    /// After switching targets the first `settleMinutes` are slew + plate-solve, not integration: a target
    /// that wants 1 minute gets a 1 + 3 minute block when settle is 3 minutes.
    func testSettleTimeIsAccountedFor() {
        let site = Site(latitude: 37.3414, longitude: -121.6429)
        let now = ISO8601DateFormatter().date(from: "2026-11-12T03:30:00Z")!
        var o = NightPlanner.Options()
        o.step = 60; o.minBlockMinutes = 1; o.settleMinutes = 3; o.endAt = now.addingTimeInterval(3600)
        let a = PlanTarget(name: "A", coord: SkyCoord(ra: 10.68, dec: 41.27), wantedMinutes: 1)
        let b = PlanTarget(name: "B", coord: SkyCoord(ra: 2.5, dec: 30.0), wantedMinutes: 1)
        let p = NightPlanner.plan(targets: [a, b], site: site, horizon: nil, now: now, options: o)
        XCTAssertEqual(p.blocks.count, 2)
        for blk in p.blocks { XCTAssertEqual(blk.minutes, 4, accuracy: 0.01) }
        // Without settle the same runs are 1 minute each.
        o.settleMinutes = 0
        let q = NightPlanner.plan(targets: [a, b], site: site, horizon: nil, now: now, options: o)
        XCTAssertEqual(q.blocks.count, 2)
        for blk in q.blocks { XCTAssertEqual(blk.minutes, 1, accuracy: 0.01) }
    }
}

final class PlanTestRunTests: XCTestCase {
    /// A short test run ends when asked, not at dawn.
    func testEndAtClampsPlan() {
        let site = Site(latitude: 37.3414, longitude: -121.6429)
        let now = ISO8601DateFormatter().date(from: "2026-11-12T03:30:00Z")!   // 7:30 pm PST, dark
        var o = NightPlanner.Options()
        o.endAt = now.addingTimeInterval(300); o.step = 60; o.minBlockMinutes = 1
        let m31 = PlanTarget(name: "M 31", coord: SkyCoord(ra: 10.68, dec: 41.27))
        let p = NightPlanner.plan(targets: [m31], site: site, horizon: nil, now: now, options: o)
        XCTAssertEqual(p.end.timeIntervalSince(now), 300, accuracy: 1)
        XCTAssertEqual(p.blocks.count, 1)
        XCTAssertEqual(p.blocks.first?.minutes ?? 0, 5, accuracy: 0.01)
    }
}

final class PrecessionTests: XCTestCase {
    func testPrecessionRoundTripAndMagnitude() {
        let d = ISO8601DateFormatter().date(from: "2026-11-12T03:30:00Z")!
        let m31 = SkyCoord(ra: 10.6847, dec: 41.2690)
        let now = Astro.toJNow(m31, date: d)
        XCTAssertEqual(Astro.toJ2000(now, date: d).separation(m31), 0, accuracy: 1e-9)
        // ~26.9 years of precession: M 31 moves ≈ +0.37° in RA and +0.15° in Dec (Stellarium JNow 11.06°, +41.42°).
        XCTAssertEqual(now.ra, 11.06, accuracy: 0.03)
        XCTAssertEqual(now.dec, 41.42, accuracy: 0.03)
    }
}

final class MoonTests: XCTestCase {
    /// Full moon 2026-10-26 ~04:12 UTC (moon opposite the sun); new moon 2026-11-09 ~07:02 UTC.
    func testMoonPhase() {
        let f = ISO8601DateFormatter()
        XCTAssertGreaterThan(Astro.moonIllumination(f.date(from: "2026-10-26T04:12:00Z")!), 0.98)
        XCTAssertLessThan(Astro.moonIllumination(f.date(from: "2026-11-09T07:02:00Z")!), 0.02)
    }
}

final class DarkNeedTests: XCTestCase {
    func testNeedsDarksByGainAndTemperature() {
        let u = URL(fileURLWithPath: "/tmp/x.fit")
        let lib = [DarkInfo(url: u, exposure: 10, temperature: 16, date: nil, gain: 200),
                   DarkInfo(url: u, exposure: 20, temperature: 27.9, date: nil, gain: nil)]   // nil = Seestar default 200
        XCTAssertFalse(DarkLibrary.needsDarks(temperature: 15.2, gain: 200, in: lib))   // within 1° of the range
        XCTAssertTrue(DarkLibrary.needsDarks(temperature: 14.9, gain: 200, in: lib))    // colder than any dark − 1°
        XCTAssertTrue(DarkLibrary.needsDarks(temperature: 29.0, gain: 200, in: lib))
        XCTAssertTrue(DarkLibrary.needsDarks(temperature: 20, gain: 80, in: lib))       // no gain-80 darks at all
        XCTAssertEqual(DarkLibrary.matching(gain: 200, in: lib).count, 2)
        XCTAssertEqual(DarkInfo.from(URL(fileURLWithPath: "/tmp/MasterDark_10_15.0s_14.6C_g80_20261111-230000.fit"))?.temperature, 14.6)
    }

    /// Measured on the 2026-12-06 equatorial sweep: east of the meridian the image is rolled one way, west the other.
    func testParallacticAngle() {
        XCTAssertEqual(Astro.parallacticAngle(AltAz(alt: 18, az: 180), latitude: 37.34), 0, accuracy: 1e-6)
        XCTAssertEqual(Astro.parallacticAngle(AltAz(alt: 18, az: 30), latitude: 37.34), -47, accuracy: 1)
        XCTAssertEqual(Astro.parallacticAngle(AltAz(alt: 18, az: 330), latitude: 37.34), 47, accuracy: 1)
    }

    /// A frame shot on an equatorial wedge is rolled; once de-rotated it must classify like the upright one —
    /// sky above, wall below — and project to the same altitudes.
    func testRolledFrameClassifiesUpright() {
        let W = 2160, H = 3840, roll = 50.0
        var d = [Float](repeating: 0.15, count: W * H)
        // Sky = everything above a horizon line through the centre, as seen by a sensor rolled by `roll`.
        let r = roll * .pi / 180
        for y in 0..<H { for x in 0..<W {
            let u = Double(x) - Double(W) / 2, v = -(Double(y) - Double(H) / 2)
            let up = u * sin(r) + v * cos(r)          // true "up" component of this sensor pixel
            if up > 0 { d[y * W + x] = 0.8 }
        } }
        let f = HorizonSurvey.Frame(cfa: Image(width: W, height: H, channels: 1, data: d), pointing: AltAz(alt: 30, az: 100),
                                    exposure: 0.01, time: Date(), roll: roll)
        XCTAssertGreaterThan(f.width, W / 8)          // canvas grew to hold the tilted frame
        let m = HorizonSurvey.skyMask(f, floor: 0)
        var acc = HorizonSurvey.Accumulator()
        acc.add(f, mask: m)
        XCTAssertEqual(acc.map.clear(alt: 40, az: 100) ?? -1, 1, accuracy: 0.05)   // above the line
        XCTAssertEqual(acc.map.clear(alt: 20, az: 100) ?? -1, 0, accuracy: 0.05)   // below it
        XCTAssertEqual(acc.map.clear(alt: 45, az: 85) ?? -1, 1, accuracy: 0.05)
    }

    func testExposureLadder() {
        XCTAssertEqual(HorizonSurvey.setting(effective: 0.1).gain, 80)
        let n = HorizonSurvey.setting(effective: 150)
        XCTAssertEqual(n.gain, 400)
        XCTAssertEqual(n.seconds * HorizonSurvey.gainFactor(400), 150, accuracy: 1e-6)
        XCTAssertLessThan(HorizonSurvey.exposureGuess(sunAltitude: 0), 0.1)
        XCTAssertEqual(HorizonSurvey.exposureGuess(sunAltitude: -18), 100)
    }

    /// A rolled frame with sky above a horizon line through its centre lands in the panorama upright:
    /// bright above the pointing's altitude, dark below, at the right azimuth.
    func testPanoramaProjectsRolledFrame() {
        let W = 2160, H = 3840, roll = 40.0, r = roll * .pi / 180
        var d = [Float](repeating: 0.07, count: W * H)
        for y in 0..<H { for x in 0..<W {
            let u = Double(x) - Double(W) / 2, v = -(Double(y) - Double(H) / 2)
            if u * sin(r) + v * cos(r) > 0 { d[y * W + x] = 0.6 }
        } }
        var pano = SkyPanorama()
        XCTAssertTrue(pano.add(cfa: Image(width: W, height: H, channels: 1, data: d), pointing: AltAz(alt: 30, az: 200),
                               roll: roll, effectiveExposure: 1, bias: 0.0625))
        XCTAssertFalse(pano.add(cfa: Image(width: W, height: H, channels: 1, data: d), pointing: AltAz(alt: 30, az: 230),
                                roll: roll, effectiveExposure: 1, bias: 0.0625))      // byte-identical repeat is refused
        func level(_ alt: Double, _ az: Double) -> Float {
            let p = SkyPanorama.point(alt: alt, az: az), i = Int(p.y) * SkyPanorama.width + Int(p.x)
            return pano.acc[i * 3 + 1] / pano.weight[i]
        }
        XCTAssertGreaterThan(level(38, 200), 0.4)
        XCTAssertLessThan(level(22, 200), 0.05)
        XCTAssertGreaterThan(level(40, 188), 0.4)
    }

    /// Obstructions stand on the ground: a "not sky" island floating in the sky is turned back into sky.
    func testFloatingObstructionsAreDropped() {
        var pano = SkyPanorama()
        for i in 0..<pano.weight.count { pano.weight[i] = 1 }
        var sky = [Float](repeating: 0.9, count: pano.weight.count)
        let PW = SkyPanorama.width
        func block(alt: ClosedRange<Double>, az: ClosedRange<Double>) {
            for y in 0..<SkyPanorama.height { for x in 0..<PW {
                let h = SkyPanorama.altAz(x: Double(x) + 0.5, y: Double(y) + 0.5)
                if alt.contains(h.alt) && az.contains(h.az) { sky[y * PW + x] = 0.1 }
            } }
        }
        block(alt: -10...25, az: 100...140)     // a tree, rooted below the horizon
        block(alt: 50...60, az: 200...220)      // a floating blob
        let out = pano.groundedObstructions(sky)
        let tree = SkyPanorama.point(alt: 20, az: 120), blob = SkyPanorama.point(alt: 55, az: 210)
        XCTAssertLessThan(out[Int(tree.y) * PW + Int(tree.x)], 0.5)
        XCTAssertGreaterThan(out[Int(blob.y) * PW + Int(blob.x)], 0.5)
    }

    func testSafeTensorsReader() throws {
        let header = #"{"a.weight":{"dtype":"F32","shape":[2,2],"data_offsets":[0,16]},"__metadata__":{"format":"pt"}}"#
        var d = Data()
        var n = UInt64(header.utf8.count); d.append(Data(bytes: &n, count: 8)); d.append(Data(header.utf8))
        for v: Float in [1, 2, 3, 4] { var x = v; d.append(Data(bytes: &x, count: 4)) }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("t.safetensors")
        try d.write(to: url)
        let t = try SafeTensors(url: url).floats("a.weight")
        XCTAssertEqual(t.shape, [2, 2]); XCTAssertEqual(t.values, [1, 2, 3, 4])
    }

    func testAutoPlannerQualityAndFilters() {
        let cat = Catalogs.shared.deepSky
        func obj(_ n: String) -> DeepSkyObject { cat.first { $0.n == n }! }
        let m42 = AutoPlanner.quality(obj("NGC 1976")).0, faint = AutoPlanner.quality(obj("IC 4")).0
        XCTAssertGreaterThan(m42, 1.2); XCTAssertLessThan(faint, 0.25)
        XCTAssertEqual(AutoPlanner.preferredFilter(for: obj("NGC 7000")), "LP")
        XCTAssertEqual(AutoPlanner.preferredFilter(for: obj("NGC 224")), "IR")
        XCTAssertEqual(AutoPlanner.preferredFilter(for: obj("NGC 1432")), "IR")       // Pleiades haze is reflection
        // A bright Moon close by hurts a galaxy more than an emission nebula.
        let g = AutoPlanner.quality(obj("NGC 891"), moonLit: 0.9, moonSeparation: 10).0 / AutoPlanner.quality(obj("NGC 891")).0
        let e = AutoPlanner.quality(obj("NGC 7000"), moonLit: 0.9, moonSeparation: 10).0 / AutoPlanner.quality(obj("NGC 7000")).0
        XCTAssertLessThan(g, e)
    }

    /// With the whole southern half of the sky blocked, every scheduled minute must be in clear (northern) sky,
    /// and every pick gets a worthwhile stretch.
    func testAutoPlannerAvoidsBlockedSky() {
        var map = HorizonMap()
        for alt in stride(from: 0.25, to: 90, by: 0.5) { for az in stride(from: 0.25, to: 360, by: 0.5) {
            map.set(alt: alt, az: az, clear: (az > 90 && az < 270) ? 0 : 1)
        } }
        let site = Site(latitude: 37.34, longitude: -121.64)
        let now = ISO8601DateFormatter().date(from: "2026-12-07T03:00:00Z")!
        let r = AutoPlanner.plan(site: site, horizon: map, now: now, variety: .balanced)
        XCTAssertFalse(r.picks.isEmpty)
        for b in r.plan.blocks {
            let c = r.targets.first { $0.name == b.target }!.coord
            var t = b.start.addingTimeInterval(240)          // past the settle
            while t < b.end {
                let h = Astro.altAz(c, site: site, date: t)
                XCTAssert(h.az <= 90.5 || h.az >= 269.5, "\(b.target) at az \(h.az)")
                t = t.addingTimeInterval(600)
            }
        }
        for p in r.picks { XCTAssertGreaterThanOrEqual(p.minutes, 60, p.title) }
    }
}

final class FramingTests: XCTestCase {
    func testTangentRoundTrip() {
        let c = SkyCoord(ra: 10.68, dec: 41.27)
        let p = Framing.offset(c, east: 0.9, north: -0.4)
        let t = Framing.tangent(p, about: c)
        XCTAssertEqual(t.east, 0.9, accuracy: 1e-9); XCTAssertEqual(t.north, -0.4, accuracy: 1e-9)
        XCTAssertGreaterThan(p.ra, c.ra, "east is increasing RA")
    }

    /// One frame is one panel; 2×2 is four; 1.5 across is two.
    func testPanelLayout() {
        let c = SkyCoord(ra: 10.68, dec: 41.27)
        XCTAssertEqual(Framing().panels(c, frameAngle: 0).count, 1)
        XCTAssertEqual(Framing(angle: 30).panels(c, frameAngle: 30).count, 1)
        XCTAssertEqual(Framing(width: 2, height: 2).panels(c, frameAngle: 0).count, 4)
        XCTAssertEqual(Framing(width: 1.5, height: 1).panels(c, frameAngle: 0).count, 2)
        // Panels follow the picture's turn: a turned 2 × 2 is still four panels, and the turn is reported.
        XCTAssertEqual(Framing(angle: 45, width: 2, height: 2).panels(c, frameAngle: 0).count, 4)
        XCTAssertEqual(Framing(angle: 45).misalignment(frameAngle: 0), 45, accuracy: 1e-9)
        XCTAssertEqual(Framing(angle: 170).misalignment(frameAngle: 0), 10, accuracy: 1e-9)
        // 2×2 panels are spaced less than a frame apart (they overlap) but more than the stacker's panel radius.
        let p = Framing(width: 2, height: 2).panels(c, frameAngle: 0)
        let d = p[0].separation(p[1])
        XCTAssertLessThan(d, Framing.fieldShort / 60); XCTAssertGreaterThan(d, Framing.fieldShort / 60 * 0.5)
        // A shifted picture moves the aim.
        let t = PlanTarget(name: "x", coord: c, framing: Framing(offsetEast: 30))
        XCTAssertEqual(t.aim.separation(c), 0.5, accuracy: 0.01)
    }

    /// On alt-az the frame turns with the parallactic angle; on the wedge it stays on north.
    func testFrameAngle() {
        let site = Site(latitude: 37.34, longitude: -121.64)
        let d = ISO8601DateFormatter().date(from: "2026-12-09T05:00:00Z")!
        let c = SkyCoord(ra: 10.68, dec: 41.27)
        XCTAssertEqual(Framing.frameAngle(c, site: site, date: d, equatorial: true), 0)
        let q = Framing.frameAngle(c, site: site, date: d, equatorial: false)
        XCTAssertEqual(q, Astro.parallacticAngle(Astro.altAz(c, site: site, date: d), latitude: site.latitude), accuracy: 1e-9)
    }
}

final class TonightTests: XCTestCase {
    /// Objects come back best first, one per field, and with the southern sky blocked nothing southern is clear.
    func testTonightRespectsHorizon() {
        var map = HorizonMap()
        for alt in stride(from: 0.25, to: 90, by: 0.5) { for az in stride(from: 0.25, to: 360, by: 0.5) {
            map.set(alt: alt, az: az, clear: (az > 90 && az < 270) ? 0 : 1)
        } }
        let site = Site(latitude: 37.34, longitude: -121.64)
        let now = ISO8601DateFormatter().date(from: "2026-12-09T04:00:00Z")!
        let t = Tonight.compute(site: site, horizon: map, now: now)
        XCTAssertFalse(t.objects.isEmpty)
        XCTAssertEqual(t.objects.map(\.score), t.objects.map(\.score).sorted(by: >))
        for o in t.objects.prefix(40) {
            for i in 0..<t.grid.n where o.clear[i] >= Float(t.minClear) {
                let h = Astro.altAz(o.coord, site: site, date: t.grid.mid(i))
                XCTAssertFalse(h.az > 92 && h.az < 268, "\(o.name) clear at az \(h.az)")
            }
        }
        for (i, a) in t.objects.enumerated() { for b in t.objects[(i + 1)...].prefix(50) {
            XCTAssertGreaterThanOrEqual(a.coord.separation(b.coord), 0.6)
        } }
        let mid = t.grid.mid(t.grid.n / 2)
        XCTAssertTrue(t.clear(at: mid).allSatisfy { $0.isClear(t.step(at: mid)!, minClear: t.minClear) })
    }

    /// A pick spelt differently from the catalogue ("M 31" vs "M31") stays on the plan under your name.
    func testPinnedSurvivesDedup() {
        let site = Site(latitude: 37.34, longitude: -121.64)
        let now = ISO8601DateFormatter().date(from: "2026-12-09T04:00:00Z")!
        let m31 = PlanTarget(name: "M 31", coord: SkyCoord(ra: 10.68, dec: 41.27))
        let r = AutoPlanner.plan(site: site, horizon: nil, now: now, pinned: [m31])
        XCTAssertTrue(r.picks.contains { $0.target.name == "M 31" })
        XCTAssertFalse(r.picks.contains { $0.target.name == "M31" })
    }
}

final class SetTimesTests: XCTestCase {
    let site = Site(latitude: 37.34, longitude: -121.64)
    let now = ISO8601DateFormatter().date(from: "2026-12-09T03:00:00Z")!    // 7 pm PST

    // Slots are minutes past local noon, so run these as if at the site: CI machines are on UTC.
    private var savedZone: TimeZone!
    override func setUp() { savedZone = NSTimeZone.default; NSTimeZone.default = TimeZone(identifier: "America/Los_Angeles")! }
    override func tearDown() { NSTimeZone.default = savedZone }

    func testSlotMath() {
        let m = TimeSlot.merged([TimeSlot(from: 600, to: 660), TimeSlot(from: 650, to: 700), TimeSlot(from: 800, to: 820)])
        XCTAssertEqual(m, [TimeSlot(from: 600, to: 700), TimeSlot(from: 800, to: 820)])
        let cut = TimeSlot.subtract([TimeSlot(from: 600, to: 700)], TimeSlot(from: 630, to: 640))
        XCTAssertEqual(cut, [TimeSlot(from: 600, to: 630), TimeSlot(from: 640, to: 700)])
        // A night that starts after midnight still belongs to the evening before.
        var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        let lateStart = ISO8601DateFormatter().date(from: "2026-12-09T09:30:00Z")!      // 01:30 local
        let noon = TimeSlot.noon(of: lateStart, calendar: cal)
        XCTAssertEqual(lateStart.timeIntervalSince(noon) / 60, 810, accuracy: 0.01)
    }

    /// A target with set times is imaged exactly then; others fill the rest, and twice works.
    func testSetTimesAreHonoured() {
        let noon = TimeSlot.noon(of: now)
        // M31 high in the evening; M42 later. Ask for M42 early (behind nothing: no sky map) and again later.
        let slotA = TimeSlot(from: 10 * 60, to: 11 * 60)        // 22:00–23:00
        let slotB = TimeSlot(from: 13 * 60, to: 13 * 60 + 30)   // 01:00–01:30
        let m42 = PlanTarget(name: "M42", coord: SkyCoord(ra: 83.82, dec: -5.39), slots: [slotA, slotB])
        let m31 = PlanTarget(name: "M31", coord: SkyCoord(ra: 10.68, dec: 41.27), wantedMinutes: 600)
        let p = NightPlanner.plan(targets: [m31, m42], site: site, horizon: nil, now: now)
        let m42Blocks = p.blocks.filter { $0.target == "M42" }
        XCTAssertEqual(m42Blocks.count, 2)
        XCTAssertEqual(m42Blocks[0].start.timeIntervalSince(slotA.dates(noon: noon).start), 0, accuracy: 1)
        XCTAssertEqual(m42Blocks[0].end.timeIntervalSince(slotA.dates(noon: noon).end), 0, accuracy: 1)
        XCTAssertEqual(m42Blocks[1].minutes, 30, accuracy: 0.01)
        // M31 never overlaps M42's times, and blocks come in time order.
        for b in p.blocks where b.target == "M31" {
            for f in m42Blocks { XCTAssertTrue(b.end <= f.start || b.start >= f.end) }
        }
        XCTAssertTrue(p.blocks.contains { $0.target == "M31" })
        XCTAssertEqual(p.blocks.map(\.start), p.blocks.map(\.start).sorted())
        // The auto planner keeps your set times too.
        let r = AutoPlanner.plan(site: site, horizon: nil, now: now, pinned: [m42])
        XCTAssertEqual(r.plan.blocks.filter { $0.target == "M42" }.count, 2)
    }

    /// Set times are kept to the minute even when the planner's grid doesn't line up with them.
    func testSetTimesAreExactOffGrid() {
        let start = now.addingTimeInterval(7 * 60)                    // grid steps at :07, :12, …
        let noon = TimeSlot.noon(of: start)
        let slot = TimeSlot(from: 11 * 60, to: 12 * 60)                // 23:00–00:00
        let m42 = PlanTarget(name: "M42", coord: SkyCoord(ra: 83.82, dec: -5.39), slots: [slot])
        let m31 = PlanTarget(name: "M31", coord: SkyCoord(ra: 10.68, dec: 41.27), wantedMinutes: 600)
        let p = NightPlanner.plan(targets: [m31, m42], site: site, horizon: nil, now: start)
        let b = p.blocks.first { $0.target == "M42" }!
        XCTAssertEqual(b.start.timeIntervalSince(slot.dates(noon: noon).start), 0, accuracy: 1)
        XCTAssertEqual(b.end.timeIntervalSince(slot.dates(noon: noon).end), 0, accuracy: 1)
        for o in p.blocks where o.target == "M31" { XCTAssertTrue(o.end <= b.start || o.start >= b.end) }
    }
}

final class SubLengthTests: XCTestCase {
    // Sub-length stretches are minutes past local noon, like slots: run these as if at the site.
    private var savedZone: TimeZone!
    override func setUp() { savedZone = NSTimeZone.default; NSTimeZone.default = TimeZone(identifier: "America/Los_Angeles")! }
    override func tearDown() { NSTimeZone.default = savedZone }

    /// "10 s for the first hour, then 60 s": the first hour covers its own start, the next minute the second
    /// stretch, and each end hands over exactly once.
    func testSelectionAndBoundaries() {
        let segs = [ExposureSegment(from: 630, to: 690, seconds: 10), ExposureSegment(from: 690, to: 840, seconds: 60)]
        XCTAssertEqual(SubLength.pick(segs, at: 629.999), nil)
        XCTAssertEqual(SubLength.pick(segs, at: 630), 10)
        XCTAssertEqual(SubLength.pick(segs, at: 660), 10)
        XCTAssertEqual(SubLength.pick(segs, at: 689.999), 10)
        XCTAssertEqual(SubLength.pick(segs, at: 690), 60)          // the boundary belongs to the next stretch
        XCTAssertEqual(SubLength.pick(segs, at: 839.9), 60)
        XCTAssertEqual(SubLength.pick(segs, at: 840), nil)
        // …and the run's sub length covers the moments nothing does.
        XCTAssertEqual(SubLength.pick(segs, at: 600, fallback: 15), 15)
        XCTAssertEqual(SubLength.pick(segs, at: 900, fallback: 15), 15)
    }

    /// No schedule at all (nil, as stored before this existed, or an empty one) is the run's sub length all night.
    func testEmptyScheduleFallsBack() {
        for segs: [ExposureSegment]? in [nil, [], [ExposureSegment(from: 630, to: 630, seconds: 10)]] {
            for m in [0.0, 630.0, 700.0, 1440.0] { XCTAssertEqual(SubLength.pick(segs, at: m, fallback: 30), 30) }
        }
        var t = PlanTarget(name: "M42", coord: SkyCoord(ra: 83.82, dec: -5.39))
        XCTAssertFalse(t.hasExposureSegments)
        XCTAssertNil(t.exposureSeconds(at: 700))
        t.exposureSegments = ExposureSegment.normalized([ExposureSegment(from: 630, to: 690, seconds: 10)])
        XCTAssertTrue(t.hasExposureSegments)
        XCTAssertEqual(t.exposureSeconds(at: 660), 10)
        XCTAssertNil(t.exposureSeconds(at: 700))
    }

    /// Stretches that don't cover the whole block: the gaps keep the run's sub length, so a change partway
    /// through the night leaves the rest of it alone.
    func testPartCoveredBlock() {
        let t = PlanTarget(name: "M42", coord: SkyCoord(ra: 83.82, dec: -5.39),
                           exposureSegments: [ExposureSegment(from: 645, to: 705, seconds: 10)])
        // A block from 22:30 to 01:00: short subs for its first half hour, the run's length after.
        for (minutes, want) in [(630.0, 15.0), (644.9, 15.0), (645.0, 10.0), (704.0, 10.0), (705.0, 15.0), (780.0, 15.0)] {
            XCTAssertEqual(SubLength.pick(t.exposureSegments, at: minutes, fallback: 15), want)
        }
        // Where two stretches overlap the earlier one wins, and a stretch is picked by its own clock, not the order given.
        let overlap = [ExposureSegment(from: 660, to: 720, seconds: 60), ExposureSegment(from: 630, to: 690, seconds: 10)]
        XCTAssertEqual(SubLength.pick(overlap, at: 665, fallback: 15), 10)
        XCTAssertEqual(SubLength.pick(overlap, at: 700, fallback: 15), 60)
    }

    /// Stretches are tidied before use: unusable ones dropped, order and touching equals put right.
    func testNormalization() {
        let n = ExposureSegment.normalized([
            ExposureSegment(from: 700, to: 760, seconds: 60),
            ExposureSegment(from: 630, to: 690, seconds: 10),
            ExposureSegment(from: 690, to: 700, seconds: 60),
            ExposureSegment(from: 760, to: 800, seconds: 60),
            ExposureSegment(from: 800, to: 790, seconds: 5),      // runs backwards
            ExposureSegment(from: 500, to: 560, seconds: 0),      // asks for nothing
        ])
        XCTAssertEqual(n, [ExposureSegment(from: 630, to: 690, seconds: 10), ExposureSegment(from: 690, to: 800, seconds: 60)])
        // The same on the slot clock a plan's times use.
        XCTAssertEqual(ExposureSegment(slot: TimeSlot(from: 630, to: 690), seconds: 10), ExposureSegment(from: 630, to: 690, seconds: 10))
    }

    /// A date and the night's noon pick the same stretch as its minutes, so a run can ask per sub.
    func testPicksFromClockTime() {
        let now = ISO8601DateFormatter().date(from: "2026-12-09T03:00:00Z")!    // 7 pm PST
        let noon = TimeSlot.noon(of: now)
        let segs = [ExposureSegment(from: 630, to: 690, seconds: 10)]           // 22:30–23:30 local
        XCTAssertEqual(SubLength.pick(segs, at: noon.addingTimeInterval(660 * 60), noon: noon, fallback: 15), 10)
        XCTAssertEqual(SubLength.pick(segs, at: now, noon: noon, fallback: 15), 15)
    }

    /// Plans are stored in UserDefaults, so one written before this field existed has to decode with no
    /// schedule rather than fail and lose the night.
    func testLegacyTargetDecodesWithoutSchedule() throws {
        let legacy = """
        [{"name":"M42","coord":{"ra":83.82,"dec":-5.39},"wantedMinutes":120,"filter":"LP","slots":[{"from":630,"to":690}]},
          {"name":"M31","coord":{"ra":10.68,"dec":41.27},"wantedMinutes":60}]
        """
        let decoded = try JSONDecoder().decode([PlanTarget].self, from: Data(legacy.utf8))
        XCTAssertEqual(decoded.count, 2)
        XCTAssertNil(decoded[0].exposureSegments)
        XCTAssertFalse(decoded[0].hasExposureSegments)
        XCTAssertEqual(SubLength.pick(decoded[0].exposureSegments, at: 660, fallback: 15), 15)
        XCTAssertEqual(decoded[0].slots?.first?.to, 690)
        // Round-trips with a schedule, and the stored form of a schedule is just times and seconds.
        var withSegs = decoded[0]
        withSegs.exposureSegments = [ExposureSegment(from: 630, to: 690, seconds: 10)]
        let back = try JSONDecoder().decode([PlanTarget].self, from: JSONEncoder().encode([withSegs]))
        XCTAssertEqual(back.first?.exposureSegments, [ExposureSegment(from: 630, to: 690, seconds: 10)])
        let stored = try JSONEncoder().encode([withSegs])
        let json = String(data: stored, encoding: .utf8) ?? ""
        XCTAssertTrue(json.contains("\"from\":630"), json)
        XCTAssertTrue(json.contains("\"exposureSegments\""), json)
    }

    /// A stored plan keeps its sub lengths; the schedule doesn't change how the night is blocked out.
    func testScheduleDoesNotChangeThePlan() {
        let now = ISO8601DateFormatter().date(from: "2026-12-09T03:00:00Z")!
        let site = Site(latitude: 37.34, longitude: -121.64)
        let plain = PlanTarget(name: "M42", coord: SkyCoord(ra: 83.82, dec: -5.39), wantedMinutes: 300)
        let segmented = PlanTarget(name: "M42", coord: SkyCoord(ra: 83.82, dec: -5.39), wantedMinutes: 300,
                                   exposureSegments: [ExposureSegment(from: 630, to: 690, seconds: 10)])
        let a = NightPlanner.plan(targets: [plain], site: site, horizon: nil, now: now)
        let b = NightPlanner.plan(targets: [segmented], site: site, horizon: nil, now: now)
        XCTAssertEqual(a.blocks.map { $0.start }, b.blocks.map { $0.start })
        XCTAssertEqual(a.blocks.map { $0.end }, b.blocks.map { $0.end })
    }
}

final class CameraFieldTests: XCTestCase {
    /// A 2160 × 3840 frame solved at 2.243″/px (a wide-field Seestar) is about 81′ × 144′; an S50's
    /// 1080 × 1920 at 2.39″ is the familiar 43′ × 77′.
    func testFieldFromSolve() {
        let wide = CameraField(width: 2160, height: 3840, arcsecPerPixel: 2.243)
        XCTAssertEqual(wide.short, 80.7, accuracy: 0.2)
        XCTAssertEqual(wide.long, 143.6, accuracy: 0.2)
        let s50 = CameraField(width: 1920, height: 1080, arcsecPerPixel: 2.39)
        XCTAssertEqual(s50.short, 43.0, accuracy: 0.2)
        XCTAssertEqual(s50.long, 76.5, accuracy: 0.2)
        XCTAssertEqual(CameraField.s50.radius, 0.74, accuracy: 0.01)
    }

    /// Framing follows the measured field.
    func testFramingUsesMeasuredField() {
        defer { CameraField.override(nil) }
        CameraField.override(CameraField(short: 80.7, long: 143.6))
        let f = Framing(width: 2, height: 2)
        XCTAssertEqual(f.size.w, 80.7 * 1.88, accuracy: 0.1)
        XCTAssertEqual(f.size.h, 143.6 * 1.88, accuracy: 0.1)
        XCTAssertEqual(f.layout().count, 4)
    }
}

final class FilterSplitTests: XCTestCase {
    func testLPThenIRCut() {
        var t = PlanTarget(name: "M42", coord: SkyCoord(ra: 83.8, dec: -5.4), filter: "LP")
        XCTAssertFalse(t.splitsFilters)
        XCTAssertEqual(t.filter(minutesShotLP: 500), "LP")       // no split: its own filter all night
        t.lpMinutes = 90
        XCTAssertTrue(t.splitsFilters)
        XCTAssertEqual(t.filter(minutesShotLP: 0), "LP")
        XCTAssertEqual(t.filter(minutesShotLP: 89.9), "LP")
        XCTAssertEqual(t.filter(minutesShotLP: 90), "IR")
    }

    func testOldPlansDecodeWithoutASplit() throws {
        let json = #"{"name":"M31","coord":{"ra":10.7,"dec":41.3},"wantedMinutes":120,"filter":"IR"}"#
        let t = try JSONDecoder().decode(PlanTarget.self, from: Data(json.utf8))
        XCTAssertNil(t.lpMinutes)
        XCTAssertEqual(t.filter(minutesShotLP: 0), "IR")
    }

    func testSubLengthLadderReachesFiveMinutes() {
        XCTAssertEqual(SubLength.step(60, up: true), 75)
        XCTAssertEqual(SubLength.step(270, up: true), 300)
        XCTAssertEqual(SubLength.step(300, up: true), 300)          // the top
        XCTAssertEqual(SubLength.step(17, up: true), 20)            // between stops
        XCTAssertEqual(SubLength.step(17, up: false), 15)
        XCTAssertEqual(SubLength.step(2, up: false, in: 2...300), 2)
        XCTAssertEqual(SubLength.step(400, up: false), 300)         // above the top comes back into range
    }
}
