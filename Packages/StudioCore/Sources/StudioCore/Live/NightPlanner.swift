import Foundation

public struct PlanTarget: Codable, Sendable, Hashable, Identifiable {
    public var name: String
    public var coord: SkyCoord
    public var wantedMinutes: Double            // how much integration you'd like tonight
    /// Filter that suits it: "LP" (dual-band, for emission and planetary nebulae) or "IR" (IR-cut, broadband).
    public var filter: String?
    /// Custom framing (centre, turn, mosaic size); nil = one frame centred on the object.
    public var framing: Framing?
    /// Times you've set for it. When there are any, it's imaged at exactly these times (and `wantedMinutes`
    /// is ignored); the rest of the night is scheduled around them. nil or empty = the planner chooses.
    public var slots: [TimeSlot]?
    /// Sub lengths for stretches of the night: 10 s to start with, 60 s once it's high, for instance. Each entry
    /// is an interval (the same minutes-after-noon as a `TimeSlot`, so it lines up with the target's times and
    /// carries across a night boundary) and the sub length to use inside it. nil or empty = the run's sub length
    /// everywhere, which is how every plan behaved before this existed.
    public var exposureSegments: [ExposureSegment]?
    /// Split between the filters: shoot through LP for this many minutes of its imaging time tonight, then
    /// switch to IR-cut for the rest. nil = one filter all night (`filter`).
    public var lpMinutes: Double?
    public var id: String { name }
    public var hasSetTimes: Bool { !(slots ?? []).isEmpty }
    public var hasExposureSegments: Bool { !(exposureSegments ?? []).isEmpty }
    public var splitsFilters: Bool { (lpMinutes ?? 0) > 0 }
    public init(name: String, coord: SkyCoord, wantedMinutes: Double = 120, filter: String? = nil, framing: Framing? = nil,
                slots: [TimeSlot]? = nil, exposureSegments: [ExposureSegment]? = nil, lpMinutes: Double? = nil) {
        self.name = name; self.coord = coord; self.wantedMinutes = wantedMinutes; self.filter = filter; self.framing = framing
        self.slots = slots
        self.exposureSegments = exposureSegments
        self.lpMinutes = lpMinutes
    }

    /// The filter it wants once it has had `minutesShotLP` minutes through LP tonight: LP until its LP
    /// length is used up, then IR-cut; without a split, its own filter (nil = no preference).
    public func filter(minutesShotLP: Double) -> String? {
        guard let lp = lpMinutes, lp > 0 else { return filter }
        return minutesShotLP < lp ? "LP" : "IR"
    }

    /// The sub length this target wants at a moment of the night — the one covering it — or nil to use the
    /// run's own sub length. A stretch covers `from` up to (not including) `to`, so two stretches that meet
    /// hand over cleanly; where they overlap, the one that starts earliest wins.
    public func exposureSeconds(at minutes: Double) -> Double? { SubLength.pick(exposureSegments, at: minutes) }
}

/// A time of night, kept as minutes after noon on the night's first day so a plan carries over from one
/// night to the next: 22:30 is 630, 01:15 (after midnight) is 795.
public struct TimeSlot: Codable, Sendable, Hashable {
    public var from: Double
    public var to: Double
    public init(from: Double, to: Double) { self.from = from; self.to = to }

    public var minutes: Double { to - from }

    /// Noon on the day a night starts (a night starting after midnight still belongs to the evening before).
    public static func noon(of nightStart: Date, calendar: Calendar = .current) -> Date {
        let day = calendar.startOfDay(for: nightStart.addingTimeInterval(-12 * 3600))
        return calendar.date(byAdding: .hour, value: 12, to: day) ?? day.addingTimeInterval(12 * 3600)
    }
    public init(from a: Date, to b: Date, noon: Date) {
        from = a.timeIntervalSince(noon) / 60; to = b.timeIntervalSince(noon) / 60
    }
    public func dates(noon: Date) -> (start: Date, end: Date) {
        (noon.addingTimeInterval(from * 60), noon.addingTimeInterval(to * 60))
    }
    public func overlaps(_ o: TimeSlot) -> Bool { from < o.to && o.from < to }

