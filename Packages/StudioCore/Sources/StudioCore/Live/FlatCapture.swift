import Foundation

/// Shoots master flats with a light panel — a phone showing a plain white screen laid on the lens — with as
/// little handling as possible: point the tube straight up, wait until the panel is on, find an exposure for
/// each filter, shoot the flats, ask for the panel to come off, shoot matching dark flats through the
/// scope's own dark filter, and save one master flat per filter into the library.
public enum FlatCapture {
    public enum Event: Sendable {
        case note(String)
        case pointing
        case waitingForPanel
        case panelFound
        case metering(filter: String, seconds: Double, gain: Int, level: Double)
        case flat(filter: String, done: Int, total: Int, seconds: Double)
        /// The light flats are done: the panel can come off.
        case removePanel
        case dark(done: Int, total: Int)
        case finished([FlatInfo])
    }

    public struct Options: Sendable {
        public var filters: [String] = ["LP", "IR"]
        public var frames = 24
        public var darkFrames = 16
        /// Point the tube at the zenith first (the panel lies flat on the lens).
        public var pointUp = true
        public init() {}
    }

    public static let bias: Float = 2065 / 65535
    /// Aim for this much of full scale above the bias: well clear of the noise, well clear of saturation.
    static let target = 0.40
    /// Shorter than this, a phone screen's flicker (PWM) can print bands across a rolling-shutter frame.
    static let minFlickerSafe = 0.25

    /// What one frame says about the panel.
    public struct Level: Sendable {
        public var median: Double      // above bias, fraction of full scale
        public var high: Double        // 99.9th percentile, raw
        public var evenness: Double    // darkest ÷ brightest of 4×4 block medians
        /// A lit panel fills the frame: bright everywhere, no more uneven than the optics' falloff.
        public var lit: Bool { median > 0.008 && evenness > 0.2 }
        public var saturated: Bool { high > 0.97 }
    }

    public static func measure(_ cfa: Image) -> Level {
        let w = cfa.width, h = cfa.height
        var all = [Float](); all.reserveCapacity(w * h / 49)
        var blocks = [[Float]](repeating: [], count: 16)
        for y in stride(from: 0, to: h, by: 7) { for x in stride(from: 0, to: w, by: 7) {
            let v = cfa.data[y * w + x]
            let by = min(3, y * 4 / h), bx = min(3, x * 4 / w)
            all.append(v); blocks[by * 4 + bx].append(v)
        } }
        all.sort()
        let med = Double(all[all.count / 2] - bias)
        let hi = Double(all[min(all.count - 1, all.count * 999 / 1000)])
        let bm = blocks.map { b -> Double in var s = b; s.sort(); return s.isEmpty ? 0 : Double(s[s.count / 2] - bias) }
        let even = (bm.max() ?? 0) > 0 ? max(0, bm.min() ?? 0) / bm.max()! : 0
        return Level(median: med, high: hi, evenness: even)
    }

    /// Rows that brighten and dim in a band pattern: a flickering screen caught by the rolling shutter.
    public static func flickerBanding(_ cfa: Image) -> Double {
        let w = cfa.width, h = cfa.height
        var rows = [Double]()
        for y in stride(from: h / 4, to: 3 * h / 4, by: 2) {
            var s = 0.0, n = 0
            for x in stride(from: w / 4, to: 3 * w / 4, by: 6) { s += Double(cfa.data[y * w + x]); n += 1 }
            rows.append(s / Double(n) - Double(bias))
        }
        // Compare each row with its neighbourhood (removes the smooth falloff).
        var dev = [Double]()
        for i in 8..<(rows.count - 8) {
            let local = rows[(i - 8)...(i + 8)].reduce(0, +) / 17
            if local > 0 { dev.append(rows[i] / local - 1) }
        }
        guard !dev.isEmpty else { return 0 }
        return (dev.map { $0 * $0 }.reduce(0, +) / Double(dev.count)).squareRoot()
    }

