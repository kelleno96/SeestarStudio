import Foundation

/// What the telescope can actually see from its spot in the yard: an alt/az grid where each cell holds the
/// fraction of clear sky (1 = open sky, 0 = tree / roof / pole, nil = never surveyed).
///
/// Built from a wide-camera sweep (`HorizonSurvey`) and touched up by hand. Plan mode asks it whether a
/// target's path crosses an obstruction.
public struct HorizonMap: Codable, Sendable, Equatable {
    public static let unknown: UInt8 = 255

    public var resolution: Double            // degrees per cell
    public var nAlt: Int                     // rows cover altitude 0 ..< 90
    public var nAz: Int                      // columns cover azimuth 0 ..< 360
    /// Clear fraction quantised to 0…254 (255 = unknown), row-major by altitude.
    public var cells: [UInt8]
    public var created: Date
    public var site: Site?
    /// Cells the user painted by hand; they win over survey data when the map is rebuilt.
    public var manual: [Int: UInt8] = [:]

    public init(resolution: Double = 0.5, site: Site? = nil) {
        self.resolution = resolution
        nAlt = Int((90 / resolution).rounded()); nAz = Int((360 / resolution).rounded())
        cells = [UInt8](repeating: Self.unknown, count: nAlt * nAz)
        created = Date(); self.site = site
    }

    @inline(__always) func index(alt: Double, az: Double) -> Int? {
        guard alt >= 0, alt < 90 else { return nil }
        let ia = min(nAlt - 1, Int(alt / resolution))
        let iz = Int(Astro.norm360(az) / resolution) % nAz
        return ia * nAz + iz
    }

    /// Clear fraction 0…1 at a direction, or nil when unknown / below the horizon.
    public func clear(alt: Double, az: Double) -> Double? {
        guard let i = index(alt: alt, az: az) else { return nil }
        let v = cells[i]
        return v == Self.unknown ? nil : Double(v) / 254
    }

    public mutating func set(alt: Double, az: Double, clear: Double, manual isManual: Bool = false) {
        guard let i = index(alt: alt, az: az) else { return }
        let q = UInt8(max(0, min(254, (clear * 254).rounded())))
        cells[i] = q
        if isManual { manual[i] = q }
    }

    /// Hand edit: paint a disc `radius` degrees across as clear or blocked. Painted cells survive re-mapping.
    public mutating func paint(alt: Double, az: Double, radius: Double, clear: Bool) {
        for da in stride(from: -radius, through: radius, by: resolution) {
            let a = alt + da
            guard a >= 0, a < 90 else { continue }
            let c = max(0.05, cos(a * .pi / 180)), span = radius / c
            for dz in stride(from: -span, through: span, by: resolution) where da * da + pow(dz * c, 2) <= radius * radius {
                set(alt: a, az: az + dz, clear: clear ? 1 : 0, manual: true)
            }
        }
    }

    public var coverage: Double { Double(cells.lazy.filter { $0 != Self.unknown }.count) / Double(cells.count) }

    /// Is a field of view of `radius` degrees around this direction clear? Samples a small disc and requires
    /// `minClear` of it to be open sky. Unknown cells count as clear above `assumeClearAbove`
    /// (a survey never covers the zenith perfectly) and as blocked below it.
    public func isClear(_ h: AltAz, radius: Double = 0.8, minClear: Double = 0.85, assumeClearAbove: Double = 60) -> Bool {
        visibility(h, radius: radius, assumeClearAbove: assumeClearAbove) >= minClear
    }

    public func visibility(_ h: AltAz, radius: Double = 0.8, assumeClearAbove: Double = 60) -> Double {
        if h.alt <= 0 { return 0 }
        var sum = 0.0, n = 0.0
        let steps = max(1, Int((radius / resolution).rounded()))
        for i in -steps...steps {
            for j in -steps...steps {
                let da = Double(i) * resolution, dz = Double(j) * resolution
                guard da * da + dz * dz <= radius * radius + 1e-9 else { continue }
                let alt = h.alt + da
                let az = h.az + dz / max(0.05, cos(alt * .pi / 180))
                let v = alt >= 90 ? 1 : (clear(alt: alt, az: az) ?? (alt > assumeClearAbove ? 1 : 0))
                sum += v; n += 1
            }
        }
        return n > 0 ? sum / n : 0
    }

    /// For each whole degree of azimuth: the altitude above which the sky stays clear (the classic
    /// "horizon file" that NINA and friends use). Gaps between trees below that line are ignored here, but
    /// the full grid still knows about them.
    public func horizonProfile(minClear: Double = 0.5) -> [Double] {
        (0..<360).map { az in
            var top = 0.0
            for ia in stride(from: nAlt - 1, through: 0, by: -1) {
                let alt = (Double(ia) + 0.5) * resolution
                if let c = clear(alt: alt, az: Double(az) + 0.5), c < minClear { top = alt + resolution / 2; break }
            }
            return top
        }
    }

    // MARK: Persistence

    public static func load(_ url: URL) -> HorizonMap? {
        guard let d = try? Data(contentsOf: url) else { return nil }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return try? dec.decode(HorizonMap.self, from: d)
    }

    public func save(_ url: URL) throws {
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        try enc.encode(self).write(to: url, options: .atomic)
    }
}