    /// Slots sorted, with overlapping or touching ones joined.
    public static func merged(_ slots: [TimeSlot]) -> [TimeSlot] {
        var out = [TimeSlot]()
        for s in slots.sorted(by: { $0.from < $1.from }) where s.to > s.from {
            if let last = out.last, s.from <= last.to { out[out.count - 1].to = max(last.to, s.to) } else { out.append(s) }
        }
        return out
    }
    /// `slots` with `cut` taken out (a slot may split in two).
    public static func subtract(_ slots: [TimeSlot], _ cut: TimeSlot) -> [TimeSlot] {
        slots.flatMap { s -> [TimeSlot] in
            guard s.overlaps(cut) else { return [s] }
            var parts = [TimeSlot]()
            if s.from < cut.from { parts.append(TimeSlot(from: s.from, to: cut.from)) }
            if cut.to < s.to { parts.append(TimeSlot(from: cut.to, to: s.to)) }
            return parts
        }
    }
}

/// One stretch of the night with its own sub length, on the same minutes-after-noon clock as `TimeSlot`.
public struct ExposureSegment: Codable, Sendable, Hashable {
    public var from: Double
    public var to: Double
    /// Sub length in seconds while this stretch lasts.
    public var seconds: Double
    public init(from: Double, to: Double, seconds: Double) {
        self.from = from; self.to = to; self.seconds = seconds
    }
    public init(slot: TimeSlot, seconds: Double) { self.init(from: slot.from, to: slot.to, seconds: seconds) }

    public var slot: TimeSlot { TimeSlot(from: from, to: to) }
    public var minutes: Double { to - from }
    /// Covers a moment from its start up to (not including) its end.
    public func covers(_ minutes: Double) -> Bool { from <= minutes && minutes < to }

    /// Usable stretches only (the ones that run forwards and ask for a positive sub length), in time order,
    /// with neighbours of the same length joined.
    public static func normalized(_ segments: [ExposureSegment]) -> [ExposureSegment] {
        var out = [ExposureSegment]()
        for s in segments.filter({ $0.to > $0.from && $0.seconds > 0 }).sorted(by: { $0.from < $1.from }) {
            if let last = out.last, s.from <= last.to, s.seconds == last.seconds { out[out.count - 1].to = max(last.to, s.to) } else { out.append(s) }
        }
        return out
    }
}

