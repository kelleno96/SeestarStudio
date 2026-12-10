import Foundation

/// Picks tonight's targets by itself: objects that look good through a Seestar S50 and stay in clear sky
/// (per the horizon map) for long stretches, chosen so that together they fill the night.
public enum AutoPlanner {
    /// How to share the night.
    public enum Variety: String, CaseIterable, Codable, Sendable, Identifiable {
        case deep, balanced, many
        public var id: String { rawValue }
        public var label: String { switch self { case .deep: "Deep"; case .balanced: "Balanced"; case .many: "Variety" } }
        /// Most a single target gets: more integration = a better picture, fewer targets = less variety.
        var capMinutes: Double { switch self { case .deep: 600; case .balanced: 210; case .many: 100 } }
        var maxTargets: Int { switch self { case .deep: 3; case .balanced: 5; case .many: 8 } }
        /// Shortest stretch worth a target at all.
        var minMinutes: Double { switch self { case .deep: 90; case .balanced: 60; case .many: 40 } }
    }

    public struct Pick: Sendable, Identifiable, Hashable {
        public var target: PlanTarget
        public var object: DeepSkyObject?
        public var title: String              // "M42 — Great Orion Nebula"
        public var kind: String               // "Emission nebula · 90′"
        public var quality: Double            // 0…~1.5, how good it looks on a Seestar tonight
        public var why: String
        public var minutes: Double            // what the schedule gives it
        public var id: String { target.name }
    }

    public struct Result: Sendable {
        public var picks: [Pick]
        public var plan: NightPlan
        public var targets: [PlanTarget] { picks.map(\.target) }
    }

    // MARK: Looks

    /// Crowd favourites the catalogue doesn't name (or sizes wrongly), and a nudge for them.
    static let showpieces: [String: (name: String, size: Double?)] = [
        "IC 1805": ("Heart Nebula", 150), "IC 1848": ("Soul Nebula", 150), "NGC 281": ("Pacman Nebula", 35),
        "IC 1396": ("Elephant's Trunk Nebula", 170), "NGC 2264": ("Cone Nebula & Christmas Tree", 60),
        "IC 405": ("Flaming Star Nebula", 37), "IC 410": ("Tadpoles Nebula", 40), "NGC 7380": ("Wizard Nebula", 25),
        "NGC 6960": ("Western Veil", 70), "NGC 6992": ("Eastern Veil", 60), "NGC 7000": ("North America Nebula", 120),
        "IC 5070": ("Pelican Nebula", 60), "NGC 1499": ("California Nebula", 160), "NGC 2237": ("Rosette Nebula", 80),
        "NGC 2174": ("Monkey Head Nebula", 40), "IC 443": ("Jellyfish Nebula", 50), "NGC 6888": ("Crescent Nebula", 20),
        "NGC 7635": ("Bubble Nebula", 15), "IC 5146": ("Cocoon Nebula", 12), "NGC 2359": ("Thor's Helmet", 16),
        "IC 2177": ("Seagull Nebula", 120), "NGC 1977": ("Running Man Nebula", 20), "IC 434": ("Horsehead Nebula", 60),
        "NGC 2024": ("Flame Nebula", 30), "NGC 7023": ("Iris Nebula", 18), "NGC 869": ("Double Cluster", 60),
        "NGC 7293": ("Helix Nebula", 16), "NGC 253": ("Sculptor Galaxy", 27), "NGC 891": ("Silver Sliver Galaxy", 13),
        "NGC 4565": ("Needle Galaxy", 16), "NGC 4631": ("Whale Galaxy", 15), "NGC 6946": ("Fireworks Galaxy", 11),
        "NGC 7331": ("Deer Lick Galaxy", 10), "NGC 1333": ("Embryo Nebula", 6),
        "IC 59": ("Ghost of Cassiopeia", 10), "NGC 7822": ("Cosmic Question Mark", 60),
        "NGC 246": ("Skull Nebula", 4), "NGC 3628": ("Hamburger Galaxy", 15), "NGC 5128": ("Centaurus A", 26),
    ]

