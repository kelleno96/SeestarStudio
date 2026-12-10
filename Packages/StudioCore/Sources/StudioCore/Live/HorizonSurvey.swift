import Foundation

/// Geometry of the Seestar's wide-angle camera. The mount is alt-az, so the image stays upright: +x is
/// increasing azimuth, −y is increasing altitude. Measured 2026-11-11 from frames offset by known slews.
public struct WideCameraModel: Codable, Sendable, Hashable {
    public var focalPx: Double = 3750          // ≈ 65.4 px per degree near the centre (≈6 mm lens, 1.6 µm pixels)
    public var width = 2160, height = 3840
    public var rollDegrees: Double = 0
    public init() {}

    /// Relative illumination at `r` full-res pixels from the centre (measured: ≈0.78 in the corners).
    public func vignetting(_ r: Double) -> Float {
        let x = r / 1000
        return Float(min(1, max(0.5, 1 - 0.008 * x * x - 0.0045 * pow(x, 5))))
    }

    public var fieldWidth: Double { 2 * atan(Double(width) / 2 / focalPx) * 180 / .pi }
    public var fieldHeight: Double { 2 * atan(Double(height) / 2 / focalPx) * 180 / .pi }

    /// Inverse gnomonic projection about the mount's pointing.
    public func altAz(x: Double, y: Double, pointing p: AltAz) -> AltAz {
        var u = (x - Double(width) / 2) / focalPx, v = -(y - Double(height) / 2) / focalPx
        if rollDegrees != 0 {
            let r = rollDegrees * .pi / 180
            (u, v) = (u * cos(r) - v * sin(r), u * sin(r) + v * cos(r))
        }
        let rho = max(1e-12, hypot(u, v)), c = atan(rho), la0 = p.alt * .pi / 180
        let lat = asin(cos(c) * sin(la0) + v * sin(c) * cos(la0) / rho)
        let lon = atan2(u * sin(c), rho * cos(la0) * cos(c) - v * sin(la0) * sin(c))
        return AltAz(alt: lat * 180 / .pi, az: Astro.norm360(p.az + lon * 180 / .pi))
    }
}

/// Builds a `HorizonMap` from wide-camera frames taken at twilight (bright, even sky; obstructions in silhouette).
public enum HorizonSurvey {
    /// Pointings that cover the whole sky with overlap, ordered to keep slews short.
    public static func plan(_ cam: WideCameraModel = WideCameraModel()) -> [AltAz] {
        // Top down: the first pointing is open sky, so it meters the sweep (low pointings are full of house,
        // and lit windows would set the exposure).
        var out = [AltAz]()
        for az in [180.0, 270, 0, 90] { out.append(AltAz(alt: 80, az: az)) }
        for az in stride(from: 90.0, to: 450, by: 36) { out.append(AltAz(alt: 50, az: Astro.norm360(az))) }
        for az in stride(from: 90.0, to: 450, by: 30) { out.append(AltAz(alt: 18, az: Astro.norm360(az))) }
        return out
    }

    /// Analysis grid: full-res pixels per mask cell.
    public static let binning = 8

    /// Gain is in 0.1 dB steps (measured at night: gain 400 gives ≈37× the signal of gain 80).
    public static func gainFactor(_ gain: Int) -> Double { pow(10, Double(gain - 80) / 200) }

    /// One survey frame, reduced to what the classifier needs (≈0.5 MB instead of 16 MB).
    ///
    /// The luminance is bias-subtracted, vignetting-corrected and resampled onto an *upright* canvas: up is
    /// the zenith, +x is increasing azimuth. On an alt-az mount that's just the sensor; on an equatorial
    /// wedge the sensor is rolled by the parallactic angle, so the canvas is rotated back and grows to hold
    /// the whole tilted frame — pixels outside the sensor are marked invalid.
    public struct Frame: Sendable {
        public var lum: [Float]
        /// nil when every canvas pixel comes from the sensor (no roll).
        public var valid: [Bool]?
        public var width: Int, height: Int
        public var pointing: AltAz
        public var exposure: Double
        public var gain: Int
        /// Sensor pedestal (0…1) that was subtracted.
        public var bias: Float
        /// Image roll, degrees: true sky = sensor rotated counter-clockwise by this.
        public var roll: Double
        public var time: Date
        public var p97: Float
        /// Brightness of the highest part of the frame (95th percentile of the top fifth of the upright
        /// canvas). Lit windows and porch lights sit low; at night they'd swamp a whole-frame percentile and
        /// make a frame of house look like bright sky, so radiance and metering use this instead.
        public var skyLevel: Float
        /// Sky brightness per row. Twilight sky darkens smoothly towards the zenith, so a single threshold per
        /// frame fails; instead each row's brightest pixels are fitted with a smooth curve down the frame,
        /// ignoring rows that sit well below it (rows that are mostly roof or tree).
        public var rowSky: [Float]

