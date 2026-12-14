import Foundation
import StudioCore

/// Tonight's plan, shared by the plan page and the agent server: your picks and options (saved), and what's
/// computed from them — the scored catalogue for tonight, the auto planner's suggestions and the schedule.
/// Any change to an input replans in the background, whether or not the plan page is on screen.
@MainActor @Observable
final class PlanModel {
    let live: LiveModel

    /// Your own picks; with auto-fill on they're pinned and the app fills the rest of the night around them.
    var targets: [PlanTarget] = PlanStore.load() { didSet { if targets != oldValue { PlanStore.save(targets); inputsChanged() } } }
    var autoFill = UserDefaults.standard.object(forKey: "planAuto") as? Bool ?? true {
        didSet { if autoFill != oldValue { UserDefaults.standard.set(autoFill, forKey: "planAuto"); inputsChanged() } }
    }
    var variety = AutoPlanner.Variety(rawValue: UserDefaults.standard.string(forKey: "planVariety") ?? "") ?? .balanced {
        didSet { if variety != oldValue { UserDefaults.standard.set(variety.rawValue, forKey: "planVariety"); inputsChanged() } }
    }
    var skipped = Set(UserDefaults.standard.stringArray(forKey: "planSkipped") ?? []) {
        didSet { if skipped != oldValue { UserDefaults.standard.set(Array(skipped), forKey: "planSkipped"); inputsChanged() } }
    }
    var avoidMoon = UserDefaults.standard.bool(forKey: "planAvoidMoon") {
        didSet { if avoidMoon != oldValue { UserDefaults.standard.set(avoidMoon, forKey: "planAvoidMoon"); inputsChanged() } }
    }

    private(set) var picks: [AutoPlanner.Pick] = []
    private(set) var plan: NightPlan?
    private(set) var tonight: Tonight?
    private(set) var computing = false
    private(set) var computedAt: Date?

    /// The moment the plan page shows, and the object open in its inspector (the agent can set both).
    var time = Date()
    var selected: String?

    init(live: LiveModel) { self.live = live }

    var site: Site? { live.site }
    /// What the chart, schedule and runner work from.
    var activeTargets: [PlanTarget] { autoFill ? picks.map(\.target) : targets }

    // MARK: Computing

    private var replanTask: Task<Void, Never>?
    private var generation = 0