/// Which sub length to shoot at a moment: a target's own stretch if one covers it, else the run's setting.
public enum SubLength {
    /// The longest sub the app offers: 5 minutes.
    public static let maxSeconds: Double = 300
    /// Stops for a sub-length stepper, finer at the short end, up to `maxSeconds`.
    public static let ladder: [Double] = [1, 2, 3, 4, 5, 6, 8, 10, 12, 15, 20, 25, 30, 40, 45, 50, 60,
                                          75, 90, 120, 150, 180, 210, 240, 270, 300]
    /// The next stop above (or below) `seconds` on the ladder, kept within `range`; a value between two
    /// stops moves to the neighbouring stop, so a hand-typed 17 s steps to 20 or 15.
    public static func step(_ seconds: Double, up: Bool, in range: ClosedRange<Double> = 1...maxSeconds) -> Double {
        let stops = ladder.filter(range.contains)
        let next = up ? stops.first { $0 > seconds + 1e-9 } : stops.last { $0 < seconds - 1e-9 }
        return min(range.upperBound, max(range.lowerBound, next ?? seconds))
    }
    /// The sub length a target asks for at this minute of the night, or nil when no stretch covers it.
    public static func pick(_ segments: [ExposureSegment]?, at minutes: Double) -> Double? {
        for s in (segments ?? []).sorted(by: { $0.from < $1.from }) where s.seconds > 0 && s.covers(minutes) { return s.seconds }
        return nil
    }
    /// …and the run's sub length to fall back on when no stretch covers the moment.
    public static func pick(_ segments: [ExposureSegment]?, at minutes: Double, fallback: Double) -> Double {
        pick(segments, at: minutes) ?? fallback
    }
    /// The same, given a moment of the night and the noon the target's minutes are counted from.
    public static func pick(_ segments: [ExposureSegment]?, at date: Date, noon: Date, fallback: Double) -> Double {
        pick(segments, at: date.timeIntervalSince(noon) / 60, fallback: fallback)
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
    /// The clear-sky fraction a block must keep; mirrors the NightPlanner.Options.minClear the plan was made with.
    public var minClear: Double
    /// Per target, per time step: 0…1 how clear its field is (0 below the horizon or behind something).
    public var visibility: [String: [Double]]
    public var blocks: [PlanBlock]
    public var times: [Date] { stride(from: 0, to: Int(end.timeIntervalSince(start) / step) + 1, by: 1).map { start.addingTimeInterval(Double($0) * step) } }

    /// Contiguous clear stretches for a target.
    public func windows(_ name: String, minClear: Double? = nil) -> [(Date, Date)] {
        guard let v = visibility[name] else { return [] }
        let lim = minClear ?? self.minClear
        var out = [(Date, Date)](), open: Int? = nil
        for (i, x) in v.enumerated() {
            if x >= lim { if open == nil { open = i } }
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
        public var fieldRadius: Double = CameraField.current.radius   // half the telephoto field's diagonal
        public var minClear: Double = 0.85
        public var minAltitude: Double = 15                 // below this, even clear sky is murky
        public var minBlockMinutes: Double = 20             // not worth a slew + refocus for less
        public var settleMinutes: Double = 3                 // slew + plate-solve centring after switching targets
        /// Don't schedule a target while a reasonably lit Moon is close by (bright sky washes out faint targets).
        public var avoidMoon = false
        public var moonSeparation: Double = 30               // degrees from the Moon that counts as "near"
        public var moonIllumination: Double = 0.4            // …but only when the Moon is at least this lit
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

    /// The night's time grid: `n` steps of `o.step` from `start`.
    public struct Grid: Sendable {
        public var start: Date, end: Date, n: Int, step: TimeInterval
        /// Moon position & illumination at each step's midpoint.
        public var moon: [(coord: SkyCoord, lit: Double)]
        public func mid(_ i: Int) -> Date { start.addingTimeInterval((Double(i) + 0.5) * step) }
    }

    public static func grid(site: Site, now: Date, options o: Options) -> Grid {
        var (start, end) = nightBounds(site: site, now: now, sunAltitude: o.duskSunAltitude)
        if let e = o.endAt { end = max(start, min(end, e)) }
        let n = max(1, Int(end.timeIntervalSince(start) / o.step))
        let moon = (0..<n).map { i -> (coord: SkyCoord, lit: Double) in
            let d = start.addingTimeInterval((Double(i) + 0.5) * o.step)
            return (Astro.moon(d), Astro.moonIllumination(d))
        }
        return Grid(start: start, end: end, n: n, step: o.step, moon: moon)
    }

    /// Per step: how clear the target's field is (0 below `minAltitude`, behind something, or — with
    /// `avoidMoon` — next to a bright Moon), and its altitude.
    public static func visibility(_ c: SkyCoord, site: Site, horizon: HorizonMap?, grid g: Grid, options o: Options,
                                  radius: Double? = nil) -> (clear: [Double], alt: [Double]) {
        var v = [Double](), a = [Double]()
        v.reserveCapacity(g.n); a.reserveCapacity(g.n)
        for i in 0..<g.n {
            let h = Astro.altAz(c, site: site, date: g.mid(i))
            a.append(h.alt)
            if h.alt < o.minAltitude { v.append(0); continue }
            if o.avoidMoon, g.moon[i].lit >= o.moonIllumination, g.moon[i].coord.separation(c) < o.moonSeparation { v.append(0); continue }
            v.append(horizon?.visibility(h, radius: radius ?? o.fieldRadius) ?? 1)
        }
        return (v, a)
    }

    public static func plan(targets: [PlanTarget], site: Site, horizon: HorizonMap?, now: Date = Date(),
                            options o: Options = Options()) -> NightPlan {
        let g = grid(site: site, now: now, options: o)
        var vis = [String: [Double]](), alts = [String: [Double]]()
        for t in targets {
            let r = visibility(t.aim, site: site, horizon: horizon, grid: g, options: o, radius: t.fieldRadius)
            vis[t.name] = r.clear; alts[t.name] = r.alt
        }
        let blocks = schedule(targets: targets, vis: vis, alts: alts, grid: g, options: o)
        return NightPlan(site: site, start: g.start, end: g.end, step: o.step, minClear: o.minClear, visibility: vis, blocks: blocks)
    }

    /// Greedy: at each step keep the current target while it stays clear and still wants time; otherwise
    /// pick the clear target whose window closes soonest (use it before you lose it), then the higher one.
    public static func schedule(targets: [PlanTarget], vis: [String: [Double]], alts: [String: [Double]], grid g: Grid,
                                options o: Options) -> [PlanBlock] {
        let n = g.n, start = g.start
        var got = [String: Double]()
        let wanted = Dictionary(targets.map { ($0.name, $0.wantedMinutes) }, uniquingKeysWith: { a, _ in a })
        var blocks = [PlanBlock]()
        var current: String? = nil, blockStart = 0, settleUntil = 0
        let minSteps = Int((o.minBlockMinutes * 60 / o.step).rounded(.up))
        let settleSteps = min(n, Int((o.settleMinutes * 60 / o.step).rounded()))

        // Times you've set come first, exactly as set (first target wins an overlap); the planner fills the
        // rest, keeping clear of every grid step a set time touches.
        var reserved = [Bool](repeating: false, count: n)
        let noon = TimeSlot.noon(of: start)
        let night = TimeSlot(from: start, to: g.end, noon: noon)
        var taken = [TimeSlot]()
        for t in targets {
            for s in t.slots ?? [] {
                var parts = [TimeSlot(from: max(s.from, night.from), to: min(s.to, night.to))].filter { $0.to > $0.from }
                for tk in taken { parts = TimeSlot.subtract(parts, tk) }
                for p in parts where p.minutes >= 1 {
                    taken.append(p)
                    let (a, b) = p.dates(noon: noon)
                    blocks.append(PlanBlock(target: t.name, start: a, end: b))
                    let i0 = max(0, Int(floor(a.timeIntervalSince(start) / o.step + 1e-6)))
                    let i1 = min(n, Int(ceil(b.timeIntervalSince(start) / o.step - 1e-6)))
                    if i0 < i1 { for i in i0..<i1 { reserved[i] = true } }
                }
            }
        }
        let flexible = targets.filter { !$0.hasSetTimes }

        func clearRun(_ name: String, from i: Int) -> Int {
            var k = i; while k < n, !reserved[k], vis[name]![k] >= o.minClear { k += 1 }; return k - i
        }
        func close(at i: Int) {
            // A stretch that never got past its slew & centring time isn't a block worth scheduling.
            if let c = current, i > blockStart, Double(i - blockStart) * o.step >= o.settleMinutes - 1e-9 {
                blocks.append(PlanBlock(target: c, start: start.addingTimeInterval(Double(blockStart) * o.step),
                                        end: start.addingTimeInterval(Double(i) * o.step)))
            }
            current = nil
        }
        for i in 0..<n {
            if reserved[i] { if current != nil { close(at: i) }; continue }
            if let c = current {
                if i < settleUntil { continue }                     // slewing to it and plate-solving
                let stillClear = vis[c]![i] >= o.minClear
                let wantsMore = (got[c] ?? 0) < (wanted[c] ?? 0)
                if stillClear && wantsMore { got[c, default: 0] += o.step / 60; continue }
                close(at: i)
            }
            // The block starts at i, so every step of the settle *and* of the minimum imaging stretch
            // has to be clear sky from here.
            let candidates = flexible.filter { t in
                (got[t.name] ?? 0) < (wanted[t.name] ?? 0) && clearRun(t.name, from: i) >= minSteps + settleSteps
            }
            guard let pick = candidates.min(by: { a, b in
                let ra = clearRun(a.name, from: i), rb = clearRun(b.name, from: i)
                if ra != rb { return ra < rb }
                return alts[a.name]![i] > alts[b.name]![i]
            }) else { continue }
            current = pick.name; blockStart = i; settleUntil = i + settleSteps
            if settleSteps == 0 { got[pick.name, default: 0] += o.step / 60 }
        }
        close(at: n)
        return blocks.sorted { $0.start < $1.start }
    }
}