        /// Exposure in gain-80 seconds, so frames at different gains compare.
        public var effectiveExposure: Double { exposure * HorizonSurvey.gainFactor(gain) }
        /// The sky itself is clipped (lamps and lit walls clipping elsewhere in the frame don't count).
        public var saturated: Bool { skyLevel + bias > 0.97 }
        public var radiance: Double? { skyLevel + bias < 0.95 ? Double(skyLevel) / effectiveExposure : nil }   // nil when clipped
        @inline(__always) public func isValid(_ i: Int) -> Bool { valid?[i] ?? true }

        public init(cfa: Image, pointing: AltAz, exposure: Double, time: Date, gain: Int = 80, bias: Float = 0,
                    roll: Double = 0, cam: WideCameraModel = WideCameraModel()) {
            let b = HorizonSurvey.binning, W = cfa.width / b, H = cfa.height / b
            var L = [Float](repeating: 0, count: W * H)
            let cx = Double(cfa.width) / 2, cy = Double(cfa.height) / 2
            cfa.data.withUnsafeBufferPointer { src in
                L.withUnsafeMutableBufferPointer { dst in
                    parallelRows(H) { y in
                        for x in 0..<W {
                            var s: Float = 0
                            for j in 0..<b { let row = (y * b + j) * cfa.width + x * b; for i in 0..<b { s += src[row + i] } }
                            let r = hypot((Double(x) + 0.5) * Double(b) - cx, (Double(y) + 0.5) * Double(b) - cy)
                            dst[y * W + x] = (s / Float(b * b) - bias) / cam.vignetting(r)
                        }
                    }
                }
            }
            p97 = Stats.percentile(L, 0.97)
            self.pointing = pointing; self.exposure = exposure; self.time = time
            self.gain = gain; self.bias = bias
            let total = roll + cam.rollDegrees
            if abs(total) < 0.05 {
                lum = L; valid = nil; width = W; height = H; self.roll = 0
            } else {
                let r = total * .pi / 180, c = cos(r), s = sin(r)
                let Wc = Int((abs(Double(W) * c) + abs(Double(H) * s)).rounded(.up))
                let Hc = Int((abs(Double(W) * s) + abs(Double(H) * c)).rounded(.up))
                var out = [Float](repeating: 0, count: Wc * Hc), ok = [Bool](repeating: false, count: Wc * Hc)
                for yc in 0..<Hc {
                    let up = -(Double(yc) + 0.5 - Double(Hc) / 2)
                    for xc in 0..<Wc {
                        let dx = Double(xc) + 0.5 - Double(Wc) / 2
                        let su = dx * c + up * s, sv = -dx * s + up * c        // canvas → sensor: rotate by −roll
                        let xs = Int((Double(W) / 2 + su).rounded(.down)), ys = Int((Double(H) / 2 - sv).rounded(.down))
                        guard xs >= 0, ys >= 0, xs < W, ys < H else { continue }
                        out[yc * Wc + xc] = L[ys * W + xs]; ok[yc * Wc + xc] = true
                    }
                }
                lum = out; valid = ok; width = Wc; height = Hc; self.roll = total
            }
            rowSky = HorizonSurvey.fitRowSky(lum, width, height, valid: valid)
            var top = [Float]()
            for y in 0..<max(1, height / 5) { for x in 0..<width where valid?[y * width + x] ?? true { top.append(lum[y * width + x]) } }
            skyLevel = top.isEmpty ? p97 : Stats.percentile(top, 0.95)
        }
    }

    /// Robust straight-line fit of log(row 95th percentile) down the frame: an upper envelope seeded with the
    /// brightest 30 % of rows, refitted without rows that fall well below it, and capped at the brightest row seen.
    /// Rows with too little of the sensor in them (corners of a rotated canvas) don't vote.
    static func fitRowSky(_ L: [Float], _ W: Int, _ H: Int, valid: [Bool]? = nil) -> [Float] {
        var e = [Double?](repeating: nil, count: H)
        let minPix = max(4, W / 10)
        for y in 0..<H {
            let row: [Float]
            if let valid { row = (0..<W).compactMap { valid[y * W + $0] ? L[y * W + $0] : nil } }
            else { row = Array(L[(y * W)..<((y + 1) * W)]) }
            if row.count >= minPix { e[y] = log(max(1e-4, Double(Stats.percentile(row, 0.95)))) }
        }
        let known = e.compactMap { $0 }
        guard !known.isEmpty else { return [Float](repeating: 1e-4, count: H) }
        let seed = known.sorted()[Int(Double(known.count) * 0.7)]
        var use = e.map { ($0 ?? -.infinity) >= seed }
        var a = known.max() ?? 0, b = 0.0
        for _ in 0..<6 {
            var n = 0.0, st = 0.0, se = 0.0, stt = 0.0, ste = 0.0
            for y in 0..<H where use[y] {
                let t = Double(y) / Double(H), ey = e[y]!
                n += 1; st += t; se += ey; stt += t * t; ste += t * ey
            }
            guard n >= 3 else { break }
            let d = n * stt - st * st
            b = abs(d) > 1e-12 ? (n * ste - st * se) / d : 0
            a = (se - b * st) / n
            for y in 0..<H { use[y] = (e[y] ?? -.infinity) > a + b * Double(y) / Double(H) - log(1.3) }
        }
        let cap = known.max() ?? 0
        return (0..<H).map { y in Float(exp(min(cap, a + b * Double(y) / Double(H)))) }
    }

