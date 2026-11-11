import Foundation

@inline(__always) func rad(_ d: Double) -> Double { d * .pi / 180 }
@inline(__always) func deg(_ r: Double) -> Double { r * 180 / .pi }

public struct SkyCoord: Codable, Hashable, Sendable {
    public var ra: Double   // degrees
    public var dec: Double
    public init(ra: Double, dec: Double) { self.ra = ra; self.dec = dec }

    /// Angular separation in degrees.
    public func separation(_ o: SkyCoord) -> Double {
        let d1 = rad(dec), d2 = rad(o.dec), dra = rad(o.ra - ra)
        let a = sin((d2 - d1) / 2), b = sin(dra / 2)
        return deg(2 * asin(min(1, sqrt(a * a + cos(d1) * cos(d2) * b * b))))
    }

    public var raHMS: String {
        var h = (ra / 15).truncatingRemainder(dividingBy: 24); if h < 0 { h += 24 }
        let hh = Int(h), mm = Int((h - Double(hh)) * 60), ss = ((h - Double(hh)) * 60 - Double(mm)) * 60
        return String(format: "%02dh %02dm %04.1fs", hh, mm, ss)
    }
    public var decDMS: String {
        let s = dec < 0 ? "−" : "+", a = abs(dec)
        let d = Int(a), m = Int((a - Double(d)) * 60), sec = ((a - Double(d)) * 60 - Double(m)) * 60
        return String(format: "%@%02d° %02d′ %02.0f″", s, d, m, sec)
    }
}

/// Gnomonic (TAN) projection with optional SIP distortion, FITS conventions.
/// Pixel coordinates used by the API are 0-based (x = column, y = row in file order).
public struct WCS: Codable, Hashable, Sendable {
    public var crval: SkyCoord
    public var crpix: (Double, Double) { (crpix1, crpix2) }
    public var crpix1: Double, crpix2: Double      // 1-based, FITS
    public var cd: [Double]                         // CD1_1, CD1_2, CD2_1, CD2_2 (deg/pixel)
    public var sipA: [String: Double] = [:]         // "p_q" → coeff
    public var sipB: [String: Double] = [:]
    public var sipAP: [String: Double] = [:]
    public var sipBP: [String: Double] = [:]
    public var sipOrder = 0

    public init(crval: SkyCoord, crpix1: Double, crpix2: Double, cd: [Double]) {
        self.crval = crval; self.crpix1 = crpix1; self.crpix2 = crpix2; self.cd = cd
    }

    public static func hasSolution(_ h: FITSHeader) -> Bool {
        h.has("CRVAL1") && h.has("CRVAL2") && (h.has("CD1_1") || h.has("CDELT1"))
    }

    public init?(header h: FITSHeader) {
        guard let r = h.double("CRVAL1"), let d = h.double("CRVAL2"), let p1 = h.double("CRPIX1"), let p2 = h.double("CRPIX2") else { return nil }
        crval = SkyCoord(ra: r, dec: d); crpix1 = p1; crpix2 = p2
        if let a = h.double("CD1_1") {
            cd = [a, h.double("CD1_2") ?? 0, h.double("CD2_1") ?? 0, h.double("CD2_2") ?? 0]
        } else if let c1 = h.double("CDELT1"), let c2 = h.double("CDELT2") {
            let rot = rad(h.double("CROTA2") ?? 0)
            cd = [c1 * cos(rot), -c2 * sin(rot), c1 * sin(rot), c2 * cos(rot)]
        } else { return nil }
        if (h.string("CTYPE1") ?? "").contains("SIP") {
            sipOrder = h.int("A_ORDER") ?? 0
            for card in h.cards {
                let k = card.key
                guard let v = Double(card.value) else { continue }
                for (prefix, setter) in [("AP_", 2), ("BP_", 3), ("A_", 0), ("B_", 1)] where k.hasPrefix(prefix) {
                    let rest = String(k.dropFirst(prefix.count))
                    if rest == "ORDER" || rest.isEmpty || rest.contains("ORDER") { break }
                    switch setter { case 0: sipA[rest] = v; case 1: sipB[rest] = v; case 2: sipAP[rest] = v; default: sipBP[rest] = v }
                    break
                }
            }
        }
    }

    /// Write keywords into a header (removing any older solution).
    public func write(into h: inout FITSHeader) {
        h.cards.removeAll { c in
            ["CTYPE1", "CTYPE2", "CRVAL1", "CRVAL2", "CRPIX1", "CRPIX2", "CD1_1", "CD1_2", "CD2_1", "CD2_2", "CDELT1", "CDELT2", "CROTA2",
             "A_ORDER", "B_ORDER", "AP_ORDER", "BP_ORDER", "EQUINOX", "RADESYS"].contains(c.key)
                || c.key.hasPrefix("A_") || c.key.hasPrefix("B_") || c.key.hasPrefix("AP_") || c.key.hasPrefix("BP_")
        }
        let sip = sipOrder > 0
        h.setString("CTYPE1", sip ? "RA---TAN-SIP" : "RA---TAN")
        h.setString("CTYPE2", sip ? "DEC--TAN-SIP" : "DEC--TAN")
        h.set("EQUINOX", 2000.0); h.setString("RADESYS", "ICRS")
        h.set("CRVAL1", crval.ra); h.set("CRVAL2", crval.dec)
        h.set("CRPIX1", crpix1); h.set("CRPIX2", crpix2)
        h.set("CD1_1", cd[0]); h.set("CD1_2", cd[1]); h.set("CD2_1", cd[2]); h.set("CD2_2", cd[3])
        if sip {
            h.set("A_ORDER", sipOrder); h.set("B_ORDER", sipOrder)
            for (k, v) in sipA.sorted(by: { $0.key < $1.key }) { h.set("A_" + k, v) }
            for (k, v) in sipB.sorted(by: { $0.key < $1.key }) { h.set("B_" + k, v) }
            if !sipAP.isEmpty {
                h.set("AP_ORDER", sipOrder); h.set("BP_ORDER", sipOrder)
                for (k, v) in sipAP.sorted(by: { $0.key < $1.key }) { h.set("AP_" + k, v) }
                for (k, v) in sipBP.sorted(by: { $0.key < $1.key }) { h.set("BP_" + k, v) }
            }
        }
    }

