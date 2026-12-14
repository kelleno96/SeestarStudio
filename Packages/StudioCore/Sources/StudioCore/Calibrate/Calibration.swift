import Foundation

public struct DarkInfo: Codable, Hashable, Sendable, Identifiable {
    public var url: URL
    public var exposure: Double
    public var temperature: Double
    public var date: Date?
    /// Camera gain the dark was taken at. Darks only calibrate lights of the same gain. Seestar's own darks
    /// are gain 200, which is also what we assume when a file doesn't say.
    public var gain: Int?
    public var id: URL { url }
    public static let defaultGain = 200
    public var effectiveGain: Int { gain ?? Self.defaultGain }

    public init(url: URL, exposure: Double, temperature: Double, date: Date?, gain: Int? = nil) {
        self.url = url; self.exposure = exposure; self.temperature = temperature; self.date = date; self.gain = gain
    }

    /// Parse "MasterDark_5_10.0s_17.0C_20261107-222736.fit"; falls back to the header.
    public static func from(_ url: URL) -> DarkInfo? {
        let name = url.deletingPathExtension().lastPathComponent
        let parts = name.split(separator: "_")
        var exp: Double?, temp: Double?
        for p in parts {
            if p.hasSuffix("s"), let v = Double(p.dropLast()) { exp = v }
            if p.hasSuffix("C"), let v = Double(p.dropLast()) { temp = v }
        }
        let h = try? FITS.readHeader(url)
        exp = exp ?? h?.exposure; temp = temp ?? h?.temperature
        guard let e = exp else { return nil }
        return DarkInfo(url: url, exposure: e, temperature: temp ?? 20, date: SeestarNames.date(fromName: name),
                        gain: h?.gain.map { Int($0.rounded()) })
    }
}

public enum DarkLibrary {
    public static func scan(_ folder: URL) -> [DarkInfo] {
        guard let e = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil) else { return [] }
        var out = [DarkInfo]()
        for case let u as URL in e where ["fit", "fits"].contains(u.pathExtension.lowercased()) {
            if let d = DarkInfo.from(u) { out.append(d) }
        }
        return out.sorted { ($0.exposure, $0.temperature) < ($1.exposure, $1.temperature) }
    }

    /// Choose the best dark: exact exposure preferred, then closest temperature.
    /// Only darks taken at the light's gain are usable.
    public static func matching(gain: Int?, in darks: [DarkInfo]) -> [DarkInfo] {
        let g = gain ?? DarkInfo.defaultGain
        return darks.filter { $0.effectiveGain == g }
    }

    /// Would new darks help? True when nothing at this gain exists yet, or the sensor is more than `margin`
    /// degrees outside the temperature range the existing darks (at this gain) cover.
    public static func needsDarks(temperature: Double, gain: Int, in darks: [DarkInfo], margin: Double = 1) -> Bool {
        let same = matching(gain: gain, in: darks)
        guard let lo = same.map(\.temperature).min(), let hi = same.map(\.temperature).max() else { return true }
        return temperature < lo - margin || temperature > hi + margin
    }

    public static func best(for exposure: Double, temperature: Double, in darks: [DarkInfo]) -> DarkInfo? {
        darks.min { a, b in cost(a, exposure, temperature) < cost(b, exposure, temperature) }
    }
    static func cost(_ d: DarkInfo, _ e: Double, _ t: Double) -> Double {
        let expPenalty = abs(d.exposure - e) < 0.01 ? 0 : 100 + abs(log(d.exposure / e)) * 50
        return expPenalty + abs(d.temperature - t)
    }
}

/// A loaded master dark ready to calibrate lights.
public final class MasterDark: @unchecked Sendable {
    public let info: DarkInfo
    public let image: Image
    public let bias: Float
    public let hotPixels: [Int32]      // indices in the CFA plane
    public let median: Float

    init(info: DarkInfo, image: Image, bias: Float, hotPixels: [Int32], median: Float) {
        self.info = info; self.image = image; self.bias = bias; self.hotPixels = hotPixels; self.median = median
    }

