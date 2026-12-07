import Foundation

/// Horizontal coordinates, degrees. Azimuth is measured from north through east.
public struct AltAz: Hashable, Sendable, Codable {
    public var alt: Double
    public var az: Double
    public init(alt: Double, az: Double) { self.alt = alt; self.az = az }
}

public struct Site: Hashable, Sendable, Codable {
    public var latitude: Double      // degrees, north positive
    public var longitude: Double     // degrees, east positive
    public init(latitude: Double, longitude: Double) { self.latitude = latitude; self.longitude = longitude }
}

/// Low-precision positional astronomy (≈ arc-minute level) — plenty for pointing, scheduling and horizon checks.
public enum Astro {
    static let d2r = Double.pi / 180

    public static func julianDate(_ d: Date) -> Double { d.timeIntervalSince1970 / 86400 + 2440587.5 }

    /// Local mean sidereal time in degrees.
    public static func lst(_ d: Date, longitude: Double) -> Double {
        let jd = julianDate(d), t = (jd - 2451545.0) / 36525
        let gmst = 280.46061837 + 360.98564736629 * (jd - 2451545.0) + 0.000387933 * t * t - t * t * t / 38710000
        return norm360(gmst + longitude)
    }

    /// IAU 1976 precession matrix from J2000 to the equator and equinox of `date`.
    static func precessionMatrix(_ date: Date) -> [[Double]] {
        let t = (julianDate(date) - 2451545.0) / 36525, as2r = d2r / 3600
        let zeta = (2306.2181 * t + 0.30188 * t * t + 0.017998 * t * t * t) * as2r
        let z = (2306.2181 * t + 1.09468 * t * t + 0.018203 * t * t * t) * as2r
        let th = (2004.3109 * t - 0.42665 * t * t - 0.041833 * t * t * t) * as2r
        let cz = cos(zeta), sz = sin(zeta), cZ = cos(z), sZ = sin(z), ct = cos(th), st = sin(th)
        return [[cz * ct * cZ - sz * sZ, -sz * ct * cZ - cz * sZ, -st * cZ],
                [cz * ct * sZ + sz * cZ, -sz * ct * sZ + cz * cZ, -st * sZ],
                [cz * st, -sz * st, ct]]
    }

    static func rotate(_ c: SkyCoord, _ m: [[Double]], transpose: Bool) -> SkyCoord {
        let ra = c.ra * d2r, dec = c.dec * d2r
        let v = [cos(dec) * cos(ra), cos(dec) * sin(ra), sin(dec)]
        var w = [0.0, 0, 0]
        for i in 0..<3 { for j in 0..<3 { w[i] += (transpose ? m[j][i] : m[i][j]) * v[j] } }
        return SkyCoord(ra: norm360(atan2(w[1], w[0]) / d2r), dec: asin(max(-1, min(1, w[2]))) / d2r)
    }

    /// Catalogue (J2000) → apparent-epoch (JNow) coordinates, which is what the Seestar's mount speaks.
    public static func toJNow(_ c: SkyCoord, date: Date = Date()) -> SkyCoord { rotate(c, precessionMatrix(date), transpose: false) }
    public static func toJ2000(_ c: SkyCoord, date: Date = Date()) -> SkyCoord { rotate(c, precessionMatrix(date), transpose: true) }

    public static func norm360(_ x: Double) -> Double { let r = x.truncatingRemainder(dividingBy: 360); return r < 0 ? r + 360 : r }

    /// Equatorial (J2000-ish/JNow — the difference is irrelevant at this precision) → horizontal.
    public static func altAz(_ c: SkyCoord, site: Site, date: Date) -> AltAz {
        let ha = (lst(date, longitude: site.longitude) - c.ra) * d2r
        let dec = c.dec * d2r, lat = site.latitude * d2r
        let sinAlt = sin(dec) * sin(lat) + cos(dec) * cos(lat) * cos(ha)
        let alt = asin(max(-1, min(1, sinAlt)))
        let y = -cos(dec) * sin(ha)
        let x = sin(dec) * cos(lat) - cos(dec) * sin(lat) * cos(ha)
        return AltAz(alt: alt / d2r, az: norm360(atan2(y, x) / d2r))
    }

    /// Horizontal → equatorial.
    public static func equatorial(_ h: AltAz, site: Site, date: Date) -> SkyCoord {
        let alt = h.alt * d2r, az = h.az * d2r, lat = site.latitude * d2r
        let sinDec = sin(alt) * sin(lat) + cos(alt) * cos(lat) * cos(az)
        let dec = asin(max(-1, min(1, sinDec)))
        let y = -sin(az) * cos(alt)
        let x = sin(alt) * cos(lat) - cos(alt) * sin(lat) * cos(az)
        let ha = atan2(y, x) / d2r
        return SkyCoord(ra: norm360(lst(date, longitude: site.longitude) - ha), dec: dec / d2r)
    }