    /// Replan shortly (several changes in a row make one replan).
    func inputsChanged() {
        replanTask?.cancel()
        replanTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            await self?.replan()
        }
    }

    private var computedFor: Stamp?
    private struct Stamp: Equatable { var map: Int; var site: Site? }
    private var stamp: Stamp { Stamp(map: live.horizon?.cells.hashValue ?? 0, site: site) }

    /// Wait for a pending replan, and compute afresh if there's no plan yet, the sky map or location
    /// changed since, or it's over 10 minutes old.
    func refreshIfNeeded() async {
        if let t = replanTask { await t.value }
        if plan == nil || tonight == nil || computedFor != stamp
            || (computedAt.map { Date().timeIntervalSince($0) > 600 } ?? true) { await replan() }
    }

    func replan() async {
        generation += 1
        let gen = generation
        guard let site else { plan = nil; tonight = nil; picks = []; return }
        computing = true
        let st = stamp
        let t = targets, map = live.horizon, auto = autoFill, v = variety, skip = skipped, now = Date()
        var o = NightPlanner.Options(); o.avoidMoon = avoidMoon
        let (night, p, pk) = await Task.detached(priority: .userInitiated) { () -> (Tonight, NightPlan, [AutoPlanner.Pick]) in
            let night = Tonight.compute(site: site, horizon: map, now: now, options: o)
            if auto {
                var pool = night
                pool.objects.removeAll { skip.contains($0.name) }
                let r = AutoPlanner.plan(site: site, horizon: map, now: now, options: o, variety: v, pinned: t, tonight: pool)
                return (night, r.plan, r.picks)
            }
            return (night, NightPlanner.plan(targets: t, site: site, horizon: map, now: now, options: o), [])
        }.value
        guard gen == generation else { return }          // a newer replan is on its way
        tonight = night; plan = p; picks = pk; computing = false; computedAt = Date(); computedFor = st
        if time < p.start || time > p.end { time = Date() >= p.start && Date() <= p.end ? Date() : p.start }
        // Testing hooks: `-planSelect "M 42" -planHour 1.5` (hours after the plan starts)
        if let sel = UserDefaults.standard.string(forKey: "planSelect"), selected == nil { selected = sel }
        let hr = UserDefaults.standard.double(forKey: "planHour")
        if hr > 0 { time = p.start.addingTimeInterval(hr * 3600) }
    }

    // MARK: Lookups

    /// A catalogue object counts as planned when a plan target covers the same field.
    func plannedTarget(for o: TonightObject) -> PlanTarget? {
        activeTargets.first { $0.name == o.name || $0.coord.separation(o.coord) < 0.6 }
    }

    /// Tonight's entry for a name: exact, then by catalogue lookup ("Andromeda", "M 31"), then same field.
    func tonightObject(named name: String) -> TonightObject? {
        guard let t = tonight else { return nil }
        if let o = t.object(named: name) { return o }
        if let o = t.objects.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame || ($0.common?.caseInsensitiveCompare(name) == .orderedSame) }) { return o }
        if let c = resolveCoord(name) { return t.objects.first { $0.coord.separation(c.coord) < 0.6 } }
        return nil
    }

    /// Where a name points: your plan, the catalogue, then your library.
    func resolveCoord(_ name: String) -> (name: String, coord: SkyCoord, filter: String?)? {
        let q = name.trimmingCharacters(in: .whitespaces)
        if let t = (targets + activeTargets).first(where: { $0.name.caseInsensitiveCompare(q) == .orderedSame }) { return (t.name, t.coord, t.filter) }
        if let o = Catalogs.shared.resolve(q) { return (o.displayName, o.coord, AutoPlanner.preferredFilter(for: o)) }
        return nil
    }

    // MARK: Editing

    /// Add an object to your picks; a suggestion keeps the suggestion's settings. Returns the name used.
    @discardableResult
    func add(name: String, coord: SkyCoord, filter: String?, wantedMinutes: Double = 120) -> String {
        let canonical = activeTargets.first { $0.name == name || $0.coord.separation(coord) < 0.6 }?.name ?? name
        guard !targets.contains(where: { $0.name == canonical }) else { return canonical }
        if let s = picks.first(where: { $0.target.name == canonical }) { targets.append(s.target); return canonical }
        skipped.remove(canonical)
        targets.append(PlanTarget(name: canonical, coord: coord, wantedMinutes: wantedMinutes, filter: filter))
        return canonical
    }

    /// Add by name from the catalogue or your library. Returns the name used, or nil if it's unknown.
    func addName(_ name: String, library: [TargetSummary] = [], wantedMinutes: Double = 120) -> String? {
        let q = name.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return nil }
        if let t = targets.first(where: { $0.name.caseInsensitiveCompare(q) == .orderedSame }) { return t.name }
        if let o = tonightObject(named: q) { return add(name: o.name, coord: o.coord, filter: o.filter, wantedMinutes: wantedMinutes) }
        if let t = library.first(where: { $0.name.caseInsensitiveCompare(q) == .orderedSame }), let ra = t.ra, let dec = t.dec {
            return add(name: t.name, coord: SkyCoord(ra: ra, dec: dec), filter: nil, wantedMinutes: wantedMinutes)
        }
        if let r = resolveCoord(q) { return add(name: r.name, coord: r.coord, filter: r.filter, wantedMinutes: wantedMinutes) }
        return nil
    }

    func remove(_ name: String) {
        targets.removeAll { $0.name == name }
        if autoFill, picks.contains(where: { $0.target.name == name }) { skipped.insert(name) }
        if selected == name { selected = nil }
    }

    func keep(_ name: String) {
        if let p = picks.first(where: { $0.target.name == name }), !targets.contains(where: { $0.name == name }) { targets.append(p.target) }
    }

    func keepAll() { for p in picks where !targets.contains(where: { $0.name == p.target.name }) { targets.append(p.target) } }

    func skip(_ name: String) { skipped.insert(name); targets.removeAll { $0.name == name } }

    func setWanted(_ name: String, minutes: Double) {
        keep(name)
        if let k = targets.firstIndex(where: { $0.name == name }) { targets[k].wantedMinutes = minutes }
    }

    /// One filter all night (ends any LP / IR-cut split).
    func setFilter(_ name: String, filter: String?) {
        keep(name)
        if let k = targets.firstIndex(where: { $0.name == name }) { targets[k].filter = filter; targets[k].lpMinutes = nil }
    }

    /// LP for `lpMinutes` of its imaging time, then IR-cut. With `irMinutes` (and no set times, which fix the
    /// total) the wanted time becomes LP + IR-cut, so both lengths are what gets planned.
    func setFilterSplit(_ name: String, lpMinutes: Double, irMinutes: Double? = nil) {
        keep(name)
        guard let k = targets.firstIndex(where: { $0.name == name }) else { return }
        targets[k].lpMinutes = max(5, lpMinutes)
        if let ir = irMinutes, !targets[k].hasSetTimes { targets[k].wantedMinutes = max(10, max(5, lpMinutes) + max(0, ir)) }
    }

    // MARK: Set times

    /// Noon of the night the plan is for: set times are counted from it.
    var noon: Date? { plan.map { TimeSlot.noon(of: $0.start) } }

    /// Change one of a target's set times: `old` nil adds `new`, `new` nil removes `old`. The time you give
    /// one target is taken from any other target's set times. `keepPlanned`: a target the planner was timing
    /// keeps its other planned blocks as set times (you dragged one of them) instead of dropping them.
    func changeSlot(_ name: String, from old: TimeSlot?, to new: TimeSlot?, keepPlanned: Bool = false) {
        keep(name)
        var all = targets
        guard let k = all.firstIndex(where: { $0.name == name }) else { return }
        var mine = all[k].slots ?? []
        if mine.isEmpty, keepPlanned, let p = plan, let noon {
            mine = p.blocks.filter { $0.target == name }.map { TimeSlot(from: $0.start, to: $0.end, noon: noon) }
        }
        if let old { mine = TimeSlot.subtract(mine, old) }
        if let new {
            mine.append(new)
            for j in all.indices where j != k {
                guard let s = all[j].slots, !s.isEmpty else { continue }
                let left = TimeSlot.subtract(s, new).filter { $0.minutes >= 5 }
                all[j].slots = left.isEmpty ? nil : left
            }
        }
        let merged = TimeSlot.merged(mine.filter { $0.minutes >= 5 })
        all[k].slots = merged.isEmpty ? nil : merged
        targets = all
    }

    /// Back to the planner choosing when to image it.
    func clearSlots(_ name: String) {
        if let k = targets.firstIndex(where: { $0.name == name }) { targets[k].slots = nil }
    }

    // MARK: Sub lengths

    /// A target's sub lengths for stretches of the night (nil or empty = the run's sub length all night).
    /// Anything unusable is dropped and the rest put in time order.
    func setExposureSegments(_ name: String, _ segments: [ExposureSegment]) {
        keep(name)
        let clean = ExposureSegment.normalized(segments)
        if let k = targets.firstIndex(where: { $0.name == name }) { targets[k].exposureSegments = clean.isEmpty ? nil : clean }
    }

    /// Replace all of a target's set times.
    func setSlots(_ name: String, _ slots: [TimeSlot]) {
        clearSlots(name)
        for s in slots { changeSlot(name, from: nil, to: s) }
    }

    /// Framing lives on your pick; framing something not yet picked picks it.
    func setFraming(name: String, coord: SkyCoord, filter: String?, _ f: Framing?) {
        if let k = targets.firstIndex(where: { $0.name == name }) { targets[k].framing = f; return }
        guard let f else { return }
        var t = picks.first { $0.target.name == name }?.target ?? PlanTarget(name: name, coord: coord, wantedMinutes: 120, filter: filter)
        t.framing = f
        skipped.remove(name)
        targets.append(t)
    }
}