    public init(info: DarkInfo, bias: Float) throws {
        self.info = info
        let (img, h) = try FITS.read(info.url)
        self.image = img
        let b = h.double("BIAS").map { Float($0) / 65535 } ?? bias
        self.bias = b
        let sample = Stats.sample(img)
        let (m, s) = Stats.medianSigma(sample)
        median = m
        let thr = m + max(8 * s, 0.002)
        var hot = [Int32]()
        img.data.withUnsafeBufferPointer { p in
            for i in 0..<p.count where p[i] > thr { hot.append(Int32(i)) }
        }
        hotPixels = hot
    }
}

public enum DarkMode: String, Codable, CaseIterable, Sendable, Identifiable {
    case modeled = "Modeled for each frame's exact temperature"
    case nearest = "Nearest master dark"
    public var id: String { rawValue }
}

public struct CalibrationOptions: Codable, Hashable, Sendable {
    public var useDarks = true
    public var darkMode: DarkMode = .modeled
    public var optimizeDarkScale = true
    public var cosmeticCorrection = true
    public var cosmeticSigma: Float = 6
    /// Divide by the library's master flat for the frame's filter. Optional so settings saved before flats
    /// existed still load; nil = on.
    public var useFlats: Bool? = nil
    public var appliesFlats: Bool { useFlats ?? true }
    public init() {}
}

public enum Calibrator {
    /// Calibrate a raw CFA light. Returns the calibrated frame and the dark scale used.
    public static func calibrate(_ light: Image, lightTemperature: Double, dark: MasterDark?, pattern: BayerPattern,
                                 options: CalibrationOptions) -> (Image, Float) {
        var out = light
        var k: Float = 1
        if let d = dark, options.useDarks, d.image.width == light.width, d.image.height == light.height {
            if options.optimizeDarkScale {
                k = optimalDarkScale(light: light, dark: d)
            } else {
                // Temperature scaling: dark current roughly doubles every ~6.3 °C.
                k = Float(pow(2.0, (lightTemperature - d.info.temperature) / 6.3))
            }
            let bias = d.bias
            out.data.withUnsafeMutableBufferPointer { o in
                d.image.data.withUnsafeBufferPointer { dk in
                    parallelRows(light.height) { y in
                        let b = y * light.width
                        for i in b..<(b + light.width) { o[i] = o[i] - bias - k * (dk[i] - bias) }
                    }
                }
            }
            // Hot pixels known from the dark are always fixed.
            if options.cosmeticCorrection { fixPixels(&out, d.hotPixels, pattern: pattern) }
        } else {
            let bias: Float = 2065 / 65535
            out.mapInPlace { $0 - bias }
        }
        if options.cosmeticCorrection { cosmetic(&out, pattern: pattern, sigma: options.cosmeticSigma) }
        return (out, k)
    }

    /// Find the dark scale that minimises the noise of the calibrated frame (on a sample).
    static func optimalDarkScale(light: Image, dark: MasterDark) -> Float {
        let w = light.width, h = light.height
        // Sample a central region on a stride, using only same-colour pixels (stride 2).
        var li = [Float](), di = [Float]()
        let x0 = w / 4, x1 = 3 * w / 4, y0 = h / 4, y1 = 3 * h / 4
        var y = y0
        while y < y1 { var x = x0; while x < x1 { let i = y * w + x; li.append(light.data[i]); di.append(dark.image.data[i]); x += 6 }; y += 6 }
        let bias = dark.bias
        func noise(_ k: Float) -> Float {
            // High-pass: difference between neighbouring samples suppresses sky gradients and stars partly.
            var v = [Float](); v.reserveCapacity(li.count)
            for i in 1..<li.count {
                let a = li[i] - bias - k * (di[i] - bias), b = li[i - 1] - bias - k * (di[i - 1] - bias)
                v.append(a - b)
            }
            return Stats.medianSigma(v).sigma
        }
        var lo: Float = 0, hi: Float = 2.5
        for _ in 0..<24 {
            let m1 = lo + (hi - lo) * 0.382, m2 = lo + (hi - lo) * 0.618
            if noise(m1) < noise(m2) { hi = m2 } else { lo = m1 }
        }
        return (lo + hi) / 2
    }

    /// Replace listed pixels with the median of their same-colour neighbours.
    static func fixPixels(_ img: inout Image, _ list: [Int32], pattern: BayerPattern) {
        let w = img.width, h = img.height
        let src = img.data
        for i32 in list {
            let i = Int(i32), x = i % w, y = i / w
            img.data[i] = sameColourMedian(src, x, y, w, h)
        }
    }