    static func solve3(_ m: [[Double]], _ v: [Double]) -> [Double]? {
        var a = m, b = v
        for col in 0..<3 {
            guard let piv = (col..<3).max(by: { abs(a[$0][col]) < abs(a[$1][col]) }), abs(a[piv][col]) > 1e-12 else { return nil }
            a.swapAt(col, piv); b.swapAt(col, piv)
            for r in 0..<3 where r != col {
                let f = a[r][col] / a[col][col]
                for k in 0..<3 { a[r][k] -= f * a[col][k] }
                b[r] -= f * b[col]
            }
        }
        return (0..<3).map { b[$0] / a[$0][$0] }
    }

    /// A frame far dimmer than the brightest sky seen nearby has no sky in it (a tree fills it), so its row
    /// fit is fitting bark. Level / effective exposure is radiance. The 0.15 factor tolerates
    /// twilight's east–west gradient (the sunset side is several times brighter). Neighbouring frames within
    /// ±5 minutes are preferred; once the sweep outlives that window, fall back to the whole sweep.
    public static func skyFloor(for f: Frame, among all: [Frame]) -> Float {
        func radiance(within limit: TimeInterval?) -> [Double] {
            all.filter { !($0.time == f.time && $0.pointing == f.pointing)   // never the frame itself
                && (limit == nil || abs($0.time.timeIntervalSince(f.time)) < limit!) }.compactMap { $0.radiance }
        }
        let nearby = radiance(within: 300)
        guard let ref = (nearby.isEmpty ? radiance(within: nil) : nearby).max() else { return 0 }
        return Float(0.15 * ref * f.effectiveExposure)
    }

    /// Sky mask (true = open sky):
    /// - brighter than 55 % of the row's sky level (or the cross-frame floor), then
    /// - closed with a 0.5° disc: wires and thin branches are passable (stacking rejects them as they drift by),
    /// - opened with a 1° disc: a gap the telephoto can't see through isn't a gap,
    /// - only sky connected to the top of the frame counts (windows reflecting the sky are not sky).
    ///
    /// At night (`nightSky` given) brightness relative to the frame's own rows stops working: house lights make
    /// walls, doors and fences as bright as the skyglow or brighter, and they'd set the row envelope. Instead
    /// sky is grown down from the top of the frame through pixels that are smooth (sky is noise and stars; lit
    /// wood and foliage have grain), not clipped, not far below the open-sky reference, and only change
    /// gradually from their neighbour — skyglow brightens smoothly towards the city, while the edge of a lit
    /// wall or a dark tree is a step. A 3×3 median first takes out wires, so they don't stop the growth.
    public static func skyMask(_ f: Frame, floor: Float, nightSky: Double? = nil, cam: WideCameraModel = WideCameraModel()) -> [Bool] {
        let W = f.width, H = f.height
        var m = [Bool](repeating: false, count: W * H)
        let clip = 0.92 - f.bias
        if let ref = nightSky {
            let lo = Float(0.45 * ref * f.effectiveExposure)
            let M = median3(f)
            let tex = texture(f, M)
            var cand = [Bool](repeating: false, count: W * H)
            for i in 0..<(W * H) where f.isValid(i) { cand[i] = M[i] > lo && M[i] < clip && tex[i] < 0.05 }
            let step: Float = 0.85
            var stack = [Int]()
            for p in 0..<(W * H) where cand[p] && (p < W || !f.isValid(p - W)) && M[p] < Float(2.5 * ref * f.effectiveExposure) {
                m[p] = true; stack.append(p)
            }
            while let p = stack.popLast() {
                let x = p % W, y = p / W
                for (nx, ny) in [(x - 1, y), (x + 1, y), (x, y - 1), (x, y + 1)] where nx >= 0 && ny >= 0 && nx < W && ny < H {
                    let q = ny * W + nx
                    guard cand[q], !m[q] else { continue }
                    let r = M[q] / max(M[p], 1e-6)
                    if r > step && r < 1 / step { m[q] = true; stack.append(q) }
                }
            }
        } else {
            for y in 0..<H {
                let thr = min(0.55 * max(f.rowSky[y], floor), clip)
                for x in 0..<W where f.isValid(y * W + x) { m[y * W + x] = f.lum[y * W + x] > thr }
            }
        }
        let pxPerDeg = cam.focalPx * .pi / 180 / Double(binning)
        let rc = max(1, Int((0.25 * pxPerDeg).rounded())), ro = max(1, Int((0.5 * pxPerDeg).rounded()))
        let v = f.valid
        m = morph(m, W, H, rc, erode: false, valid: v); m = morph(m, W, H, rc, erode: true, valid: v)     // closing
        m = morph(m, W, H, ro, erode: true, valid: v); m = morph(m, W, H, ro, erode: false, valid: v)     // opening
        return connectedToTop(m, W, H, valid: v)
    }