    /// The classics that look great on a Seestar whatever a formula says (big, bright, famous). Messier numbers.
    static let favourites: [Int: Double] = [
        42: 1.6, 31: 1.55, 45: 1.45, 33: 1.2, 8: 1.4, 16: 1.35, 17: 1.3, 20: 1.3, 27: 1.2, 1: 1.0,
        81: 1.15, 82: 1.05, 51: 1.15, 101: 1.1, 13: 1.0, 63: 0.95, 106: 1.0, 104: 0.9, 97: 0.85, 78: 1.0,
    ]
    /// Catalogue types that are wrong for our purpose (the Pleiades' nebulosity is reflection, not emission).
    static let typeFix: [String: String] = ["NGC 1432": "RfN", "NGC 1435": "RfN"]

    /// 0…~1.5: how good this looks after a night on a Seestar, and a one-line reason.
    /// `moon`: the Moon's illumination and its smallest separation from the object over the night.
    public static func quality(_ o: DeepSkyObject, moonLit: Double = 0, moonSeparation: Double = 180) -> (Double, String) {
        let show = showpieces[o.n]
        let size = show?.size ?? o.a
        var why = [String]()
        var o = o
        if let t = typeFix[o.n] { o.t = t }
        // Type: the S50's dual-band light-pollution filter makes emission nebulae the stars of a suburban sky.
        let emission = ["HII", "EmN", "Neb", "SNR", "Cl+N"].contains(o.t)
        let broadband: Bool
        var q: Double
        switch o.t {
        case "HII", "EmN", "Neb", "SNR", "Cl+N": q = 1.0; broadband = false; why.append("emission — great through the LP filter")
        case "PN": q = 0.75; broadband = false; why.append("planetary — bright in the LP filter")
        case "RfN": q = 0.6; broadband = true
        case "G", "GPair", "GTrpl", "GGroup": q = 0.75; broadband = true
        case "GCl": q = 0.6; broadband = true
        case "OCl": q = 0.3; broadband = true
        default: q = 0.15; broadband = true
        }
        // Size against the field: too small is a smudge, a frame-filler is ideal, far bigger only shows a part.
        if let a = size {
            let big = 100 * CameraField.current.long / 77          // 100′ on an S50's 77′ field
            let lo = o.t == "GCl" || o.t == "PN" ? 3.0 : 6.0
            var f: Double
            if a < lo { f = max(0.05, a / lo * 0.4) }
            else if a < 20 { f = 0.4 + 0.6 * (a - lo) / (20 - lo) }
            else if a <= big { f = 1 }
            else { f = max(0.6, 1 - (a - big) / 400) }
            q *= f
            if a >= 20 && a <= big { why.append(String(format: "%.0f′ — fills the frame", a)) }
            else if a > big { why.append(String(format: "%.0f′ — bigger than the frame", a)) }
        } else {
            q *= (o.c != nil || show != nil) ? 0.5 : 0.2
        }
        // Brightness: galaxies need to be bright and not too spread out; clusters bright.
        if let m = o.m {
            switch o.t {
            case "G", "GPair", "GTrpl", "GGroup":
                q *= min(1, max(0.1, (11.5 - m) / 3.5))
                if let a = o.a, let b = o.b ?? o.a {
                    let sb = m + 2.5 * log10(Double.pi / 4 * a * b * 3600)    // mag / arcsec²
                    q *= min(1, max(0.3, (23.5 - sb) / 2))
                }
            case "GCl": q *= min(1, max(0.1, (10 - m) / 3))
            case "PN": q *= min(1, max(0.2, (12 - m) / 4))
            default: q *= min(1, max(0.5, (13 - m) / 6))
            }
        }
        // Fame is a decent proxy for "looks spectacular".
        if let m = o.M, let fav = favourites[m] { q = fav; why = ["a Seestar classic"] }
        else {
            if o.M != nil { q *= 1.3; why.insert("Messier", at: 0) }
            if show != nil { q *= 1.3 } else if o.c != nil { q *= 1.15 }
        }
        // A bright Moon nearby washes out broadband targets; the dual-band filter shrugs most of it off.
        if moonLit > 0.3 {
            let near = max(0, 1 - moonSeparation / 90)              // 1 next to it, 0 at 90°+
            let hit = moonLit * near * (broadband ? 0.8 : 0.3)
            if hit > 0.15 { why.append(broadband ? "Moon nearby hurts" : "Moon nearby (filter helps)") }
            q *= 1 - hit
        }
        return (q, why.joined(separator: " · "))
    }