    @inline(__always) static func sameColourMedian(_ p: [Float], _ x: Int, _ y: Int, _ w: Int, _ h: Int) -> Float {
        var v = [Float](); v.reserveCapacity(8)
        for dy in [-2, 0, 2] { for dx in [-2, 0, 2] where dx != 0 || dy != 0 {
            let xx = x + dx, yy = y + dy
            if xx >= 0, yy >= 0, xx < w, yy < h { v.append(p[yy * w + xx]) }
        } }
        v.sort()
        return v.isEmpty ? p[y * w + x] : (v[v.count / 2 - (v.count % 2 == 0 ? 1 : 0)] + v[v.count / 2]) / 2
    }

    /// Detect isolated hot/cold pixels (not stars): a pixel far above its same-colour neighbours
    /// whose immediate (other colour) neighbours stay near the background.
    public static func cosmetic(_ img: inout Image, pattern: BayerPattern, sigma: Float) {
        let w = img.width, h = img.height
        let sample = Stats.sample(img)
        let (bg, noise) = Stats.medianSigma(sample)
        let thr = sigma * max(noise, 1e-6)
        let src = img.data
        var fixes = [[(Int, Float)]](repeating: [], count: h)
        src.withUnsafeBufferPointer { p in
            fixes.withUnsafeMutableBufferPointer { F in
                parallelRows(h - 4) { yy in
                    let y = yy + 2
                    var local = [(Int, Float)]()
                    for x in 2..<(w - 2) {
                        let i = y * w + x, v = p[i]
                        let d = v - bg
                        if abs(d) < thr { continue }
                        // same-colour neighbours (distance 2)
                        var sm: Float = 0, mx: Float = -.infinity, mn: Float = .infinity
                        for o in [-2 * w - 2, -2 * w, -2 * w + 2, -2, 2, 2 * w - 2, 2 * w, 2 * w + 2] {
                            let q = p[i + o]; sm += q; mx = max(mx, q); mn = min(mn, q)
                        }
                        let mean = sm / 8
                        if d > 0 {
                            guard v - mx > thr else { continue }
                            // immediate neighbours (other colours) should not follow the spike
                            var nmax: Float = -.infinity
                            for o in [-w, w, -1, 1, -w - 1, -w + 1, w - 1, w + 1] { nmax = max(nmax, p[i + o]) }
                            if nmax - bg > 0.35 * d { continue }
                            local.append((i, mean))
                        } else {
                            guard mn - v > thr else { continue }
                            local.append((i, mean))
                        }
                    }
                    F[yy] = local
                }
            }
        }
        for row in fixes { for (i, v) in row { img.data[i] = v } }
    }
}

/// Helpers for Seestar file naming conventions.
public enum SeestarNames {
    /// "Light_M 42_10.0s_IRCUT_20261107-232737.fit" → local date.
    public static func date(fromName name: String) -> Date? {
        let pattern = try! NSRegularExpression(pattern: "(\\d{8})-(\\d{6})")
        let ns = name as NSString
        guard let m = pattern.firstMatch(in: name, range: NSRange(location: 0, length: ns.length)) else { return nil }
        let s = ns.substring(with: m.range(at: 1)) + ns.substring(with: m.range(at: 2))
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMddHHmmss"
        f.timeZone = .current
        return f.date(from: s)
    }

    public struct LightName: Sendable {
        public var target: String
        public var exposure: Double?
        public var filter: String?
        public var date: Date?
        public var isMosaic: Bool
    }

    public static func parseLight(_ name: String) -> LightName? {
        var base = (name as NSString).deletingPathExtension
        guard base.hasPrefix("Light_") else { return nil }
        base.removeFirst("Light_".count)
        var mosaic = false
        if base.hasPrefix("mosaic_") { mosaic = true; base.removeFirst("mosaic_".count) }
        // tail: _<exp>s_<filter>_<date>-<time>
        let parts = base.components(separatedBy: "_")
        guard parts.count >= 4 else { return LightName(target: base, exposure: nil, filter: nil, date: date(fromName: name), isMosaic: mosaic) }
        let exp = Double(parts[parts.count - 3].dropLast())
        let filter = parts[parts.count - 2]
        let target = parts[0..<(parts.count - 3)].joined(separator: "_")
        return LightName(target: target, exposure: exp, filter: filter, date: date(fromName: name), isMosaic: mosaic)
    }
}