    /// 3×3 median over sensor pixels.
    static func median3(_ f: Frame) -> [Float] {
        let W = f.width, H = f.height
        var o = [Float](repeating: 0, count: f.lum.count)
        for y in 0..<H {
            for x in 0..<W where f.isValid(y * W + x) {
                var v = [Float](); v.reserveCapacity(9)
                for j in max(0, y - 1)...min(H - 1, y + 1) {
                    for i in max(0, x - 1)...min(W - 1, x + 1) where f.isValid(j * W + i) { v.append(f.lum[j * W + i]) }
                }
                v.sort(); o[y * W + x] = v[v.count / 2]
            }
        }
        return o
    }

    /// Local roughness: RMS of the residual from a 3×3 mean, over a 3×3 window, relative to the level.
    static func texture(_ f: Frame, _ L: [Float]) -> [Float] {
        let W = f.width, H = f.height
        func mean3(_ a: [Float]) -> [Float] {
            var o = [Float](repeating: 0, count: a.count)
            for y in 0..<H {
                for x in 0..<W where f.isValid(y * W + x) {
                    var s: Float = 0, n: Float = 0
                    for j in max(0, y - 1)...min(H - 1, y + 1) {
                        for i in max(0, x - 1)...min(W - 1, x + 1) where f.isValid(j * W + i) { s += a[j * W + i]; n += 1 }
                    }
                    o[y * W + x] = s / n
                }
            }
            return o
        }
        let sm = mean3(L)
        let r2 = (0..<L.count).map { (L[$0] - sm[$0]) * (L[$0] - sm[$0]) }
        let v = mean3(r2)
        return (0..<L.count).map { sqrt(v[$0]) / max(sm[$0], 1e-4) }
    }

    /// The night-sky reference radiance, or nil when this isn't a night sweep (twilight runs at gain 80).
    /// Taken from the high pointings (alt ≥ 45°), which are mostly open sky.
    public static func nightSky(_ frames: [Frame]) -> Double? {
        guard frames.contains(where: { $0.gain >= nightGain }) else { return nil }
        let high = frames.filter { $0.pointing.alt >= 45 }.compactMap(\.radiance).sorted()
        return high.isEmpty ? nil : high[high.count / 2]
    }

    /// Classify every frame and merge them into a map, keeping any hand edits from `previous`.
    public static func buildMap(_ frames: [Frame], cam: WideCameraModel = WideCameraModel(), site: Site?, previous: HorizonMap?) -> HorizonMap {
        var acc = Accumulator(cam: cam, site: site)
        acc.keepManualEdits(from: previous)
        let night = nightSky(frames)
        for f in frames {
            acc.add(f, mask: skyMask(f, floor: skyFloor(for: f, among: frames), nightSky: night, cam: cam))
        }
        return acc.map
    }

    /// Binary dilation / erosion with a disc. Pixels off the canvas or outside the sensor take the centre
    /// pixel's value (so the frame edge neither grows nor eats sky), and stay false in the output.
    static func morph(_ m: [Bool], _ W: Int, _ H: Int, _ r: Int, erode: Bool, valid: [Bool]? = nil) -> [Bool] {
        var offs = [(Int, Int)]()
        for j in -r...r { for i in -r...r where i * i + j * j <= r * r { offs.append((i, j)) } }
        var out = [Bool](repeating: false, count: m.count)
        out.withUnsafeMutableBufferPointer { o in
            parallelRows(H) { y in
                for x in 0..<W {
                    if let valid, !valid[y * W + x] { continue }
                    var v = erode
                    for (i, j) in offs {
                        let xx = x + i, yy = y + j
                        let outside = xx < 0 || yy < 0 || xx >= W || yy >= H || !(valid?[yy * W + xx] ?? true)
                        let s = outside ? m[y * W + x] : m[yy * W + xx]
                        if erode ? !s : s { v = !erode; break }
                    }
                    o[y * W + x] = v
                }
            }
        }
        return out
    }

