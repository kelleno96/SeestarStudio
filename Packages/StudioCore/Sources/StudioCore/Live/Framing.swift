import Foundation

/// How a target is framed: where the picture is centred, which way it's turned on the sky and how big it
/// is — up to 2× the telephoto field each way, shot as a mosaic of panels.
///
/// Angles are position angles: degrees from celestial north through east, the way a north-up sky atlas
/// measures them. Offsets are arcminutes on the sky (east, north) from the object's catalogue position.
public struct Framing: Codable, Sendable, Hashable {
    public var offsetEast: Double = 0
    public var offsetNorth: Double = 0
    /// Position angle of the picture's long side.
    public var angle: Double = 0
    /// Size in panels: 1…2 across the short side, 1…2 along the long side (2 = two overlapping frames).
    public var width: Double = 1
    public var height: Double = 1

    public init(offsetEast: Double = 0, offsetNorth: Double = 0, angle: Double = 0, width: Double = 1, height: Double = 1) {
        self.offsetEast = offsetEast; self.offsetNorth = offsetNorth; self.angle = angle; self.width = width; self.height = height
    }

    /// The telephoto field, short and long side in arcminutes: as measured by the last plate solve
    /// (see `CameraField`), 44′ × 77′ for a Seestar S50 until then.
    public static var fieldShort: Double { CameraField.current.short }
    public static var fieldLong: Double { CameraField.current.long }
    /// Panels overlap by this much of a frame so the mosaic can be matched and blended.
    public static let overlap = 0.12

    /// Picture size in arcminutes (short side, long side): panels overlap, so 2 panels are 1.88 fields.
    public var size: (w: Double, h: Double) {
        (Self.fieldShort * (1 + (width - 1) * (1 - Self.overlap)), Self.fieldLong * (1 + (height - 1) * (1 - Self.overlap)))
    }

    /// Where the picture is centred.
    public func center(_ object: SkyCoord) -> SkyCoord { Self.offset(object, east: offsetEast / 60, north: offsetNorth / 60) }

    /// Half the diagonal plus the shift from the object, in degrees: how much sky the framing touches.
    public var extentRadius: Double {
        let (w, h) = size
        return (hypot(w, h) / 2 + hypot(offsetEast, offsetNorth)) / 60
    }

    /// One frame's position angle — where the long side of the sensor points on the sky — for a scope on
    /// an equatorial wedge (fixed: along declination) or on alt-az (towards the zenith, so it turns with the
    /// parallactic angle through the night).
    public static func frameAngle(_ c: SkyCoord, site: Site, date: Date, equatorial: Bool) -> Double {
        if equatorial { return 0 }
        return Astro.parallacticAngle(Astro.altAz(c, site: site, date: date), latitude: site.latitude)
    }

    /// Panel centres for the picture: a grid of frames laid out along the picture's own turn. Each frame is
    /// still taken the way the camera lies (`frameAngle`), so a picture turned against the camera loses its
    /// corners — `misalignment` says by how much.
    public func panels(_ object: SkyCoord, frameAngle: Double = 0) -> [SkyCoord] {
        layout(frameAngle: frameAngle).map { Self.offset(object, east: $0.east / 60, north: $0.north / 60) }
    }

    /// Panel centres as (east, north) arcminutes from the object, top row first, left to right.
    public func layout(frameAngle _: Double = 0) -> [(east: Double, north: Double)] {
        let S = Self.fieldShort, L = Self.fieldLong
        let (w, h) = size
        func axis(_ span: Double, _ frame: Double) -> [Double] {
            if span <= frame * 1.02 { return [0] }
            let n = Int(((span - frame) / (frame * (1 - Self.overlap)) - 1e-6).rounded(.up)) + 1
            let step = (span - frame) / Double(n - 1)
            return (0..<n).map { -(span - frame) / 2 + Double($0) * step }
        }
        let a = angle * .pi / 180
        let up = (e: sin(a), n: cos(a)), right = (e: cos(a), n: -sin(a))
        var out = [(east: Double, north: Double)]()
        for v in axis(h, L).reversed() { for u in axis(w, S) {
            out.append((offsetEast + u * right.e + v * up.e, offsetNorth + u * right.n + v * up.n))
        } }
        return out
    }