    /// Parallactic angle at a horizontal direction: the angle from the direction of the celestial pole to the
    /// zenith, positive west of the meridian. An equatorially mounted camera keeps its axes on RA/Dec, so its
    /// image is rolled by this much against the horizon.
    public static func parallacticAngle(_ h: AltAz, latitude: Double) -> Double {
        let alt = h.alt * d2r, az = h.az * d2r, lat = latitude * d2r
        let dec = asin(max(-1, min(1, sin(alt) * sin(lat) + cos(alt) * cos(lat) * cos(az))))
        let ha = atan2(-sin(az) * cos(alt), sin(alt) * cos(lat) - cos(alt) * sin(lat) * cos(az))
        return atan2(sin(ha), tan(lat) * cos(dec) - sin(dec) * cos(ha)) / d2r
    }

    /// Low-precision Sun position (good to ~0.01°).
    public static func sun(_ d: Date) -> SkyCoord {
        let n = julianDate(d) - 2451545.0
        let L = norm360(280.460 + 0.9856474 * n), g = norm360(357.528 + 0.9856003 * n) * d2r
        let lambda = (L + 1.915 * sin(g) + 0.020 * sin(2 * g)) * d2r
        let eps = (23.439 - 0.0000004 * n) * d2r
        let ra = atan2(cos(eps) * sin(lambda), cos(lambda)) / d2r
        let dec = asin(sin(eps) * sin(lambda)) / d2r
        return SkyCoord(ra: norm360(ra), dec: dec)
    }

    /// Low-precision Moon position (geocentric, good to ~0.3°, plus up to 1° of parallax — fine for a chart).
    public static func moon(_ d: Date) -> SkyCoord {
        let t = (julianDate(d) - 2451545.0) / 36525
        func s(_ a: Double) -> Double { sin(a * d2r) }
        let lambda = 218.32 + 481267.881 * t + 6.29 * s(135.0 + 477198.87 * t) - 1.27 * s(259.3 - 413335.36 * t)
            + 0.66 * s(235.7 + 890534.22 * t) + 0.21 * s(269.9 + 954397.74 * t)
            - 0.19 * s(357.5 + 35999.05 * t) - 0.11 * s(186.5 + 966404.03 * t)
        let beta = 5.13 * s(93.3 + 483202.02 * t) + 0.28 * s(228.2 + 960400.89 * t)
            - 0.28 * s(318.3 + 6003.15 * t) - 0.17 * s(217.6 - 407332.21 * t)
        let l = lambda * d2r, b = beta * d2r, eps = 23.439 * d2r
        let x = cos(b) * cos(l), y = cos(eps) * cos(b) * sin(l) - sin(eps) * sin(b), z = sin(eps) * cos(b) * sin(l) + cos(eps) * sin(b)
        return SkyCoord(ra: norm360(atan2(y, x) / d2r), dec: asin(z) / d2r)
    }

    /// Fraction of the Moon's disc that's lit, 0…1.
    public static func moonIllumination(_ d: Date) -> Double {
        let elong = moon(d).separation(sun(d)) * d2r
        return (1 - cos(elong)) / 2
    }

    public static func sunAltitude(site: Site, date: Date) -> Double { altAz(sun(date), site: site, date: date).alt }

    /// Next time (searching forward from `from`, up to 36 h) the Sun crosses `altitude` going the given way.
    public static func nextSunCrossing(altitude: Double, rising: Bool, site: Site, from: Date) -> Date? {
        let step: TimeInterval = 300
        var t = from, prev = sunAltitude(site: site, date: t)
        for _ in 0..<(36 * 12) {
            let t2 = t.addingTimeInterval(step), a = sunAltitude(site: site, date: t2)
            if rising ? (prev < altitude && a >= altitude) : (prev > altitude && a <= altitude) {
                // refine by bisection
                var lo = t, hi = t2
                for _ in 0..<12 {
                    let mid = lo.addingTimeInterval(hi.timeIntervalSince(lo) / 2)
                    let am = sunAltitude(site: site, date: mid)
                    if rising == (am < altitude) { lo = mid } else { hi = mid }
                }
                return hi
            }
            t = t2; prev = a
        }
        return nil
    }

    public static func formatRA(_ deg: Double) -> String {
        let h = norm360(deg) / 15
        let hh = Int(h), mm = Int((h - Double(hh)) * 60), ss = Int(((h - Double(hh)) * 60 - Double(mm)) * 60)
        return String(format: "%02dh %02dm %02ds", hh, mm, ss)
    }

    public static func formatDec(_ deg: Double) -> String {
        let s = deg < 0 ? "−" : "+", a = abs(deg)
        let d = Int(a), m = Int((a - Double(d)) * 60), sec = Int(((a - Double(d)) * 60 - Double(m)) * 60)
        return String(format: "%@%02d° %02d′ %02d″", s, d, m, sec)
    }

    public static func compass(_ az: Double) -> String {
        let names = ["N", "NNE", "NE", "ENE", "E", "ESE", "SE", "SSE", "S", "SSW", "SW", "WSW", "W", "WNW", "NW", "NNW"]
        return names[Int((norm360(az) + 11.25) / 22.5) % 16]
    }
}