    /// Keep sky reachable from the top of the frame. On a rotated canvas "the top" is every sensor pixel
    /// whose upward neighbour is off the sensor.
    static func connectedToTop(_ m: [Bool], _ W: Int, _ H: Int, valid: [Bool]? = nil) -> [Bool] {
        var out = [Bool](repeating: false, count: m.count)
        var stack = [Int]()
        for p in 0..<m.count where m[p] && (p < W || !(valid?[p - W] ?? true)) { stack.append(p); out[p] = true }
        while let p = stack.popLast() {
            let x = p % W, y = p / W
            for (nx, ny) in [(x - 1, y), (x + 1, y), (x, y - 1), (x, y + 1)] where nx >= 0 && ny >= 0 && nx < W && ny < H {
                let q = ny * W + nx
                if m[q] && !out[q] { out[q] = true; stack.append(q) }
            }
        }
        return out
    }

    /// Accumulates sky masks into clear-sky votes on the map grid. Frame centres are trusted more than edges.
    public struct Accumulator: Sendable {
        public var cam: WideCameraModel
        var votes: [Double], weights: [Double]
        public private(set) var map: HorizonMap

        public init(cam: WideCameraModel = WideCameraModel(), resolution: Double = 0.5, site: Site? = nil) {
            self.cam = cam
            map = HorizonMap(resolution: resolution, site: site)
            votes = [Double](repeating: 0, count: map.cells.count); weights = votes
        }

        /// `mask` is on the frame's upright canvas (see `Frame`); its roll is already undone.
        public mutating func add(_ f: Frame, mask: [Bool]) {
            let b = Double(HorizonSurvey.binning), W = f.width, H = f.height
            var flat = cam; flat.rollDegrees = 0
            let r = f.roll * .pi / 180, c = cos(r), s = sin(r)
            let hw = Double(cam.width) / 2, hh = Double(cam.height) / 2
            for y in 0..<H {
                for x in 0..<W where f.isValid(y * W + x) {
                    let dx = (Double(x) + 0.5 - Double(W) / 2) * b, dy = (Double(y) + 0.5 - Double(H) / 2) * b
                    let h = flat.altAz(x: hw + dx, y: hh + dy, pointing: f.pointing)
                    guard let i = map.index(alt: h.alt, az: h.az) else { continue }
                    let su = dx * c - dy * s, sv = -dx * s - dy * c          // where on the sensor this came from
                    let w = pow(max(0.05, 1 - hypot(su / hw, sv / hh)), 2)
                    votes[i] += mask[y * W + x] ? w : 0
                    weights[i] += w
                }
            }
            for i in 0..<map.cells.count where weights[i] > 0 {
                map.cells[i] = UInt8(max(0, min(254, (votes[i] / weights[i] * 254).rounded())))
            }
            for (i, v) in map.manual { map.cells[i] = v }
        }

        public mutating func keepManualEdits(from old: HorizonMap?) {
            guard let old, old.resolution == map.resolution else { return }
            map.manual = old.manual
            for (i, v) in old.manual where i < map.cells.count { map.cells[i] = v }
        }
    }

    public struct Progress: Sendable {
        public var index: Int, total: Int
        public var message: String
        public var map: HorizonMap?
        /// The stitch so far, after each new frame, so the photo fills in under the preview mask.
        public var panorama: SkyPanorama? = nil
    }

    /// Starting exposure (gain-80 seconds) from the Sun's altitude, so metering usually takes one probe:
    /// ≈0.1 s just after sunset (measured 0.08–0.2 s at −1.5°), ≈100 s of night skyglow by −12°
    /// (measured ≈0.08 / s at gain 400 under a suburban sky), log-linear in between.
    public static func exposureGuess(sunAltitude h: Double) -> Double {
        if h >= -1 { return 0.05 }
        if h <= -12 { return 100 }
        return 0.05 * pow(100 / 0.05, (-1 - h) / 11)
    }

    // MARK: Exposure control
    //
    // Exposure is tracked as one number, `effective` seconds at gain 80, and turned into (seconds, gain) by
    // a ladder: twilight needs milliseconds at gain 80; the night sky (≈0.002 / s above the pedestal at gain
    // 80) would need minutes, so past one second we switch to gain 400 (×37) and stay under 10 s.

    public static let dayGain = 80, nightGain = 400
    static let maxSeconds = 10.0, minEffective = 0.0003
    static var maxEffective: Double { maxSeconds * gainFactor(nightGain) }
    /// Aim for the sky (bias-subtracted, top of frame) to sit here: after 8×8 binning that's far above the
    /// noise, leaves headroom for the brighter horizon, and keeps night exposures to a few seconds.
    static let targetLevel: Float = 0.3