    public static func run(rig: SeestarRig, options o: Options, flatsDir: URL,
                           event: @escaping @Sendable (Event) -> Void) async throws -> [FlatInfo] {
        let filters = o.filters.compactMap { name in rig.filterIndex(name).map { (name: name, index: $0) } }
        guard !filters.isEmpty else { throw AlpacaError.badResponse("this scope has none of the filters \(o.filters.joined(separator: ", "))") }
        guard let darkIndex = rig.filterIndex("Dark") else { throw AlpacaError.badResponse("this scope has no dark filter for the dark flats") }
        let restore = await rig.currentFilter()
        defer { if let r = restore { Task { try? await rig.setFilter(r) } } }
        let minExp = max(0.001, (try? await rig.client.double(RigCamera.telephoto.device, "exposuremin")) ?? 0.001)

        if o.pointUp {
            event(.pointing)
            try await rig.pointUp()
        }

        // 1. Wait for the panel, through the first filter.
        try await rig.setFilter(filters[0].index)
        event(.waitingForPanel)
        var gain = 200, seconds = 0.5
        var last: Level? = nil
        while true {
            try Task.checkCancellation()
            let e = try await rig.expose(.telephoto, seconds: seconds, gain: gain)
            let l = measure(e.cfa)
            if l.lit || l.saturated {
                // Twice in a row at a similar level: it's down and settled.
                if let p = last, (p.lit || p.saturated), abs(l.median - p.median) <= 0.15 * max(l.median, p.median) || (l.saturated && p.saturated) { break }
                event(.note(l.saturated ? "Something bright is on the lens — checking it's settled" : String(format: "Panel seen (%.0f%% full) — checking it's settled", l.median * 100)))
            }
            last = l
        }
        event(.panelFound)

        // 2. Per filter: meter, then shoot.
        struct Shot { var name: String; var seconds: Double; var gain: Int; var sum: [Float]; var n: Int; var header: FITSHeader; var w: Int; var h: Int }
        var sums = [Shot]()
        for (fi, f) in filters.enumerated() {
            try Task.checkCancellation()
            if fi > 0 { try await rig.setFilter(f.index) }
            var e = try await rig.expose(.telephoto, seconds: seconds, gain: gain)
            var l = measure(e.cfa)
            var tries = 0
            while tries < 10 {
                try Task.checkCancellation()
                tries += 1
                event(.metering(filter: f.name, seconds: seconds, gain: gain, level: l.median))
                guard l.lit || l.saturated else {
                    throw AlpacaError.badResponse("the panel went dark while metering \(f.name) — keep the phone's screen on (turn Auto-Lock off) and lying flat on the lens")
                }
                let good = !l.saturated && abs(l.median - target) < 0.08
                if good && seconds >= minFlickerSafe { break }
                // Next exposure: aim for the target level; saturated means "much shorter".
                var next = l.saturated ? seconds / 6 : seconds * target / max(l.median, 1e-4)
                if next < minFlickerSafe && gain > 0 {
                    // Too bright for a flicker-safe exposure at this gain: drop the gain (200 → 0 is ×10 less) instead.
                    let g = 0, scale = pow(10, Double(gain - g) / 200)
                    gain = g; next *= scale
                }
                if good && next >= seconds * 0.9 { break }   // as good as it gets
                next = min(30, max(minExp, next))
                if next == minExp && l.saturated {
                    throw AlpacaError.badResponse("the panel is too bright even at the shortest exposure — turn the phone's brightness down or add a layer of white cloth")
                }
                if next >= 30 && l.median < target / 3 {
                    throw AlpacaError.badResponse("the panel is too dim through \(f.name) — turn the phone's brightness up")
                }
                seconds = (next * 1000).rounded() / 1000
                e = try await rig.expose(.telephoto, seconds: seconds, gain: gain)
                l = measure(e.cfa)
            }
            if seconds < minFlickerSafe {
                event(.note(String(format: "%@: %.3f s is short enough that a flickering screen could band the flats — lower the phone's brightness next time", f.name, seconds)))
            }
            let band = flickerBanding(e.cfa)
            if band > 0.01 {
                event(.note(String(format: "%@: rows vary by %.1f%% — the screen may be flickering; lower its brightness or add cloth if the result shows bands", f.name, band * 100)))
            }

            var sum = [Float](repeating: 0, count: e.cfa.data.count)
            var header = e.header
            let first = l.median
            for i in 0..<o.frames {
                try Task.checkCancellation()
                let x = i == 0 ? e : try await rig.expose(.telephoto, seconds: seconds, gain: gain)
                let lx = measure(x.cfa)
                guard lx.lit, abs(lx.median - first) < 0.25 * first else {
                    throw AlpacaError.badResponse(lx.lit ? "the panel's brightness changed mid-way through \(f.name) (the screen dimming?) — turn off Auto-Brightness and True Tone"
                                                         : "the panel went dark during the \(f.name) flats — keep the screen on and the phone on the lens")
                }
                for k in 0..<sum.count { sum[k] += x.cfa.data[k] }
                header = x.header
                event(.flat(filter: f.name, done: i + 1, total: o.frames, seconds: seconds))
            }
            sums.append(Shot(name: f.name, seconds: seconds, gain: gain, sum: sum, n: o.frames, header: header, w: e.cfa.width, h: e.cfa.height))
        }

        // 3. Panel off; dark flats through the dark filter (the phone can come off any time now).
        event(.removePanel)
        try await rig.setFilter(darkIndex)
        var darks = [String: [Float]]()       // by exposure+gain
        let groups = Dictionary(grouping: sums, by: { String(format: "%.3f@%d", $0.seconds, $0.gain) })
        let totalDarks = groups.count * o.darkFrames
        var doneDarks = 0
        for (key, g) in groups {
            var sum = [Float](repeating: 0, count: g[0].sum.count)
            for _ in 0..<o.darkFrames {
                try Task.checkCancellation()
                let d = try await rig.expose(.telephoto, seconds: g[0].seconds, gain: g[0].gain, light: false)
                for k in 0..<sum.count { sum[k] += d.cfa.data[k] }
                doneDarks += 1
                event(.dark(done: doneDarks, total: totalDarks))
            }
            darks[key] = sum.map { $0 / Float(o.darkFrames) }
        }

        // 4. Masters.
        try FileManager.default.createDirectory(at: flatsDir, withIntermediateDirectories: true)
        let df = DateFormatter(); df.locale = Locale(identifier: "en_US_POSIX"); df.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = df.string(from: Date())
        var saved = [FlatInfo]()
        for s in sums {
            let key = String(format: "%.3f@%d", s.seconds, s.gain)
            let mean = s.sum.map { $0 / Float(s.n) }
            let master = MasterFlat.make(flat: mean, dark: darks[key] ?? [Float](repeating: bias, count: mean.count), width: s.w, height: s.h)
            var h = s.header
            let filter = FlatLibrary.normalise(s.name)
            h.setString("IMAGETYP", "Flat")
            h.setString("FILTER", filter)
            h.set("STACKCNT", s.n)
            h.set("DARKCNT", o.darkFrames)
            for k in ["RA", "DEC", "OBJECT"] { h.remove(k) }
            let url = flatsDir.appendingPathComponent("MasterFlat_\(filter)_\(stamp).fit")
            try FITS.write(master, header: h, to: url)
            saved.append(FlatInfo(url: url, filter: filter, date: h.dateObs ?? Date(), exposure: s.seconds, frames: s.n, focus: h.int("FOCUSPOS")))
        }
        event(.finished(saved))
        return saved
    }
}

extension SeestarRig {
    /// Point the tube (nearly) straight up and stop tracking, so a panel laid on the lens stays put.
    public func pointUp() async throws {
        let lat = try await client.double(Self.telescope, "sitelatitude")
        let lon = try await client.double(Self.telescope, "sitelongitude")
        let target = Astro.equatorial(AltAz(alt: 88, az: 180), site: Site(latitude: lat, longitude: lon), date: Date())
        try await slew(to: target)
        try await waitWhileSlewing()
        try? await setTracking(false)
    }
}
