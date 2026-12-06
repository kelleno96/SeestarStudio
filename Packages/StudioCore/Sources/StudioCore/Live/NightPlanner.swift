import Foundation

public struct PlanTarget: Codable, Sendable, Hashable, Identifiable {
    public var name: String
    public var coord: SkyCoord
    public var wantedMinutes: Double            // how much integration you'd like tonight
    public var id: String { name }
    public init(name: String, coord: SkyCoord, wantedMinutes: Double = 120) {
        self.name = name; self.coord = coord; self.wantedMinutes = wantedMinutes
    }
}

public struct PlanBlock: Codable, Sendable, Hashable, Identifiable {
    public var target: String
    public var start: Date
    public var end: Date
    public var id: String { "\(target)@\(start.timeIntervalSince1970)" }
    public var minutes: Double { end.timeIntervalSince(start) / 60 }
}

public struct NightPlan: Sendable {
    public var site: Site
    public var start: Date                       // when imaging can begin (dusk, or now if later)
    public var end: Date                         // astronomical dawn: close the arm
    public var step: TimeInterval
    /// Per target, per time step: 0…1 how clear its field is (0 below the horizon or behind something).
    public var visibility: [String: [Double]]
    public var blocks: [PlanBlock]
    public var times: [Date] { stride(from: 0, to: Int(end.timeIntervalSince(start) / step) + 1, by: 1).map { start.addingTimeInterval(Double($0) * step) } }

    /// Contiguous clear stretches for a target.
    public func windows(_ name: String, minClear: Double = 0.85) -> [(Date, Date)] {
        guard let v = visibility[name] else { return [] }
        var out = [(Date, Date)](), open: Int? = nil
        for (i, x) in v.enumerated() {
            if x >= minClear { if open == nil { open = i } }
            else if let o = open { out.append((start.addingTimeInterval(Double(o) * step), start.addingTimeInterval(Double(i) * step))); open = nil }
        }
        if let o = open { out.append((start.addingTimeInterval(Double(o) * step), start.addingTimeInterval(Double(v.count) * step))) }
        return out
    }
}

/// Builds a night's schedule that only images targets while they're in clear sky from *this* spot.
public enum NightPlanner {
    public struct Options: Sendable {
        public var step: TimeInterval = 300                 // 5-minute resolution
        public var fieldRadius: Double = 0.8                // telephoto field ≈ 0.7° × 1.3°
        public var minClear: Double = 0.85
        public var minAltitude: Double = 15                 // below this, even clear sky is murky
        public var minBlockMinutes: Double = 20             // not worth a slew + refocus for less
        public var duskSunAltitude: Double = -12            // nautical dusk / dawn
        public var endAt: Date? = nil                       // finish early (e.g. a short test run)
        public init() {}
    }

    public static func nightBounds(site: Site, now: Date, sunAltitude: Double) -> (Date, Date) {
        let sunNow = Astro.sunAltitude(site: site, date: now)
        let start = sunNow <= sunAltitude ? now
            : (Astro.nextSunCrossing(altitude: sunAltitude, rising: false, site: site, from: now) ?? now)
        let end = Astro.nextSunCrossing(altitude: sunAltitude, rising: true, site: site, from: start) ?? start.addingTimeInterval(10 * 3600)
        return (start, end)
    }

    public static func plan(targets: [PlanTarget], site: Site, horizon: HorizonMap?, now: Date = Date(),
                            options o: Options = Options()) -> NightPlan {
        var (start, end) = nightBounds(site: site, now: now, sunAltitude: o.duskSunAltitude)
        if let e = o.endAt { end = max(start, min(end, e)) }
        let n = max(1, Int(end.timeIntervalSince(start) / o.step))
        var vis = [String: [Double]]()
        var alts = [String: [Double]]()
        for t in targets {
            var v = [Double](), a = [Double]()
            for i in 0..<n {
                let h = Astro.altAz(t.coord, site: site, date: start.addingTimeInterval((Double(i) + 0.5) * o.step))
                a.append(h.alt)
                if h.alt < o.minAltitude { v.append(0); continue }
                v.append(horizon?.visibility(h, radius: o.fieldRadius) ?? 1)
            }
            vis[t.name] = v; alts[t.name] = a
        }

        // Greedy: at each step keep the current target while it stays clear and still wants time; otherwise
        // pick the clear target whose window closes soonest (use it before you lose it), then the higher one.
        var got = [String: Double]()
        var blocks = [PlanBlock]()
        var current: String? = nil, blockStart = 0
        let minSteps = Int((o.minBlockMinutes * 60 / o.step).rounded(.up))
        func clearRun(_ name: String, from i: Int) -> Int {
            var k = i; while k < n, vis[name]![k] >= o.minClear { k += 1 }; return k - i
        }
        func close(at i: Int) {
            if let c = current, i > blockStart {
                blocks.append(PlanBlock(target: c, start: start.addingTimeInterval(Double(blockStart) * o.step),
                                        end: start.addingTimeInterval(Double(i) * o.step)))
            }
            current = nil
        }
        for i in 0..<n {
            if let c = current {
                let stillClear = vis[c]![i] >= o.minClear
                let wantsMore = (got[c] ?? 0) < targets.first { $0.name == c }!.wantedMinutes
                if stillClear && wantsMore { got[c, default: 0] += o.step / 60; continue }
                close(at: i)
            }
            let candidates = targets.filter { t in
                (got[t.name] ?? 0) < t.wantedMinutes && clearRun(t.name, from: i) >= minSteps
            }
            guard let pick = candidates.min(by: { a, b in
                let ra = clearRun(a.name, from: i), rb = clearRun(b.name, from: i)
                if ra != rb { return ra < rb }
                return alts[a.name]![i] > alts[b.name]![i]
            }) else { continue }
            current = pick.name; blockStart = i
            got[pick.name, default: 0] += o.step / 60
        }
        close(at: n)
        return NightPlan(site: site, start: start, end: end, step: o.step, visibility: vis, blocks: blocks)
    }
}