    public static func setting(effective e: Double) -> (seconds: Double, gain: Int) {
        if e <= 1 { return (max(minEffective, e), dayGain) }
        return (min(maxSeconds, e / gainFactor(nightGain)), nightGain)
    }

    /// The sensor pedestal at a gain (≈0.0625 of full scale): a millisecond frame, median level.
    /// A sweep folder's frames by pointing index (`horizon_KK.fits`).
    public static func savedFrames(in folder: URL) -> [(Int, URL)] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.compactMap { u -> (Int, URL)? in
            let n = u.deletingPathExtension().lastPathComponent
            guard u.pathExtension.lowercased() == "fits", n.hasPrefix("horizon_"), let k = Int(n.dropFirst("horizon_".count)) else { return nil }
            return (k, u)
        }.sorted { $0.0 < $1.0 }
    }

    /// A saved sweep frame back as a `Frame` (plus its raw Bayer data, for the panorama).
    static func loadFrame(_ url: URL) throws -> (Frame, Image)? {
        let (cfa, h) = try FITS.read(url)
        guard let alt = h.double("MNT-ALT"), let az = h.double("MNT-AZ"), let exp = h.exposure else { return nil }
        let time = h.dateObs ?? ((try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? Date())
        let f = Frame(cfa: cfa, pointing: AltAz(alt: alt, az: az), exposure: exp, time: time, gain: Int(h.double("GAIN") ?? 80),
                      bias: Float(h.double("BIASLVL") ?? 0.0625), roll: h.double("MNT-ROLL") ?? 0)
        return (f, cfa)
    }

    static func measureBias(_ rig: SeestarRig, gain: Int) async throws -> Float {
        let e = try await rig.expose(.wide, seconds: 0.001, gain: gain)
        let d = e.cfa.data
        return Stats.percentile(stride(from: 0, to: d.count, by: 37).map { d[$0] }, 0.5)
    }

    /// Drive the full sweep: slew, expose, keep a reduced copy of each frame, then classify everything
    /// together. Moves the arm. Works from twilight (silhouettes against a bright sky) into the night
    /// (silhouettes against skyglow, at high gain). On an equatorial wedge each frame is de-rotated by the
    /// parallactic angle at its pointing.
    ///
    /// Pipelined for speed: as soon as a shutter closes the arm heads for the next pointing while the 16 MB
    /// frame downloads and is classified. So there are no in-place retries — each pointing gets its own
    /// exposure predicted from the sky already measured nearby, and a frame that still clips is re-shot once
    /// at the end.
    ///
    /// Every frame is also stitched into a `SkyPanorama`. With a `segmenter` the final map comes from
    /// segmenting that panorama (much better at night, when lit walls are as bright as the sky); without one,
    /// from the per-frame brightness classifier.
    public struct Result: Sendable {
        public var map: HorizonMap
        public var panorama: SkyPanorama
        public var segmented: Bool
    }

    /// With `resume`, the frames already in `folder` (an unfinished sweep's) are loaded and only the missing
    /// pointings are shot, into the same folder. That assumes the scope hasn't been moved since.
    public static func run(rig: SeestarRig, previous: HorizonMap?, saveFramesTo folder: URL? = nil, resume: Bool = false,
                           segmenter: SkySegmenter? = nil,
                           progress: @escaping @Sendable (Progress) -> Void) async throws -> Result {
        let st = await rig.status()
        guard let site = st.site else { throw AlpacaError.badResponse("telescope did not report its site") }
        let points = plan()
        let polar = rig.polarAligned
        var frames = [Frame]()
        var biases = [Int: Float]()
        func bias(_ gain: Int) async throws -> Float {
            if let b = biases[gain] { return b }
            let b = try await measureBias(rig, gain: gain)
            biases[gain] = b
            return b
        }
        if let folder { try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        func goTo(_ p: AltAz) async throws { try await rig.slew(to: Astro.equatorial(p, site: site, date: Date())) }

        // Resuming: take back the frames already shot. A clipped one is left out, so its pointing is shot again.
        var pano = SkyPanorama()
        var done = Set<Int>()
        if resume, let folder {
            progress(Progress(index: 0, total: points.count, message: "Loading the frames already taken", map: nil))
            for (k, url) in savedFrames(in: folder) where points.indices.contains(k) {
                try Task.checkCancellation()
                guard let (f, cfa) = try? loadFrame(url) else { continue }
                if f.saturated { continue }
                frames.append(f); done.insert(k)
                biases[f.gain] = biases[f.gain] ?? f.bias
                pano.add(cfa: cfa, pointing: f.pointing, roll: f.roll, effectiveExposure: f.effectiveExposure, bias: f.bias)
            }
            if done.count == points.count {
                progress(Progress(index: points.count, total: points.count, message: "Every pointing is already shot", map: nil, panorama: pano))
            } else {
                progress(Progress(index: done.count, total: points.count, message: "Resuming: \(done.count) of \(points.count) frames already taken", map: nil, panorama: pano))
            }
        }

        // Pre-flight at the first (high, open-sky) pointing: refuses daylight, which would classify every frame
        // as open sky and poison the map, and finds the starting exposure — four decades apart between dusk and night.
        // A resume within a few minutes of its last frame skips it: the sky hasn't changed and the frames meter.
        let lastTaken = frames.map(\.time).max()
        let resumedAt = Date()
        var metered = frames.last?.effectiveExposure ?? 1
        var driftScale = 1.0   // how much longer the old frames' exposures should be now (the sky darkens)
        if done.count < points.count {
            try await rig.waitWhileSlewing(startDelay: 0)   // the driver refuses a GoTo while anything is still moving
            if lastTaken.map({ resumedAt.timeIntervalSince($0) > 180 }) ?? true {
                progress(Progress(index: done.count, total: points.count, message: "Metering the sky", map: nil))
                try await goTo(points[0])
                try await rig.waitWhileSlewing()
                metered = try await preflight(rig, guess: exposureGuess(sunAltitude: Astro.sunAltitude(site: site, date: Date())), bias: bias)
                // Compare with what an old frame up there measured, so the old frames still meter their neighbours.
                if let old = frames.filter({ $0.pointing.alt > 60 && $0.radiance != nil }).max(by: { $0.time < $1.time }), let r = old.radiance {
                    driftScale = metered / (Double(targetLevel) / r)
                }
            }
        }

        /// Exposure for a pointing: aim the sky there at `targetLevel`, using the radiance of the nearest frame
        /// that showed real sky — among the last three minutes' frames, since twilight darkens fast.
        func exposure(for p: AltAz, at now: Date) -> Double {
            let sky = frames.filter { f in f.radiance != nil && f.skyLevel > 2 * skyFloor(for: f, among: frames) }
            let recent = sky.filter { now.timeIntervalSince($0.time) < 180 }
            func dist(_ f: Frame) -> Double {
                let a = f.pointing.alt * .pi / 180, b = p.alt * .pi / 180, dz = (f.pointing.az - p.az) * .pi / 180
                return acos(max(-1, min(1, sin(a) * sin(b) + cos(a) * cos(b) * cos(dz))))
            }
            guard let near = (recent.isEmpty ? sky : recent).min(by: { dist($0) < dist($1) }), let r = near.radiance, r > 0 else { return metered }
            let drift = near.time < resumedAt ? driftScale : 1
            return min(maxEffective, max(minEffective, Double(targetLevel) / r * drift))
        }

        var acc = Accumulator(site: site)
        acc.keepManualEdits(from: previous)
        for f in frames { acc.add(f, mask: skyMask(f, floor: skyFloor(for: f, among: frames), nightSky: nightSky(frames))) }
        if !frames.isEmpty { progress(Progress(index: done.count, total: points.count, message: "Mapped \(frames.count) of \(points.count)", map: acc.map)) }
        var queue: [(k: Int, p: AltAz, forced: Double?)] = points.enumerated().filter { !done.contains($0.offset) }.map { ($0.offset, $0.element, nil) }
        // Fresh sweeps start where pre-flight left the arm (the first pointing); a resume goes to its first gap.
        if !done.isEmpty, let first = queue.first {
            try await goTo(first.p)
            try await rig.waitWhileSlewing()
        }
        var retried = Set<Int>()
        var i = 0, slewStarted = Date.distantPast
        while i < queue.count {
            try Task.checkCancellation()
            let (k, p, forced) = queue[i]
            try await rig.waitWhileSlewing(startDelay: max(0, 1 - Date().timeIntervalSince(slewStarted)))
            let effective = forced ?? exposure(for: p, at: Date())
            let (sec, gain) = setting(effective: effective)
            let bz = try await bias(gain)
            progress(Progress(index: k, total: points.count, message: String(format: "Exposing %.3f s at gain %d", sec, gain), map: nil))
            let pending = try await rig.startExposure(.wide, seconds: sec, gain: gain)
            // Shutter closed: move on while this frame downloads.
            if i + 1 < queue.count {
                let n = queue[i + 1].p
                progress(Progress(index: k + 1, total: points.count, message: String(format: "Slewing to %.0f° %@", n.alt, Astro.compass(n.az)), map: nil))
                try await goTo(n); slewStarted = Date()
            }
            let e: RigExposure
            do { e = try await rig.download(pending) } catch {
                if error is CancellationError || (error as? URLError)?.code == .cancelled { throw error }
                // The driver never produced this frame, or the 16 MB download died (a Wi-Fi hiccup). The arm has
                // moved on; come back for it once at the end. If the link is really gone, the next command fails
                // the sweep, and "Continue survey" picks it up from the saved frames.
                let why = (error as? AlpacaError).map { if case .staleImage = $0 { return "camera returned a stale image" }; return "download failed" }
                    ?? "download failed (\(error.localizedDescription))"
                i += 1
                if retried.insert(k).inserted {
                    queue.append((k, p, effective))
                    if i == queue.count - 1 { try await goTo(p); slewStarted = Date() }
                    progress(Progress(index: k + 1, total: points.count, message: "Point \(k + 1): \(why) — will retry", map: nil))
                } else {
                    progress(Progress(index: k + 1, total: points.count, message: "Point \(k + 1): \(why) again — skipped", map: nil))
                }
                continue
            }
            let s = pending.status   // where the mount was during the exposure, not where we asked it to go
            let at = AltAz(alt: s.altitude ?? p.alt, az: s.azimuth ?? p.az)
            let roll = polar ? -Astro.parallacticAngle(at, latitude: site.latitude) : 0
            let f = Frame(cfa: e.cfa, pointing: at, exposure: sec, time: pending.start, gain: gain, bias: bz, roll: roll)
            if let folder {
                var hdr = e.header
                hdr.set("MNT-ALT", f.pointing.alt, comment: "mount altitude, degrees")
                hdr.set("MNT-AZ", f.pointing.az, comment: "mount azimuth, degrees")
                hdr.set("MNT-ROLL", f.roll, comment: "image roll vs horizon, degrees (CCW)")
                hdr.set("BIASLVL", Double(f.bias), comment: "sensor pedestal, 0-1")
                try? FITS.write(e.cfa, header: hdr, to: folder.appendingPathComponent(String(format: "horizon_%02d.fits", k)), depth: .uint16)
            }
            i += 1
            // A clipped frame can't be classified — its "sky" is sensor saturation everywhere. Keep it out of
            // the map and try once more, much shorter, at the end of the sweep.
            if f.saturated {
                if effective > minEffective, retried.insert(k).inserted {
                    queue.append((k, p, max(minEffective, effective * 0.25)))
                    if i == queue.count - 1 { try await goTo(p); slewStarted = Date() }   // nothing else was queued to slew to
                    progress(Progress(index: k + 1, total: points.count, message: String(format: "Point %d: sky saturated — will retry shorter", k + 1), map: nil))
                } else {
                    progress(Progress(index: k + 1, total: points.count, message: String(format: "Point %d: sky still saturated — skipped", k + 1), map: nil))
                }
                continue
            }
            frames.append(f)
            pano.add(cfa: e.cfa, pointing: at, roll: roll, effectiveExposure: f.effectiveExposure, bias: bz)
            // Preview: classify just the new frame against what's known so far (the final map redoes all of them).
            acc.add(f, mask: skyMask(f, floor: skyFloor(for: f, among: frames), nightSky: nightSky(frames)))
            progress(Progress(index: k + 1, total: points.count, message: "Mapped \(frames.count) of \(points.count)", map: acc.map, panorama: pano))
        }
        if let segmenter {
            progress(Progress(index: points.count, total: points.count, message: "Recognising sky in the panorama", map: nil))
            let r = try pano.classify(segmenter: segmenter, site: site, previous: previous)
            return Result(map: r.map, panorama: pano, segmented: true)
        }
        return Result(map: buildMap(frames, site: site, previous: previous), panorama: pano, segmented: false)
    }

    /// Adaptive wide-angle probes where the arm points now; returns the effective exposure that puts the sky
    /// near `targetLevel`. Throws when even the shortest exposure clips, i.e. the sky is daylight-bright and a
    /// silhouette survey can't work.
    static func preflight(_ rig: SeestarRig, guess: Double, bias: (Int) async throws -> Float) async throws -> Double {
        var effective = guess
        for _ in 0..<8 {
            let (sec, gain) = setting(effective: effective)
            let bz = try await bias(gain)
            let e = try await rig.expose(.wide, seconds: sec, gain: gain)
            let d = e.cfa.data
            let p97 = Stats.percentile(stride(from: 0, to: d.count, by: 17).map { d[$0] }, 0.97)   // nearly all sky up here
            if p97 > 0.97 {
                if effective <= minEffective {
                    throw AlpacaError.badResponse("The sky is still saturated at the shortest exposure — it's too bright to survey. Run the horizon sweep after sunset.")
                }
                effective = max(minEffective, effective * 0.3); continue
            }
            let level = p97 - bz
            let want = effective * Double(targetLevel / max(level, 0.002))
            if (0.5 * Double(targetLevel)...0.97).contains(Double(level)) || effective >= maxEffective { return min(maxEffective, max(minEffective, want)) }
            effective = min(maxEffective, max(minEffective, min(effective * 30, want)))
        }
        return effective
    }
}
