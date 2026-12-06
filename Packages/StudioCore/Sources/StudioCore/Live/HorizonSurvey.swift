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
        var out = [AltAz]()
        for az in stride(from: 0.0, to: 360, by: 30) { out.append(AltAz(alt: 18, az: az)) }
        for az in stride(from: 342.0, through: 0, by: -36) { out.append(AltAz(alt: 50, az: az)) }
        for az in [0.0, 90, 180, 270] { out.append(AltAz(alt: 80, az: az)) }
        return out
    }

    /// Analysis grid: full-res pixels per mask cell.
    public static let binning = 8

    /// One survey frame, reduced to what the classifier needs (≈0.5 MB instead of 16 MB).
    public struct Frame: Sendable {
        public var lum: [Float]                 // binned, vignetting-corrected
        public var width: Int, height: Int
        public var pointing: AltAz
        public var exposure: Double
        public var time: Date
        public var p97: Float
        /// Sky brightness per row. Twilight sky darkens smoothly towards the zenith, so a single threshold per
        /// frame fails; instead each row's brightest pixels are fitted with a smooth curve down the frame,
        /// ignoring rows that sit well below it (rows that are mostly roof or tree).
        public var rowSky: [Float]
        public var radiance: Double? { p97 < 0.95 ? Double(p97) / exposure : nil }   // nil when clipped

        public init(cfa: Image, pointing: AltAz, exposure: Double, time: Date, cam: WideCameraModel = WideCameraModel()) {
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
                            dst[y * W + x] = s / Float(b * b) / cam.vignetting(r)
                        }
                    }
                }
            }
            lum = L; width = W; height = H
            self.pointing = pointing; self.exposure = exposure; self.time = time
            p97 = Stats.percentile(L, 0.97)
            rowSky = HorizonSurvey.fitRowSky(L, W, H)
        }
    }

    /// Robust straight-line fit of log(row 95th percentile) down the frame: an upper envelope seeded with the
    /// brightest 30 % of rows, refitted without rows that fall well below it, and capped at the brightest row seen.
    static func fitRowSky(_ L: [Float], _ W: Int, _ H: Int) -> [Float] {
        var e = [Double](repeating: 0, count: H)
        for y in 0..<H { e[y] = log(max(1e-4, Double(Stats.percentile(Array(L[(y * W)..<((y + 1) * W)]), 0.95)))) }
        let seed = e.sorted()[Int(Double(H) * 0.7)]
        var use = e.map { $0 >= seed }
        var a = e.max() ?? 0, b = 0.0
        for _ in 0..<6 {
            var n = 0.0, st = 0.0, se = 0.0, stt = 0.0, ste = 0.0
            for y in 0..<H where use[y] {
                let t = Double(y) / Double(H)
                n += 1; st += t; se += e[y]; stt += t * t; ste += t * e[y]
            }
            guard n >= 3 else { break }
            let d = n * stt - st * st
            b = abs(d) > 1e-12 ? (n * ste - st * se) / d : 0
            a = (se - b * st) / n
            for y in 0..<H { use[y] = e[y] > a + b * Double(y) / Double(H) - log(1.3) }
        }
        let cap = e.max() ?? 0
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
    /// fit is fitting bark. Gain is fixed, so level / exposure is radiance. The 0.15 factor tolerates
    /// twilight's east–west gradient (the sunset side is several times brighter). Neighbouring frames within
    /// ±5 minutes are preferred; once the sweep outlives that window, fall back to the whole sweep.
    public static func skyFloor(for f: Frame, among all: [Frame]) -> Float {
        func radiance(within limit: TimeInterval?) -> [Double] {
            all.filter { !($0.time == f.time && $0.pointing == f.pointing)   // never the frame itself
                && (limit == nil || abs($0.time.timeIntervalSince(f.time)) < limit!) }.compactMap { $0.radiance }
        }
        let nearby = radiance(within: 300)
        guard let ref = (nearby.isEmpty ? radiance(within: nil) : nearby).max() else { return 0 }
        return Float(0.15 * ref * f.exposure)
    }

    /// Sky mask (true = open sky):
    /// - brighter than 55 % of the row's sky level (or the cross-frame floor), then
    /// - closed with a 0.5° disc: wires and thin branches are passable (stacking rejects them as they drift by),
    /// - opened with a 1° disc: a gap the telephoto can't see through isn't a gap,
    /// - only sky connected to the top of the frame counts (windows reflecting the sky are not sky).
    public static func skyMask(_ f: Frame, floor: Float, cam: WideCameraModel = WideCameraModel()) -> [Bool] {
        let W = f.width, H = f.height
        var m = [Bool](repeating: false, count: W * H)
        for y in 0..<H {
            let thr = min(0.55 * max(f.rowSky[y], floor), 0.92)
            for x in 0..<W { m[y * W + x] = f.lum[y * W + x] > thr }
        }
        let pxPerDeg = cam.focalPx * .pi / 180 / Double(binning)
        let rc = max(1, Int((0.25 * pxPerDeg).rounded())), ro = max(1, Int((0.5 * pxPerDeg).rounded()))
        m = morph(m, W, H, rc, erode: false); m = morph(m, W, H, rc, erode: true)     // closing
        m = morph(m, W, H, ro, erode: true); m = morph(m, W, H, ro, erode: false)     // opening
        return connectedToTop(m, W, H)
    }

    /// Classify every frame and merge them into a map, keeping any hand edits from `previous`.
    public static func buildMap(_ frames: [Frame], cam: WideCameraModel = WideCameraModel(), site: Site?, previous: HorizonMap?) -> HorizonMap {
        var acc = Accumulator(cam: cam, site: site)
        acc.keepManualEdits(from: previous)
        for f in frames {
            let m = skyMask(f, floor: skyFloor(for: f, among: frames), cam: cam)
            acc.add(mask: m, width: f.width, height: f.height, pointing: f.pointing)
        }
        return acc.map
    }

    static func morph(_ m: [Bool], _ W: Int, _ H: Int, _ r: Int, erode: Bool) -> [Bool] {
        var offs = [(Int, Int)]()
        for j in -r...r { for i in -r...r where i * i + j * j <= r * r { offs.append((i, j)) } }
        var out = [Bool](repeating: false, count: m.count)
        out.withUnsafeMutableBufferPointer { o in
            parallelRows(H) { y in
                for x in 0..<W {
                    var v = erode
                    for (i, j) in offs {
                        let xx = x + i, yy = y + j
                        let s = (xx < 0 || yy < 0 || xx >= W || yy >= H) ? m[y * W + x] : m[yy * W + xx]
                        if erode ? !s : s { v = !erode; break }
                    }
                    o[y * W + x] = v
                }
            }
        }
        return out
    }

    static func connectedToTop(_ m: [Bool], _ W: Int, _ H: Int) -> [Bool] {
        var out = [Bool](repeating: false, count: m.count)
        var stack = (0..<W).filter { m[$0] }
        for p in stack { out[p] = true }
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

        public mutating func add(mask: [Bool], width W: Int, height H: Int, pointing: AltAz) {
            let b = Double(HorizonSurvey.binning)
            for y in 0..<H {
                for x in 0..<W {
                    let px = (Double(x) + 0.5) * b, py = (Double(y) + 0.5) * b
                    let h = cam.altAz(x: px, y: py, pointing: pointing)
                    guard let i = map.index(alt: h.alt, az: h.az) else { continue }
                    let r = hypot((px - Double(cam.width) / 2) / (Double(cam.width) / 2), (py - Double(cam.height) / 2) / (Double(cam.height) / 2))
                    let w = pow(max(0.05, 1 - r), 2)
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
    }

    /// Drive the full sweep: slew, expose, keep a reduced copy of each frame, then classify everything
    /// together. Moves the arm. Best at twilight: bright, even sky with obstructions in silhouette.
    public static func run(rig: SeestarRig, previous: HorizonMap?, saveFramesTo folder: URL? = nil,
                           progress: @escaping @Sendable (Progress) -> Void) async throws -> HorizonMap {
        let st = await rig.status()
        guard let site = st.site else { throw AlpacaError.badResponse("telescope did not report its site") }
        let points = plan()
        var frames = [Frame]()
        var exposure = 0.02
        if let folder { try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        // Pre-flight: one adaptive probe frame. A sweep started in daylight can't find any sky — every frame
        // would classify as open sky and poison the map — so refuse to move the arm for 15 minutes pointlessly.
        try await preflight(rig, to: points[0], site: site)
        for (k, p) in points.enumerated() {
            try Task.checkCancellation()
            progress(Progress(index: k, total: points.count, message: String(format: "Slewing to %.0f° %@", p.alt, Astro.compass(p.az)), map: nil))
            try await rig.slew(to: Astro.equatorial(p, site: site, date: Date()))
            try await rig.waitWhileSlewing()
            var frame: Frame? = nil, raw: RigExposure? = nil
            for _ in 0..<4 {
                progress(Progress(index: k, total: points.count, message: String(format: "Exposing %.3f s", exposure), map: nil))
                let start = Date()
                let e = try await rig.expose(.wide, seconds: exposure, gain: 80)
                let now = await rig.status()   // where the mount actually is, not where we asked it to go
                let f = Frame(cfa: e.cfa, pointing: AltAz(alt: now.altitude ?? p.alt, az: now.azimuth ?? p.az), exposure: exposure, time: start)
                frame = f; raw = e
                if f.p97 > 0.97, exposure > 0.0003 { exposure *= 0.4; continue }            // sky clipped
                let ref = frames.compactMap { $0.radiance }.last
                if ref == nil, f.p97 < 0.35, exposure < 4 { exposure *= min(4, 0.7 / Double(max(f.p97, 0.01))); continue }
                break
            }
            guard let f = frame, let e = raw else { continue }
            // A frame that's still clipped after shortening can't be classified — its "sky" is sensor
            // saturation everywhere. Keep it out of the map (it's still worth saving for inspection).
            if f.p97 > 0.97 {
                if let folder {
                    var hdr = e.header
                    hdr.set("MNT-ALT", f.pointing.alt, comment: "mount altitude, degrees")
                    hdr.set("MNT-AZ", f.pointing.az, comment: "mount azimuth, degrees")
                    try? FITS.write(e.cfa, header: hdr, to: folder.appendingPathComponent(String(format: "horizon_%02d.fits", k)), depth: .uint16)
                }
                progress(Progress(index: k + 1, total: points.count, message: String(format: "Point %d: sky still saturated — skipped", k + 1), map: nil))
                continue
            }
            frames.append(f)
            // Only frames that really contain sky steer the exposure; a tree filling the view must not.
            if f.p97 < 0.97, f.p97 > 2 * skyFloor(for: f, among: frames) { exposure *= 0.7 / Double(max(f.p97, 0.05)) }
            if let folder {
                var hdr = e.header
                hdr.set("MNT-ALT", f.pointing.alt, comment: "mount altitude, degrees")
                hdr.set("MNT-AZ", f.pointing.az, comment: "mount azimuth, degrees")
                try? FITS.write(e.cfa, header: hdr, to: folder.appendingPathComponent(String(format: "horizon_%02d.fits", k)), depth: .uint16)
            }
            let preview = buildMap(frames, site: site, previous: previous)
            progress(Progress(index: k + 1, total: points.count, message: "Mapped \(k + 1) of \(points.count)", map: preview))
        }
        return buildMap(frames, site: site, previous: previous)
    }

    /// One adaptive wide-angle probe at the sweep's first pointing. Throws when even the shortest exposure
    /// clips, i.e. the sky is daylight-bright and a silhouette survey can't work.
    static func preflight(_ rig: SeestarRig, to p: AltAz, site: Site) async throws {
        try await rig.slew(to: Astro.equatorial(p, site: site, date: Date()))
        try await rig.waitWhileSlewing()
        var exposure = 0.02
        var clipped = true
        for _ in 0..<4 {
            let e = try await rig.expose(.wide, seconds: exposure, gain: 80)
            let d = e.cfa.data
            let p97 = Stats.percentile(Array(d.enumerated().filter { $0.offset % 17 == 0 }.map(\.element)), 0.97)
            clipped = p97 > 0.97
            if !clipped { return }
            if exposure <= 0.0003 { break }
            exposure *= 0.4
        }
        if clipped {
            throw AlpacaError.badResponse("The sky is still saturated at the shortest exposure — it's too bright to survey. Run the horizon sweep at twilight.")
        }
    }
}