    /// Degrees (0…90) between the picture's turn and the camera's: 0 means the panels tile it exactly.
    public func misalignment(frameAngle: Double) -> Double {
        let d = abs((angle - frameAngle).truncatingRemainder(dividingBy: 180))
        let m = min(d, 180 - d)
        return min(m, 180 - m)
    }

    /// The sky position `east` / `north` degrees away on the tangent plane at `c`.
    public static func offset(_ c: SkyCoord, east: Double, north: Double) -> SkyCoord {
        let x = east * .pi / 180, y = north * .pi / 180, d0 = c.dec * .pi / 180
        let dec = asin((sin(d0) + y * cos(d0)) / sqrt(1 + x * x + y * y))
        let ra = c.ra + atan2(x, cos(d0) - y * sin(d0)) * 180 / .pi
        return SkyCoord(ra: Astro.norm360(ra), dec: dec * 180 / .pi)
    }

    /// (east, north) degrees of `p` on the tangent plane at `c`.
    public static func tangent(_ p: SkyCoord, about c: SkyCoord) -> (east: Double, north: Double) {
        let d0 = c.dec * .pi / 180, d = p.dec * .pi / 180, da = (p.ra - c.ra) * .pi / 180
        let cosc = sin(d0) * sin(d) + cos(d0) * cos(d) * cos(da)
        let x = cos(d) * sin(da) / cosc
        let y = (cos(d0) * sin(d) - sin(d0) * cos(d) * cos(da)) / cosc
        return (x * 180 / .pi, y * 180 / .pi)
    }
}

public extension PlanTarget {
    /// Where to point: the framing's centre, or the object itself.
    var aim: SkyCoord { framing?.center(coord) ?? coord }
    /// Sky that has to be clear while imaging it, in degrees.
    var fieldRadius: Double { max(CameraField.current.radius, framing?.extentRadius ?? 0) }
    var isMosaic: Bool { (framing?.width ?? 1) > 1.01 || (framing?.height ?? 1) > 1.01 }
}

/// The telephoto camera's field of view. Seestar models differ (the S50's 1920 × 1080 sensor sees about
/// 44′ × 77′; the 3840 × 2160 sensors see nearly twice that each way), so rather than assume one, the field
/// is measured: every plate solve of a telephoto frame (`Centering.solve`) records it, and it's remembered
/// between launches.
public struct CameraField: Codable, Sendable, Equatable {
    public var short: Double      // arcminutes
    public var long: Double
    public init(short: Double, long: Double) { self.short = min(short, long); self.long = max(short, long) }

    public static let s50 = CameraField(short: 44, long: 77)
    /// Half the diagonal, in degrees: sky that has to be clear around the centre for one frame.
    public var radius: Double { (short * short + long * long).squareRoot() / 2 / 60 }

    /// From a solved frame: its pixel size times the measured scale.
    public init(width: Int, height: Int, arcsecPerPixel: Double) {
        self.init(short: Double(min(width, height)) * arcsecPerPixel / 60, long: Double(max(width, height)) * arcsecPerPixel / 60)
    }

    private static let key = "cameraFieldArcmin"
    private static let lock = NSLock()
    nonisolated(unsafe) private static var cached: CameraField?

    public static var current: CameraField {
        lock.lock(); defer { lock.unlock() }
        if let c = cached { return c }
        let c = UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(CameraField.self, from: $0) } ?? .s50
        cached = c
        return c
    }

    /// Remember a measured field. Ignores implausible values and changes under 2% (solve noise).
    @discardableResult
    public static func record(_ f: CameraField) -> Bool {
        guard f.short > 15, f.long < 400, f.long / f.short > 1.3, f.long / f.short < 2.2 else { return false }
        let old = current
        guard abs(f.long - old.long) / old.long > 0.02 || abs(f.short - old.short) / old.short > 0.02 else { return false }
        lock.lock(); cached = f; lock.unlock()
        UserDefaults.standard.set(try? JSONEncoder().encode(f), forKey: key)
        return true
    }

    /// For tests: forget the measured field (or set one) without touching saved settings.
    public static func override(_ f: CameraField?) { lock.lock(); cached = f ?? .s50; lock.unlock() }
}