    static func poly(_ c: [String: Double], _ u: Double, _ v: Double) -> Double {
        var s = 0.0
        for (k, coeff) in c {
            let parts = k.split(separator: "_")
            guard parts.count == 2, let p = Int(parts[0]), let q = Int(parts[1]) else { continue }
            s += coeff * pow(u, Double(p)) * pow(v, Double(q))
        }
        return s
    }

    /// Pixel scale in arcseconds per pixel.
    public var pixelScale: Double { sqrt(abs(cd[0] * cd[3] - cd[1] * cd[2])) * 3600 }
    /// Position angle of north (degrees east of "up" in pixel coordinates).
    public var rotation: Double { deg(atan2(cd[1], cd[3])) }
    public var isFlipped: Bool { cd[0] * cd[3] - cd[1] * cd[2] > 0 }

    public func pixelToSky(_ x: Double, _ y: Double) -> SkyCoord {
        var u = x + 1 - crpix1, v = y + 1 - crpix2
        if sipOrder > 0 { let du = WCS.poly(sipA, u, v), dv = WCS.poly(sipB, u, v); u += du; v += dv }
        let xi = rad(cd[0] * u + cd[1] * v), eta = rad(cd[2] * u + cd[3] * v)
        let d0 = rad(crval.dec)
        let den = cos(d0) - eta * sin(d0)
        var ra = crval.ra + deg(atan2(xi, den))
        let dec = deg(atan2(eta * cos(d0) + sin(d0), sqrt(xi * xi + den * den)))
        ra = ra.truncatingRemainder(dividingBy: 360); if ra < 0 { ra += 360 }
        return SkyCoord(ra: ra, dec: dec)
    }

    /// Returns nil for points on the far hemisphere.
    public func skyToPixel(_ s: SkyCoord) -> (Double, Double)? {
        guard let (xi, eta) = WCS.project(s, center: crval) else { return nil }
        let det = cd[0] * cd[3] - cd[1] * cd[2]
        let up = (cd[3] * xi - cd[1] * eta) / det, vp = (-cd[2] * xi + cd[0] * eta) / det
        var u = up, v = vp
        if sipOrder > 0 {
            if !sipAP.isEmpty {
                u = up + WCS.poly(sipAP, up, vp); v = vp + WCS.poly(sipBP, up, vp)
            } else {
                for _ in 0..<6 {  // Newton-ish fixed-point inversion of the forward SIP
                    u = up - WCS.poly(sipA, u, v); v = vp - WCS.poly(sipB, u, v)
                }
            }
        }
        return (u + crpix1 - 1, v + crpix2 - 1)
    }

    /// Gnomonic projection, returns standard coordinates in degrees.
    public static func project(_ s: SkyCoord, center c: SkyCoord) -> (Double, Double)? {
        let d = rad(s.dec), d0 = rad(c.dec), da = rad(s.ra - c.ra)
        let cosc = sin(d0) * sin(d) + cos(d0) * cos(d) * cos(da)
        if cosc <= 0.05 { return nil }
        let xi = cos(d) * sin(da) / cosc
        let eta = (cos(d0) * sin(d) - sin(d0) * cos(d) * cos(da)) / cosc
        return (deg(xi), deg(eta))
    }

    public static func deproject(_ xi: Double, _ eta: Double, center c: SkyCoord) -> SkyCoord {
        let x = rad(xi), y = rad(eta), d0 = rad(c.dec)
        let den = cos(d0) - y * sin(d0)
        var ra = c.ra + deg(atan2(x, den))
        let dec = deg(atan2(y * cos(d0) + sin(d0), sqrt(x * x + den * den)))
        ra = ra.truncatingRemainder(dividingBy: 360); if ra < 0 { ra += 360 }
        return SkyCoord(ra: ra, dec: dec)
    }

    /// Image corners on the sky (for footprints).
    public func footprint(width: Int, height: Int) -> [SkyCoord] {
        [(0.0, 0.0), (Double(width), 0), (Double(width), Double(height)), (0, Double(height))].map { pixelToSky($0.0, $0.1) }
    }

    /// Re-express this WCS for an image that was cropped by `rect` and/or scaled by `scale` (new = old * scale).
    public func transformed(cropX: Double = 0, cropY: Double = 0, scale: Double = 1) -> WCS {
        var w = self
        w.crpix1 = (crpix1 - 0.5 - cropX) * scale + 0.5
        w.crpix2 = (crpix2 - 0.5 - cropY) * scale + 0.5
        w.cd = cd.map { $0 / scale }
        if scale != 1 { w.sipOrder = 0; w.sipA = [:]; w.sipB = [:]; w.sipAP = [:]; w.sipBP = [:] }
        return w
    }
}

extension WCS {
    enum CodingKeys: String, CodingKey { case crval, crpix1, crpix2, cd, sipA, sipB, sipAP, sipBP, sipOrder }
    public static func == (a: WCS, b: WCS) -> Bool { a.crval == b.crval && a.crpix1 == b.crpix1 && a.crpix2 == b.crpix2 && a.cd == b.cd }
    public func hash(into h: inout Hasher) { h.combine(crval); h.combine(crpix1); h.combine(crpix2); h.combine(cd) }
}