    /// The S50's dual-band LP filter for emission and planetary nebulae (Hα + OIII through suburban skyglow);
    /// IR-cut for everything that shines in broadband — galaxies, clusters, reflection nebulae.
    public static func preferredFilter(for o: DeepSkyObject) -> String {
        let t = typeFix[o.n] ?? o.t
        return ["HII", "EmN", "Neb", "SNR", "Cl+N", "PN"].contains(t) ? "LP" : "IR"
    }

    // MARK: Choosing

    /// Display name, common name and size for an object ("M31", "Andromeda Galaxy", 178′).
    public static func describe(_ o: DeepSkyObject) -> (name: String, common: String?, size: Double?) {
        (o.M.map { "M\($0)" } ?? o.n, showpieces[o.n]?.name ?? o.c, showpieces[o.n]?.size ?? o.a)
    }

    /// Choose and schedule tonight's targets. `pinned` targets (already in your list) are always included,
    /// and the rest of the night is filled around them. Pass `tonight` when it's already been computed.
    public static func plan(site: Site, horizon: HorizonMap?, now: Date = Date(), options o: NightPlanner.Options = .init(),
                            variety: Variety = .balanced, pinned: [PlanTarget] = [],
                            catalog: [DeepSkyObject] = Catalogs.shared.deepSky, tonight: Tonight? = nil) -> Result {
        var o = o
        o.minAltitude = max(o.minAltitude, 25)          // pretty pictures need some altitude
        let night = tonight ?? Tonight.compute(site: site, horizon: horizon, now: now, options: o, catalog: catalog, minQuality: 0.25)
        let g = night.grid

        // Candidates: decent looks and a worthwhile clear stretch tonight (already one per field).
        struct Cand { var target: PlanTarget; var object: DeepSkyObject?; var q: Double; var why: String; var clear: [Double]; var alt: [Double] }
        var cands: [Cand] = night.objects.prefix(400).compactMap { t in
            guard t.quality >= 0.25, t.clearMinutes >= variety.minMinutes else { return nil }
            return Cand(target: PlanTarget(name: t.name, coord: t.coord, wantedMinutes: variety.capMinutes, filter: t.filter),
                        object: t.object, q: t.quality, why: t.why, clear: t.clear.map(Double.init), alt: t.alt.map(Double.init))
        }
        // Your picks: one already among the candidates (perhaps spelt "M 31") takes its place under your name.
        for p in pinned {
            if p.framing == nil, let k = cands.firstIndex(where: { $0.target.name == p.name }) {
                cands[k].target.slots = p.slots
                if let f = p.filter { cands[k].target.filter = f }
                continue
            }
            if p.framing == nil, let k = cands.firstIndex(where: { $0.target.coord.separation(p.coord) < 0.6 }) {
                cands[k].target.name = p.name
                cands[k].target.slots = p.slots
                if let f = p.filter { cands[k].target.filter = f }
                continue
            }
            // A framed (or mosaic) pick needs its whole picture clear; it replaces the catalogue entry.
            if let k = cands.firstIndex(where: { $0.target.coord.separation(p.coord) < 0.6 }) { cands.remove(at: k) }
            let v = NightPlanner.visibility(p.aim, site: site, horizon: horizon, grid: g, options: o, radius: p.fieldRadius)
            let obj = Catalogs.shared.resolve(p.name).flatMap { $0.coord.separation(p.coord) < 0.6 ? $0 : nil }
            cands.append(Cand(target: PlanTarget(name: p.name, coord: p.coord, wantedMinutes: variety.capMinutes, filter: p.filter,
                                                 framing: p.framing, slots: p.slots),
                              object: obj, q: obj.map { quality($0).0 } ?? 1, why: "your pick", clear: v.clear, alt: v.alt))
        }
        cands.sort { $0.q > $1.q }
        cands = Array(cands.prefix(250))

        var vis = [String: [Double]](), alts = [String: [Double]](), q = [String: Double]()
        for c in cands { vis[c.target.name] = c.clear; alts[c.target.name] = c.alt; q[c.target.name] = c.q }

        /// Value of a schedule: each target's quality × √(altitude-weighted minutes), capped. The square root
        /// is diminishing returns — signal-to-noise grows with √time — so time spreads to where it pays.
        func value(_ blocks: [PlanBlock]) -> Double {
            var mins = [String: Double]()
            for b in blocks {
                guard let a = alts[b.target] else { continue }
                var t = b.start
                while t < b.end {
                    let i = min(g.n - 1, max(0, Int(t.timeIntervalSince(g.start) / o.step)))
                    let w = min(1, max(0.4, (a[i] - 20) / 30))       // low = murkier, more light pollution
                    mins[b.target, default: 0] += o.step / 60 * w
                    t = t.addingTimeInterval(o.step)
                }
            }
            return mins.reduce(0) { $0 + (q[$1.key] ?? 0) * min($1.value, variety.capMinutes).squareRoot() }
        }

        // Greedy forward selection: add whichever candidate improves the whole night's schedule most.
        var chosen = cands.filter { c in pinned.contains { $0.name == c.target.name } }.map(\.target)
        var best = NightPlanner.schedule(targets: chosen, vis: vis, alts: alts, grid: g, options: o)
        var bestValue = value(best)
        while chosen.count < max(variety.maxTargets, pinned.count) {
            var round: (PlanTarget, [PlanBlock], Double)? = nil
            for c in cands where !chosen.contains(where: { $0.name == c.target.name }) {
                // Quick bound: even all its clear time can't beat what's on the table.
                let upper = bestValue + c.q * min(Double(c.clear.filter { $0 >= o.minClear }.count) * o.step / 60, variety.capMinutes).squareRoot()
                if let r = round, upper <= r.2 { continue }
                let trial = chosen + [c.target]
                let blocks = NightPlanner.schedule(targets: trial, vis: vis, alts: alts, grid: g, options: o)
                // Each target must end up with a worthwhile stretch, or it's just a slew.
                let got = blocks.filter { $0.target == c.target.name }.reduce(0) { $0 + $1.minutes }
                guard got >= variety.minMinutes else { continue }
                let v = value(blocks)
                if v > bestValue + 0.5, v > (round?.2 ?? -1) { round = (c.target, blocks, v) }
            }
            guard let r = round else { break }
            chosen.append(r.0); best = r.1; bestValue = r.2
        }

        // Later picks can squeeze earlier ones; drop anyone left with less than a worthwhile stretch.
        while true {
            let short = chosen.filter { t in
                !pinned.contains { $0.name == t.name } &&
                best.filter { $0.target == t.name }.reduce(0) { $0 + $1.minutes } < variety.minMinutes
            }
            guard !short.isEmpty else { break }
            chosen.removeAll { t in short.contains { $0.name == t.name } }
            best = NightPlanner.schedule(targets: chosen, vis: vis, alts: alts, grid: g, options: o)
        }

        let picks: [Pick] = chosen.compactMap { t in
            guard let c = cands.first(where: { $0.target.name == t.name }) else { return nil }
            let minutes = best.filter { $0.target == t.name }.reduce(0) { $0 + $1.minutes }
            var target = t; target.wantedMinutes = max(30, (minutes / 30).rounded(.up) * 30)
            let o = c.object
            let info = o.map(describe)
            let title = info?.common.map { "\(t.name) — \($0)" } ?? t.name
            let size = info?.size
            let kind = [o?.typeName, size.map { String(format: "%.0f′", $0) }].compactMap { $0 }.joined(separator: " · ")
            return Pick(target: target, object: o, title: title, kind: kind, quality: c.q, why: c.why, minutes: minutes)
        }
        .sorted { a, b in
            let sa = best.first { $0.target == a.target.name }?.start ?? .distantFuture
            let sb = best.first { $0.target == b.target.name }?.start ?? .distantFuture
            return sa < sb
        }
        let plan = NightPlan(site: site, start: g.start, end: g.end, step: o.step, minClear: o.minClear,
                             visibility: vis.filter { k, _ in chosen.contains { $0.name == k } }, blocks: best)
        return Result(picks: picks, plan: plan)
    }
}
