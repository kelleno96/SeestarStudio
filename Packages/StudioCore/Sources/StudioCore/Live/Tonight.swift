import Foundation

/// Everything worth pointing a Seestar at tonight, and exactly when each one is in clear sky from *this*
/// spot: the catalogue scored for looks (`AutoPlanner.quality`), run through the horizon map at every step
/// of the night. Plan mode browses it ("what's good tonight", "what's clear at 1 am") and the auto planner
/// chooses from it.
public struct Tonight: Sendable {
    public var site: Site
    public var grid: NightPlanner.Grid
    public var minClear: Double
    public var minAltitude: Double
    /// Best first (quality × √clear time).
    public var objects: [TonightObject]

    public var start: Date { grid.start }
    public var end: Date { grid.end }

    /// The grid step a moment falls in, or nil outside the night.
    public func step(at d: Date) -> Int? {
        let i = Int(floor(d.timeIntervalSince(grid.start) / grid.step))
        return i >= 0 && i < grid.n ? i : nil
    }
    public func date(ofStep i: Int) -> Date { grid.start.addingTimeInterval(Double(i) * grid.step) }

    public func object(named n: String) -> TonightObject? { objects.first { $0.name == n } }

    /// Objects in clear sky at a moment, best first.
    public func clear(at d: Date) -> [TonightObject] {
        guard let i = step(at: d) else { return [] }
        return objects.filter { $0.clear[i] >= Float(minClear) }
            .sorted { $0.quality * $0.remainingWeight(from: i, step: grid.step) > $1.quality * $1.remainingWeight(from: i, step: grid.step) }
    }

    /// Score the catalogue against tonight's sky. Objects never above `minAltitude` from here are left out;
    /// ones that rise but stay behind trees are kept (with no clear time) so a search still finds them.
    public static func compute(site: Site, horizon: HorizonMap?, now: Date = Date(), options: NightPlanner.Options = .init(),
                               catalog: [DeepSkyObject] = Catalogs.shared.deepSky, minQuality: Double = 0.2) -> Tonight {
        var o = options
        o.minAltitude = max(o.minAltitude, 25)          // pretty pictures need some altitude
        let g = NightPlanner.grid(site: site, now: now, options: o)
        let lit = g.moon.map(\.lit).max() ?? 0
        var out = [TonightObject]()
        for obj in catalog where obj.de > site.latitude - 90 + o.minAltitude {
            let sep = g.moon.map { $0.coord.separation(obj.coord) }.min() ?? 180
            let (q, why) = AutoPlanner.quality(obj, moonLit: lit, moonSeparation: sep)
            guard q >= minQuality else { continue }
            let v = NightPlanner.visibility(obj.coord, site: site, horizon: horizon, grid: g, options: o)
            guard (v.alt.max() ?? -90) >= o.minAltitude else { continue }
            out.append(TonightObject(obj, quality: q, why: why, clear: v.clear, alt: v.alt, step: o.step, minClear: o.minClear))
        }
        // Strongest first; one entry per field (M42 vs M43, NGC 7000 vs IC 5070 …), naming the rest.
        out.sort { $0.quality > $1.quality }
        var dedup = [TonightObject]()
        for c in out {
            if let k = dedup.firstIndex(where: { $0.coord.separation(c.coord) < 0.6 }) {
                if dedup[k].alsoInField.count < 3 { dedup[k].alsoInField.append(c.common ?? c.name) }
            } else { dedup.append(c) }
        }
        dedup.sort { $0.score > $1.score }
        return Tonight(site: site, grid: g, minClear: o.minClear, minAltitude: o.minAltitude, objects: dedup)
    }
}

public struct TonightObject: Sendable, Identifiable {
    public enum Group: String, CaseIterable, Sendable, Identifiable {
        case nebula, galaxy, cluster, planetary
        public var id: String { rawValue }
        public var label: String {
            switch self { case .nebula: "Nebulae"; case .galaxy: "Galaxies"; case .cluster: "Clusters"; case .planetary: "Planetaries" }
        }
    }

    public var object: DeepSkyObject
    public var name: String               // "M31", "NGC 7000"
    public var common: String?            // "Andromeda Galaxy"
    public var kind: String               // "Galaxy"
    public var group: Group
    public var size: Double?              // arcminutes (major axis)
    public var quality: Double
    public var why: String
    public var filter: String             // "LP" or "IR"
    /// Per grid step: 0…1 how clear its field is (0 below the altitude floor), and its altitude.
    public var clear: [Float]
    public var alt: [Float]
    public var clearMinutes: Double
    /// Other catalogue objects in the same field.
    public var alsoInField: [String] = []
    public var id: String { name }
    public var coord: SkyCoord { object.coord }
    public var title: String { common.map { "\(name) — \($0)" } ?? name }
    /// quality × √(clear minutes, capped at 4 h): looks good *and* has the time tonight.
    public var score: Double { quality * min(clearMinutes, 240).squareRoot() }
    public var peakAltitude: Double { Double(alt.max() ?? 0) }

    init(_ o: DeepSkyObject, quality: Double, why: String, clear: [Double], alt: [Double], step: TimeInterval, minClear: Double) {
        object = o
        let info = AutoPlanner.describe(o)
        name = info.name; common = info.common; size = info.size; kind = o.typeName
        group = switch AutoPlanner.typeFix[o.n] ?? o.t {
        case "G", "GPair", "GTrpl", "GGroup": .galaxy
        case "OCl", "GCl", "*Ass": .cluster
        case "PN": .planetary
        default: .nebula
        }
        self.quality = quality; self.why = why
        filter = AutoPlanner.preferredFilter(for: o)
        self.clear = clear.map(Float.init); self.alt = alt.map(Float.init)
        clearMinutes = Double(clear.filter { $0 >= minClear }.count) * step / 60
    }

    public func isClear(_ i: Int, minClear: Double) -> Bool { i >= 0 && i < clear.count && clear[i] >= Float(minClear) }

    /// Steps it stays clear from step `i`.
    public func clearRun(from i: Int, minClear: Double = 0.85) -> Int {
        var k = i; while k < clear.count, clear[k] >= Float(minClear) { k += 1 }; return k - i
    }

    /// Contiguous clear stretches as step ranges.
    public func windows(minClear: Double = 0.85) -> [Range<Int>] {
        var out = [Range<Int>](), open: Int? = nil
        for (i, x) in clear.enumerated() {
            if x >= Float(minClear) { if open == nil { open = i } } else if let o = open { out.append(o..<i); open = nil }
        }
        if let o = open { out.append(o..<clear.count) }
        return out
    }

    /// √ of the clear minutes left from step `i` (capped 4 h) — how worthwhile starting it now is.
    func remainingWeight(from i: Int, step: TimeInterval) -> Double {
        min(Double(clearRun(from: i)) * step / 60, 240).squareRoot()
    }
}
