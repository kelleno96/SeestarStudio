import SwiftUI
import StudioCore

/// Plan mode: tonight's sky from *this* spot. What's worth imaging, when each thing is in clear sky past the
/// trees and roofs, a schedule that fills the night, framing and mosaics, and the run itself.
struct SkyPlanView: View {
    @Environment(AppModel.self) private var model
    /// Your own picks; with auto-fill on they're pinned and the app fills the rest of the night around them.
    @State private var targets: [PlanTarget] = PlanStore.load()
    @State private var autoFill = UserDefaults.standard.object(forKey: "planAuto") as? Bool ?? true
    @State private var variety = AutoPlanner.Variety(rawValue: UserDefaults.standard.string(forKey: "planVariety") ?? "") ?? .balanced
    @State private var skipped = Set(UserDefaults.standard.stringArray(forKey: "planSkipped") ?? [])
    @State private var avoidMoon = UserDefaults.standard.bool(forKey: "planAvoidMoon")
    @State private var picks: [AutoPlanner.Pick] = []
    @State private var plan: NightPlan?
    @State private var tonight: Tonight?
    @State private var computing = false
    @State private var time = Date()
    @State private var selected: String?
    @State private var hover: AltAz?
    @State private var paint: AllSkyChart.Paint = .off
    @State private var tab: Tab = .discover
    @State private var group: TonightObject.Group?
    @State private var layers = ChartLayers()
    @State private var profile: [Double]?
    @State private var clearFraction: Double?
    @AppStorage("planSkyOpen") private var skyOpen = false

    enum Tab: Hashable { case discover, plan }

    /// What the chart, schedule and runner work from.
    var activeTargets: [PlanTarget] { autoFill ? picks.map(\.target) : targets }
    var site: Site? { model.live.status?.site ?? model.live.horizon?.site }

    var body: some View {
        let live = model.live
        ScrollViewReader { scroller in
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                if let site, let p = plan {
                    NightBar(start: p.start, end: p.end, site: site, blocks: p.blocks, colorFor: color(of:), time: $time, selected: $selected)
                        .padding(.horizontal, 16).padding(.vertical, 12)
                        .background(RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous).fill(Theme.card))
                        .overlay(RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous).stroke(Theme.stroke))
                }
                if site == nil {
                    EmptyState(icon: "location.slash", title: "Where's the scope?",
                               message: "Plan mode needs your location. Connect to the Seestar once on Live control, or map your sky below.")
                        .frame(height: 260).card()
                } else {
                    HStack(alignment: .top, spacing: 18) {
                        chartCard
                        rightColumn
                    }
                    .frame(height: 680)
                }
                if let p = model.runner.isActive ? model.runner.plan : plan, !p.blocks.isEmpty {
                    TimelineCard(plan: p, targets: activeTargets, colorFor: color(of:), time: $time, selected: $selected)
                }
                RunPlanCard(plan: plan, targets: activeTargets)
                yourSky.id("yourSky")
            }
            .padding(28)
        }
        .onAppear {                                                   // testing hook: `-planScroll bottom`
            if UserDefaults.standard.string(forKey: "planScroll") == "bottom" {
                Task { try? await Task.sleep(for: .seconds(2)); scroller.scrollTo("yourSky", anchor: .bottom) }
            }
        }
        }
        .task(id: PlanKey(targets: targets, mapStamp: live.horizon?.cells.hashValue ?? 0, site: site, avoidMoon: avoidMoon,
                          auto: autoFill, variety: variety, skipped: skipped)) { await replan() }
        .task(id: live.horizon?.cells.hashValue ?? 0) { await mapStats() }
        .onChange(of: targets) { PlanStore.save(targets) }
        .onChange(of: autoFill) { UserDefaults.standard.set(autoFill, forKey: "planAuto") }
        .onChange(of: variety) { UserDefaults.standard.set(variety.rawValue, forKey: "planVariety") }
        .onChange(of: avoidMoon) { UserDefaults.standard.set(avoidMoon, forKey: "planAvoidMoon") }
        .onChange(of: skipped) { UserDefaults.standard.set(Array(skipped), forKey: "planSkipped") }
        .onAppear {
            if live.horizon == nil { skyOpen = true }
            if UserDefaults.standard.string(forKey: "planTab") == "plan" { tab = .plan }      // testing hook
        }
    }

    struct PlanKey: Equatable {
        var targets: [PlanTarget]; var mapStamp: Int; var site: Site?; var avoidMoon: Bool
        var auto: Bool; var variety: AutoPlanner.Variety; var skipped: Set<String>
    }

    func replan() async {
        guard let site else { plan = nil; tonight = nil; return }
        computing = true
        let t = targets, map = model.live.horizon, auto = autoFill, v = variety, skip = skipped, now = Date()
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
        tonight = night; plan = p; picks = pk; computing = false
        if time < p.start || time > p.end { time = Date() >= p.start && Date() <= p.end ? Date() : p.start }
        // Testing hooks: `-planSelect "M 42" -planHour 1.5` (hours after the plan starts)
        if let sel = UserDefaults.standard.string(forKey: "planSelect"), selected == nil { selected = sel }
        let hr = UserDefaults.standard.double(forKey: "planHour")
        if hr > 0 { time = p.start.addingTimeInterval(hr * 3600) }
    }

    /// The horizon line per azimuth (for the altitude chart) and how much of the useful sky is open.
    func mapStats() async {
        guard let map = model.live.horizon else { profile = nil; clearFraction = nil; return }
        let r = await Task.detached(priority: .utility) { () -> ([Double], Double) in
            var open = 0, seen = 0
            for ia in 0..<map.nAlt where (Double(ia) + 0.5) * map.resolution >= 25 {
                for iz in 0..<map.nAz {
                    let v = map.cells[ia * map.nAz + iz]
                    if v != HorizonMap.unknown { seen += 1; if v >= 127 { open += 1 } }
                }
            }
            return (map.horizonProfile(), seen > 0 ? Double(open) / Double(seen) : 0)
        }.value
        profile = r.0; clearFraction = r.1
    }

    // MARK: Colours and lookups

    func color(of name: String) -> Color {
        if let i = activeTargets.firstIndex(where: { $0.name == name }) { return PlanStyle.color(i) }
        return Theme.accent
    }

    /// A catalogue object counts as planned when a plan target covers the same field.
    func plannedTarget(for o: TonightObject) -> PlanTarget? {
        activeTargets.first { $0.name == o.name || $0.coord.separation(o.coord) < 0.6 }
    }

    func inspected(_ name: String) -> InspectedObject? {
        let planT = activeTargets.first { $0.name == name }
        let info = tonight?.object(named: name) ?? planT.flatMap { p in tonight?.objects.first { $0.coord.separation(p.coord) < 0.6 } }
        // A catalogue object already on the plan under another spelling is that plan target.
        let target = planT ?? info.flatMap(plannedTarget(for:))
        guard let coord = target?.coord ?? info?.coord else { return nil }
        let n = target?.name ?? name
        return InspectedObject(name: n, coord: coord, info: info, pick: targets.first { $0.name == n },
                               planned: target != nil, suggestion: picks.first { $0.target.name == n },
                               color: target != nil ? color(of: n) : Theme.accent)
    }

    // MARK: Header

    var header: some View {
        let live = model.live
        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Tonight").font(.system(size: 34, weight: .bold))
                    Text(subtitle).font(.callout).foregroundStyle(Theme.muted)
                }
                Spacer()
                HStack(spacing: 8) {
                    if computing { ProgressView().controlSize(.small) }
                    statusPill(icon: live.horizon == nil ? "exclamationmark.triangle.fill" : "checkmark.seal.fill",
                               text: live.horizon.map { String(format: "Sky map · %.0f%%", $0.coverage * 100) } ?? "No sky map",
                               tint: live.horizon == nil ? Theme.warm : Theme.good) { skyOpen = true }
                    statusPill(icon: live.isConnected ? "dot.radiowaves.left.and.right" : "wifi.slash",
                               text: live.isConnected ? "Scope connected" : "Scope offline",
                               tint: live.isConnected ? Theme.good : Theme.muted) { model.selection = .live }
                }
            }
            if let p = plan, let site {
                let dark = p.end.timeIntervalSince(p.start) / 60
                let mid = p.start.addingTimeInterval(p.end.timeIntervalSince(p.start) / 2)
                let lit = Astro.moonIllumination(mid)
                HStack(spacing: 34) {
                    PlanStat(icon: "moon.stars.fill", value: Fmt.hm(dark), caption: "\(Fmt.time(p.start)) – \(Fmt.time(p.end)) dark")
                    PlanStat(icon: moonIcon(lit), value: "\(Int((lit * 100).rounded()))% Moon", caption: moonCaption(p, site),
                             tint: lit > 0.5 ? Theme.warm : Theme.accent)
                    if let f = clearFraction {
                        PlanStat(icon: "tree.fill", value: "\(Int((f * 100).rounded()))% open", caption: "of your sky above 25°", tint: Theme.good)
                    }
                    PlanStat(icon: "camera.aperture", value: Fmt.hm(p.blocks.reduce(0) { $0 + $1.minutes }),
                             caption: "planned on \(activeTargets.count) target\(activeTargets.count == 1 ? "" : "s")")
                    Spacer()
                }
            }
        }
    }

    var subtitle: String {
        guard let p = plan else { return Fmt.dayTitle(Date()) }
        return Fmt.dayTitle(p.start) + (live.horizon == nil ? " · no sky map yet: picks assume open sky above 25°" : " · planned around your trees and roofs")
    }
    var live: LiveModel { model.live }

    func statusPill(icon: String, text: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(text, systemImage: icon).font(.caption.weight(.semibold))
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(Capsule().fill(tint.opacity(0.13)))
                .foregroundStyle(tint)
        }
        .buttonStyle(.plain)
    }

    func moonIcon(_ lit: Double) -> String {
        lit < 0.05 ? "moonphase.new.moon" : lit < 0.35 ? "moonphase.waxing.crescent" : lit < 0.65 ? "moonphase.first.quarter" : lit < 0.95 ? "moonphase.waxing.gibbous" : "moonphase.full.moon"
    }

    /// "Up 21:40 – 04:10" / "Down all night".
    func moonCaption(_ p: NightPlan, _ site: Site) -> String {
        let times = stride(from: 0.0, through: p.end.timeIntervalSince(p.start), by: 600).map { p.start.addingTimeInterval($0) }
        let up = times.filter { Astro.altAz(Astro.moon($0), site: site, date: $0).alt > 0 }
        guard let a = up.first, let b = up.last else { return "down all night" }
        if a == times.first && b == times.last { return "up all night" }
        return "up \(Fmt.time(a)) – \(Fmt.time(b))"
    }

    // MARK: Chart

    var chartCard: some View {
        let live = model.live
        return VStack(spacing: 8) {
            AllSkyChart(map: live.horizon, site: site, time: time, tracks: tracks, markers: markers, selected: selected,
                        scope: live.status, paint: paint, layers: layers, hover: $hover) { edited in
                live.horizon = edited
            } onPaintEnded: {
                live.saveHorizon()
            } onPick: { name, t in
                if let name { selected = name } else if paint == .off { selected = nil }
                if let t { time = t }
            }
            .aspectRatio(1, contentMode: .fit)
            .overlay(alignment: .topTrailing) { layerToggles }
            .overlay(alignment: .bottomLeading) { hoverReadout }
            .overlay(alignment: .topLeading) {
                if paint != .off {
                    Label(paint == .clear ? "Painting clear sky" : "Painting obstructions", systemImage: "paintbrush.pointed.fill")
                        .font(.caption.weight(.semibold)).padding(.horizontal, 9).padding(.vertical, 5)
                        .background(Capsule().fill(Theme.warm.opacity(0.2))).foregroundStyle(Theme.warm).padding(4)
                }
            }
            HStack(spacing: 14) {
                LegendDot(color: Theme.good, text: "Clear now")
                LegendDot(color: AllSkyChart.silhouetteColor, text: "Trees & roofs")
                LegendDot(color: AllSkyChart.unknownColor, text: "Not surveyed")
                Spacer()
                Text("Looking up · N top, E left").font(.caption).foregroundStyle(Theme.faint)
            }
            .font(.caption)
        }
        .frame(maxWidth: 640)
        .card(padding: 16)
    }

    var layerToggles: some View {
        HStack(spacing: 4) {
            layerButton("sparkles", "Stars & constellations", \.stars)
            layerButton("scope", "Worth a look", \.suggestions)
            layerButton("point.topleft.down.to.point.bottomright.curvepath", "Paths through the night", \.paths)
        }
        .padding(4)
        .background(Capsule().fill(.black.opacity(0.35)))
    }

    func layerButton(_ icon: String, _ help: String, _ k: WritableKeyPath<ChartLayers, Bool>) -> some View {
        Button { layers[keyPath: k].toggle() } label: {
            Image(systemName: icon).font(.system(size: 11, weight: .semibold)).frame(width: 26, height: 22)
                .background(Capsule().fill(layers[keyPath: k] ? Theme.accent.opacity(0.25) : .clear))
                .foregroundStyle(layers[keyPath: k] ? Theme.accent : Theme.muted)
        }
        .buttonStyle(.plain).help(help)
    }

    var hoverReadout: some View {
        Group {
            if let h = hover, h.alt >= 0 {
                let c = model.live.horizon?.clear(alt: h.alt, az: h.az)
                Text(String(format: "Alt %.0f°  Az %.0f° %@  ·  %@", h.alt, h.az, Astro.compass(h.az),
                            c == nil ? "not surveyed" : (c! >= 0.5 ? "clear" : "blocked")))
                    .font(.caption.monospacedDigit()).padding(.horizontal, 8).padding(.vertical, 4)
                    .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 5))
                    .foregroundStyle(.white.opacity(0.9))
            }
        }
    }

    /// Planned targets' paths, plus the selected object's when it isn't planned.
    var tracks: [ChartTrack] {
        guard let plan else { return [] }
        let times = plan.times
        var list: [(PlanTarget, Color, [Double]?)] = activeTargets.enumerated().map { ($1, PlanStyle.color($0), plan.visibility[$1.name]) }
        if let sel = selected, !activeTargets.contains(where: { $0.name == sel }), let o = tonight?.object(named: sel) {
            list.append((PlanTarget(name: o.name, coord: o.coord), Theme.accent, o.clear.map(Double.init)))
        }
        return list.map { t, col, vis in
            ChartTrack(name: t.name, color: col, points: times.enumerated().map { i, d in
                (d, Astro.altAz(t.aim, site: plan.site, date: d), (vis.map { i < $0.count ? $0[i] : 0 } ?? 0) >= plan.minClear)
            }, scheduled: plan.blocks.filter { $0.target == t.name }.map { ($0.start, $0.end) }, planned: activeTargets.contains(t))
        }
    }

    /// The best of tonight that isn't planned, where it is right now.
    var markers: [ChartMarker] {
        guard let t = tonight, let site else { return [] }
        let i = t.step(at: time)
        let pool = t.objects.filter { o in (group == nil || o.group == group) && plannedTarget(for: o) == nil && o.name != selected }
        return pool.prefix(45).enumerated().map { k, o in
            ChartMarker(name: o.name, h: Astro.altAz(o.coord, site: site, date: time),
                        clear: i.map { o.isClear($0, minClear: t.minClear) } ?? false, label: k < 14)
        }
    }

    // MARK: Right column

    var rightColumn: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let sel = selected, let item = inspected(sel), let site {
                ObjectInspector(item: item, plan: plan, tonight: tonight, site: site, time: $time, profile: profile,
                                onClose: { selected = nil },
                                onAdd: { add(item) },
                                onRemove: { remove(item.name) },
                                onSkip: autoFill && item.suggestion != nil && item.pick == nil ? { skip(item.name); selected = nil } : nil,
                                onFraming: { setFraming(item, $0) })
                    .id(item.name)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            } else {
                Picker("", selection: $tab) {
                    Text("Discover").tag(Tab.discover)
                    Text(activeTargets.isEmpty ? "Plan" : "Plan · \(activeTargets.count)").tag(Tab.plan)
                }
                .pickerStyle(.segmented).labelsHidden()
                if tab == .discover {
                    DiscoverPanel(tonight: tonight, time: time, selected: $selected, group: $group,
                                  isPlanned: { plannedTarget(for: $0) != nil },
                                  colorFor: { o in plannedTarget(for: o).map { color(of: $0.name) } },
                                  onAdd: { o in targets.append(PlanTarget(name: o.name, coord: o.coord, wantedMinutes: 120, filter: o.filter)) },
                                  onAddName: addName)
                } else {
                    PlanPanel(entries: entries, plan: plan, autoFill: $autoFill, variety: $variety, avoidMoon: $avoidMoon,
                              selected: $selected, skippedCount: skipped.count,
                              onRemove: remove, onKeep: keep, onSkip: skip,
                              onWant: { n, m in if let k = targets.firstIndex(where: { $0.name == n }) { targets[k].wantedMinutes = m } },
                              onResetSkipped: { skipped = [] },
                              onKeepAll: { for p in picks where !targets.contains(where: { $0.name == p.target.name }) { targets.append(p.target) } })
                }
            }
        }
        .animation(.easeOut(duration: 0.18), value: selected)
        .frame(minWidth: 400, maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .card(padding: 16)
    }

    var entries: [PlanEntry] {
        guard let plan else { return [] }
        return activeTargets.enumerated().map { i, t in
            let blocks = plan.blocks.filter { $0.target == t.name }
            let pick = picks.first { $0.target.name == t.name }
            let info = tonight?.object(named: t.name) ?? tonight?.objects.first { $0.coord.separation(t.coord) < 0.6 }
            return PlanEntry(target: t, title: info?.common, kind: pick?.kind ?? info?.kind ?? "", size: info?.size,
                             color: PlanStyle.color(i), minutes: blocks.reduce(0) { $0 + $1.minutes },
                             windows: blocks.map { "\(Fmt.time($0.start))–\(Fmt.time($0.end))" }.joined(separator: ", "),
                             pinned: !autoFill || targets.contains { $0.name == t.name })
        }
        .sorted { a, b in
            let sa = plan.blocks.first { $0.target == a.target.name }?.start ?? .distantFuture
            let sb = plan.blocks.first { $0.target == b.target.name }?.start ?? .distantFuture
            return sa < sb
        }
    }

    // MARK: Editing the plan

    func add(_ item: InspectedObject) {
        guard !targets.contains(where: { $0.name == item.name }) else { return }
        if let s = item.suggestion { targets.append(s.target); return }
        targets.append(PlanTarget(name: item.name, coord: item.coord, wantedMinutes: 120,
                                  filter: item.info?.filter ?? Catalogs.shared.resolve(item.name).map(AutoPlanner.preferredFilter(for:))))
    }

    func remove(_ name: String) {
        targets.removeAll { $0.name == name }
        if autoFill, picks.contains(where: { $0.target.name == name }) { skipped.insert(name) }
        if selected == name { selected = nil }
    }

    func keep(_ name: String) {
        if let p = picks.first(where: { $0.target.name == name }), !targets.contains(where: { $0.name == name }) { targets.append(p.target) }
    }

    func skip(_ name: String) { skipped.insert(name); targets.removeAll { $0.name == name } }

    /// Framing lives on your pick; framing something not yet picked picks it.
    func setFraming(_ item: InspectedObject, _ f: Framing?) {
        if let k = targets.firstIndex(where: { $0.name == item.name }) { targets[k].framing = f; return }
        guard let f else { return }
        var t = item.suggestion?.target ?? PlanTarget(name: item.name, coord: item.coord, wantedMinutes: 120, filter: item.info?.filter)
        t.framing = f
        targets.append(t)
    }

    func addName(_ name: String) {
        let q = name.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty, !targets.contains(where: { $0.name.caseInsensitiveCompare(q) == .orderedSame }) else { return }
        if let t = model.targets.first(where: { $0.name.caseInsensitiveCompare(q) == .orderedSame }), let ra = t.ra, let dec = t.dec {
            targets.append(PlanTarget(name: t.name, coord: SkyCoord(ra: ra, dec: dec)))
        } else if let o = Catalogs.shared.resolve(q) {
            targets.append(PlanTarget(name: o.displayName, coord: o.coord, filter: AutoPlanner.preferredFilter(for: o)))
        } else {
            model.errorMessage = "Couldn't find “\(q)” in the catalogue or your library."
            return
        }
        tab = .plan
    }

    // MARK: Your sky

    var yourSky: some View {
        let live = model.live
        return VStack(alignment: .leading, spacing: 14) {
            Button { withAnimation(.easeOut(duration: 0.2)) { skyOpen.toggle() } } label: {
                HStack(spacing: 10) {
                    Image(systemName: "tree.fill").foregroundStyle(Theme.good)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Your sky").font(.headline)
                        Text(live.horizon.map { String(format: "Mapped %@ · %.0f%% surveyed · fix it by painting on the chart or the panorama", Fmt.shortDate($0.created), $0.coverage * 100) }
                             ?? "Not mapped yet — the scope can sweep the sky and find your trees and roofs in about 5 minutes")
                            .font(.caption).foregroundStyle(Theme.muted)
                    }
                    Spacer()
                    Image(systemName: "chevron.down").rotationEffect(.degrees(skyOpen ? 0 : -90)).foregroundStyle(Theme.faint)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if skyOpen {
                HStack(alignment: .top, spacing: 20) {
                    surveyControls.frame(width: 360, alignment: .leading)
                    if let pano = live.panorama {
                        VStack(alignment: .leading, spacing: 8) {
                            PlanLabel("Panorama")
                            SkyPanoramaEditor(image: pano, map: live.horizon, paint: paint, hover: $hover) { edited in
                                live.horizon = edited
                            } onPaintEnded: {
                                live.saveHorizon()
                            }
                        }
                    } else {
                        Text("The stitched panorama from the sweep shows up here.").font(.callout).foregroundStyle(Theme.faint)
                            .frame(maxWidth: .infinity, minHeight: 120)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card(padding: 16)
    }

    var surveyControls: some View {
        let live = model.live
        return VStack(alignment: .leading, spacing: 10) {
            Text("The scope sweeps the whole sky with its wide-angle camera (26 frames, about 5 minutes), stitches a panorama and marks trees, poles and the house. Works from twilight into the night.")
                .font(.callout).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
            modelSection
            if live.surveying, let p = live.surveyProgress {
                ProgressView(value: Double(p.index), total: Double(max(1, p.total)))
                Text(p.message).font(.caption).foregroundStyle(Theme.muted)
            }
            if live.surveying {
                Button("Stop survey", role: .destructive) { live.stopSurvey() }
            } else {
                HStack {
                    Button { live.startSurvey() } label: { Label(live.horizon == nil ? "Map my sky" : "Re-map my sky", systemImage: "camera.metering.matrix") }
                        .buttonStyle(.borderedProminent)
                        .disabled(!live.isConnected || live.busy != nil)
                    if live.modelInstalled, live.lastSurveyFrames != nil {
                        Button("Rebuild from last sweep") { live.rebuildFromLastSurvey() }
                            .help("Re-stitch and re-recognise the last sweep's saved frames. Doesn't move the arm.")
                            .disabled(live.busy != nil)
                    }
                }
            }
            PlanLabel("Fix the map")
            Picker("Edit", selection: $paint) {
                Text("View").tag(AllSkyChart.Paint.off)
                Text("Paint clear").tag(AllSkyChart.Paint.clear)
                Text("Paint blocked").tag(AllSkyChart.Paint.blocked)
            }
            .pickerStyle(.segmented).labelsHidden()
            .disabled(live.horizon == nil)
            Text(paint == .off ? "Pick a brush, then drag on the chart or the panorama. Painted areas survive re-mapping."
                               : "Drag on the chart or the panorama. Painted areas survive re-mapping.")
                .font(.caption).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
            if !live.isConnected && live.horizon == nil {
                Text("Connect on the Live control page to survey.").font(.caption).foregroundStyle(Theme.muted)
            }
        }
    }

    /// Sky recognition: NVIDIA's SegFormer, downloaded on first use (it isn't ours to ship).
    @ViewBuilder var modelSection: some View {
        let live = model.live
        if !live.modelInstalled {
            VStack(alignment: .leading, spacing: 6) {
                Text("Sky recognition").font(.subheadline.weight(.semibold))
                Text("Recognises trees, roofs, walls and fences in the stitched panorama — needed at night, when lit walls are as bright as the sky. Uses NVIDIA's SegFormer-B2 model (≈110 MB, downloaded once from Hugging Face), which NVIDIA licenses for non-commercial use only.")
                    .font(.caption).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
                HStack {
                    if let f = live.modelDownload {
                        ProgressView(value: f).frame(width: 160)
                        Text("\(Int(f * 100))%").font(.caption).monospacedDigit().foregroundStyle(Theme.muted)
                    } else {
                        Button("Download model") { live.downloadSkyModel() }
                    }
                    Link("License", destination: SkyModel.licenseURL).font(.caption)
                }
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 8).fill(Theme.panel))
        }
    }
}

private struct LegendDot: View {
    let color: Color, text: String
    var body: some View { HStack(spacing: 5) { Circle().fill(color).frame(width: 9, height: 9); Text(text).foregroundStyle(Theme.muted) } }
}

enum PlanStore {
    static func load() -> [PlanTarget] {
        guard let d = UserDefaults.standard.data(forKey: "planTargets") else { return [] }
        return (try? JSONDecoder().decode([PlanTarget].self, from: d)) ?? []
    }
    static func save(_ t: [PlanTarget]) { UserDefaults.standard.set(try? JSONEncoder().encode(t), forKey: "planTargets") }
}

// MARK: Timeline

private struct TimelineCard: View {
    let plan: NightPlan
    let targets: [PlanTarget]
    let colorFor: (String) -> Color
    @Binding var time: Date
    @Binding var selected: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Schedule").font(.headline)
                Spacer()
                Text("Imaging \(Fmt.time(plan.start)) – \(Fmt.time(plan.end)) · arm closes at dawn (\(Fmt.time(plan.end)))")
                    .font(.caption).foregroundStyle(Theme.muted)
            }
            GeometryReader { geo in
                let labelW: CGFloat = 130, w = geo.size.width - labelW
                let total = plan.end.timeIntervalSince(plan.start)
                let x: (Date) -> CGFloat = { labelW + w * CGFloat($0.timeIntervalSince(plan.start) / total) }
                ZStack(alignment: .topLeading) {
                    // hour ticks
                    ForEach(hourTicks, id: \.self) { h in
                        Rectangle().fill(Color.white.opacity(0.06)).frame(width: 1, height: CGFloat(targets.count) * 30 + 6).offset(x: x(h))
                        Text(Fmt.time(h)).font(.caption2.monospacedDigit()).foregroundStyle(Theme.faint)
                            .offset(x: x(h) - 14, y: CGFloat(targets.count) * 30 + 8)
                    }
                    // Click or drag anywhere in the bars to move the time cursor.
                    Color.clear.contentShape(Rectangle())
                        .frame(width: w, height: CGFloat(targets.count) * 30)
                        .offset(x: labelW)
                        .gesture(DragGesture(minimumDistance: 0).onChanged { g in
                            let f = min(1, max(0, g.location.x / w))
                            time = plan.start.addingTimeInterval(total * f)
                            let row = Int(g.location.y / 30)
                            if g.translation == .zero, targets.indices.contains(row) { selected = targets[row].name }
                        })
                    ForEach(Array(targets.enumerated()), id: \.element.id) { k, t in
                        let y = CGFloat(k) * 30
                        if selected == t.name {
                            RoundedRectangle(cornerRadius: 5).fill(Color.white.opacity(0.07))
                                .frame(width: labelW + w, height: 26).offset(y: y - 2).allowsHitTesting(false)
                        }
                        HStack(spacing: 6) {
                            Circle().fill(colorFor(t.name)).frame(width: 7, height: 7)
                            Text(t.name).font(.callout.weight(selected == t.name ? .bold : .regular)).lineLimit(1)
                        }
                            .frame(width: labelW - 10, alignment: .leading).offset(y: y + 4)
                            .onTapGesture { selected = selected == t.name ? nil : t.name }
                        // visibility: green where clear, red where above the horizon but blocked
                        if let vis = plan.visibility[t.name] {
                            ForEach(Array(vis.enumerated()), id: \.offset) { i, v in
                                let t0 = plan.start.addingTimeInterval(Double(i) * plan.step)
                                let up = Astro.altAz(t.coord, site: plan.site, date: t0.addingTimeInterval(plan.step / 2)).alt > 15
                                if up {
                                    Rectangle().fill(v >= plan.minClear ? Theme.good.opacity(0.16) : Theme.bad.opacity(0.22))
                                        .frame(width: max(1, w * CGFloat(plan.step / total)), height: 22)
                                        .offset(x: x(t0), y: y).allowsHitTesting(false)
                                }
                            }
                        }
                        ForEach(plan.blocks.filter { $0.target == t.name }) { b in
                            RoundedRectangle(cornerRadius: 4).fill(colorFor(t.name))
                                .frame(width: max(2, x(b.end) - x(b.start)), height: 12)
                                .offset(x: x(b.start), y: y + 5).allowsHitTesting(false)
                        }
                    }
                    // Time cursor, shared with the sky chart's slider.
                    Rectangle().fill(Color.white.opacity(0.85)).frame(width: 2, height: CGFloat(targets.count) * 30)
                        .offset(x: x(time) - 1).allowsHitTesting(false)
                }
            }
            .frame(height: CGFloat(targets.count) * 30 + 28)
            HStack(spacing: 14) {
                LegendDot(color: PlanStyle.color(0), text: "Scheduled")
                LegendDot(color: Theme.good.opacity(0.5), text: "In clear sky")
                LegendDot(color: Theme.bad.opacity(0.6), text: "Up, but blocked")
            }.font(.caption)
        }
        .card()
    }

    var hourTicks: [Date] {
        let cal = Calendar.current
        guard var h = cal.nextDate(after: plan.start, matching: DateComponents(minute: 0), matchingPolicy: .nextTime) else { return [] }
        var out = [Date]()
        while h < plan.end { out.append(h); h = h.addingTimeInterval(3600) }
        return out
    }
}

/// Start / watch / stop an unattended run of the plan.
private struct RunPlanCard: View {
    @Environment(AppModel.self) private var model
    let plan: NightPlan?
    let targets: [PlanTarget]

    var body: some View {
        @Bindable var runner = model.runner
        let live = model.live
        HStack(alignment: .top, spacing: 20) {
            controls
            if let img = runner.stackPreview {
                LiveStackPreview(image: img, runner: runner)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    @ViewBuilder var controls: some View {
        @Bindable var runner = model.runner
        let live = model.live
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Run the plan").font(.headline)
                Spacer()
                if runner.isActive, let s = runner.started {
                    Text("Running since \(Fmt.time(s))").font(.caption).foregroundStyle(Theme.muted)
                }
            }
            if runner.isActive {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(runner.activity.isEmpty ? "Working…" : runner.activity)
                }
                Text(framesLine(runner)).font(.callout).foregroundStyle(Theme.muted)
                if let p = runner.plan {
                    Text("The arm closes automatically at \(Fmt.time(p.end)), or when there's nothing left to image.")
                        .font(.caption).foregroundStyle(Theme.muted)
                }
                HStack {
                    Button(role: .destructive) { runner.stopAndClose() } label: { Label("Stop & close arm", systemImage: "stop.fill") }
                        .buttonStyle(.borderedProminent).tint(.red)
                        .disabled(runner.state == .closing)
                    Button("Stop, leave arm open") { runner.stopLeaveOpen() }
                        .disabled(runner.state == .closing)
                }
            } else {
                HStack(spacing: 16) {
                    Stepper(value: $runner.settings.exposure, in: 2...60, step: 1) {
                        Text("Sub length \(Int(runner.settings.exposure)) s")
                    }.fixedSize()
                    Stepper(value: $runner.settings.gain, in: 0...300, step: 10) {
                        Text("Gain \(runner.settings.gain)")
                    }.fixedSize()
                }
                HStack(spacing: 12) {
                    Picker("Filter", selection: $runner.settings.filterMode) {
                        ForEach(PlanRunner.FilterMode.allCases) { Text($0.label).tag($0) }
                    }.fixedSize()
                    if runner.settings.filterMode == .lpThenIR {
                        Stepper(value: $runner.settings.lpHours, in: 0.5...12, step: 0.5) {
                            Text("LP for \(Fmt.duration(runner.settings.lpHours * 3600))")
                        }.fixedSize()
                        if let p = plan {
                            Text("until about \(Fmt.time(max(Date(), p.start).addingTimeInterval(runner.settings.lpHours * 3600)))")
                                .font(.caption).foregroundStyle(Theme.muted)
                        }
                    }
                }
                VStack(alignment: .leading, spacing: 3) {
                    Toggle("Take darks automatically when it gets colder or warmer than my darks", isOn: $runner.settings.autoDarks)
                    Text(darkSummary(runner)).font(.caption).foregroundStyle(Theme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Button { if let plan { runner.start(plan, targets: targets) } } label: {
                        Label("Start tonight's plan", systemImage: "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canStart || (plan?.blocks.isEmpty ?? true))
                    Button("5-minute test") { startTest() }
                        .disabled(!canStart)
                        .help("Images whichever target is clear right now for 5 minutes, then closes the arm.")
                }
                if case .finished(let msg) = runner.state {
                    Text(msg + " · " + framesLine(runner)).font(.callout)
                        .foregroundStyle(msg.contains("COULD NOT") ? .red : Theme.muted)
                }
                if !live.isConnected {
                    Text("Connect on the Live control page first.").font(.caption).foregroundStyle(Theme.muted)
                } else {
                    Text("Frames go into the library under each target, like an import. Keep this Mac awake and on the same Wi-Fi; it closes the arm at the end even if the run is stopped or fails.")
                        .font(.caption).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
                }
            }
            if runner.state != .idle {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(live.log.prefix(8)) { e in
                        Text("\(Fmt.time(e.date))  \(e.text)").font(.caption.monospaced())
                            .foregroundStyle(e.isError ? Color.red : Theme.muted).lineLimit(1)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    func darkSummary(_ r: PlanRunner) -> String {
        let now = model.live.status?.sensorTemperature
        let nowText = now.map { String(format: " Sensor now %.1f °C.", $0) } ?? ""
        guard let range = r.darkRange else {
            return "No darks at gain \(r.settings.gain) yet — it'll shoot \(r.settings.darkFrames) (about \(Int(Double(r.settings.darkFrames) * (r.settings.exposure + 8) / 60) + 1) min) after the first frame." + nowText
        }
        return String(format: "Your gain-%d darks cover %.1f–%.1f °C; it shoots %d more (about %d min, arm stays put) if the sensor goes over 1° outside that.",
                      r.settings.gain, range.lowerBound, range.upperBound, r.settings.darkFrames,
                      Int(Double(r.settings.darkFrames) * (r.settings.exposure + 8) / 60) + 1) + nowText
    }

    var canStart: Bool { model.live.isConnected && model.live.busy == nil && !model.live.surveying && !targets.isEmpty }

    func framesLine(_ r: PlanRunner) -> String {
        if r.framesSaved == 0 { return "No frames saved yet" }
        let per = r.framesByTarget.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")
        let off = r.lastOffset.map { String(format: " · last frame %.2f° from centre", $0) } ?? ""
        return "\(r.framesSaved) frame\(r.framesSaved == 1 ? "" : "s") saved (\(per))" + off
    }

    func startTest() { model.runner.startTest(targets: targets) }
}

/// The quick-look running stack, with a click-to-enlarge sheet.
private struct LiveStackPreview: View {
    let image: CGImage
    let runner: PlanRunner
    @State private var enlarged = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Live stack · \(runner.stackTarget ?? "")").font(.subheadline.weight(.semibold))
            Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fit)
                .frame(width: 300).clipShape(RoundedRectangle(cornerRadius: 6))
                .onTapGesture { enlarged = true }
                .help("Click to enlarge")
            Text(caption).font(.caption).foregroundStyle(Theme.muted)
            Text("Quick look: half-size, uncalibrated, auto-stretched.").font(.caption2).foregroundStyle(Theme.faint)
        }
        .frame(width: 300)
        .sheet(isPresented: $enlarged) {
            VStack(spacing: 0) {
                HStack {
                    Text("Live stack · \(runner.stackTarget ?? "") · \(caption)").font(.headline)
                    Spacer()
                    Button("Done") { enlarged = false }.keyboardShortcut(.defaultAction)
                }.padding(12)
                ZoomableImage(image: runner.stackPreview ?? image, before: nil, split: nil, annotations: [], showAnnotations: false)
            }
            .frame(minWidth: 900, minHeight: 800)
        }
    }

    var caption: String {
        var s = "\(runner.stackFrames) frame\(runner.stackFrames == 1 ? "" : "s") · \(Fmt.duration(runner.stackSeconds))"
        if runner.stackRejected > 0 { s += " · \(runner.stackRejected) not aligned" }
        return s
    }
}

// MARK: Panorama

/// The last sweep stitched into one picture (azimuth across, altitude up), with the sky map laid over it.
/// Painting here edits the same map as the all-sky chart, but you can see exactly which branch you're on.
struct SkyPanoramaEditor: View {
    let image: CGImage
    let map: HorizonMap?
    let paint: AllSkyChart.Paint
    @Binding var hover: AltAz?
    var onEdit: (HorizonMap) -> Void
    var onPaintEnded: () -> Void

    @State private var overlay: CGImage?
    @State private var showOverlay = true
    @State private var brush = 1.5

    static let aspect = CGFloat(SkyPanorama.width) / CGFloat(SkyPanorama.height)
    var night: Bool { Theme.palette.id == "night" }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            GeometryReader { geo in
                let W = geo.size.width, H = geo.size.height
                ZStack(alignment: .topLeading) {
                    Image(decorative: image, scale: 1).resizable()
                        .grayscale(night ? 1 : 0).colorMultiply(night ? Color(red: 1, green: 0.2, blue: 0.2) : .white)
                        .frame(width: W, height: H)
                    if showOverlay, let overlay {
                        // The map spans altitude 90…0°, the top 90 % of the picture (which reaches down to −10°).
                        Image(decorative: overlay, scale: 1).resizable().interpolation(.none)
                            .frame(width: W, height: H * CGFloat(90 / (SkyPanorama.altMax - SkyPanorama.altMin)))
                    }
                    Canvas { ctx, size in grid(ctx, size) }.allowsHitTesting(false)
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { g in paintAt(g.location, W, H) }
                    .onEnded { _ in if paint != .off { onPaintEnded() } })
                .onContinuousHover { phase in
                    if case .active(let p) = phase { hover = Self.altAz(p, W, H) } else { hover = nil }
                }
            }
            .aspectRatio(Self.aspect, contentMode: .fit)
            HStack(spacing: 16) {
                Toggle("Show map", isOn: $showOverlay).toggleStyle(.checkbox)
                if paint != .off {
                    HStack(spacing: 6) {
                        Text("Brush").foregroundStyle(Theme.muted)
                        Slider(value: $brush, in: 0.5...5).frame(width: 120)
                        Text(String(format: "%.1f°", brush)).monospacedDigit().foregroundStyle(Theme.muted)
                    }
                }
                Spacer()
                if let hover {
                    Text(String(format: "alt %.1f°  az %.1f° %@", hover.alt, hover.az, Astro.compass(hover.az)))
                        .monospacedDigit().foregroundStyle(Theme.muted)
                }
            }
            .font(.caption)
        }
        .task(id: [map?.cells.hashValue ?? 0, night ? 1 : 0]) { await renderOverlay() }
    }

    static func altAz(_ p: CGPoint, _ W: Double, _ H: Double) -> AltAz {
        AltAz(alt: SkyPanorama.altMax - p.y / H * (SkyPanorama.altMax - SkyPanorama.altMin), az: Astro.norm360(p.x / W * 360))
    }

    func paintAt(_ p: CGPoint, _ W: Double, _ H: Double) {
        guard paint != .off, var m = map else { return }
        let h = Self.altAz(p, W, H)
        guard h.alt >= 0 else { return }
        m.paint(alt: h.alt, az: h.az, radius: brush, clear: paint == .clear)
        onEdit(m)
    }

    func grid(_ ctx: GraphicsContext, _ size: CGSize) {
        let span = SkyPanorama.altMax - SkyPanorama.altMin
        let line = night ? Color.red.opacity(0.35) : Color.white.opacity(0.25)
        let text = night ? Color.red.opacity(0.8) : Color.white.opacity(0.8)
        for alt in [0.0, 30, 60] {
            let y = (SkyPanorama.altMax - alt) / span * size.height
            var p = Path(); p.move(to: CGPoint(x: 0, y: y)); p.addLine(to: CGPoint(x: size.width, y: y))
            ctx.stroke(p, with: .color(line), style: StrokeStyle(lineWidth: alt == 0 ? 1 : 0.5, dash: alt == 0 ? [] : [4, 4]))
            ctx.draw(Text("\(Int(alt))°").font(.caption2).foregroundStyle(text), at: CGPoint(x: 4, y: y - 7), anchor: .leading)
        }
        for (az, name) in [(0.0, "N"), (90, "E"), (180, "S"), (270, "W")] {
            let x = az / 360 * size.width
            ctx.draw(Text(name).font(.caption.weight(.semibold)).foregroundStyle(text), at: CGPoint(x: x + 4, y: 4), anchor: .topLeading)
        }
    }

    func renderOverlay() async {
        guard let map else { overlay = nil; return }
        let night = self.night
        overlay = await Task.detached(priority: .userInitiated) { Self.overlayImage(map, night: night) }.value
    }

    /// One pixel per map cell, top row = 90°: blocked tinted, clear left transparent, unknown greyed.
    nonisolated static func overlayImage(_ map: HorizonMap, night: Bool) -> CGImage? {
        let W = map.nAz, H = map.nAlt
        var px = [UInt8](repeating: 0, count: W * H * 4)
        let blocked: (Double, Double, Double) = night ? (0.9, 0.0, 0.0) : (1.0, 0.32, 0.22)
        for row in 0..<H {
            let ia = H - 1 - row
            for iz in 0..<W {
                let v = map.cells[ia * W + iz], o = (row * W + iz) * 4
                if v == HorizonMap.unknown {
                    px[o] = 40; px[o + 1] = 40; px[o + 2] = 40; px[o + 3] = 110
                } else {
                    let a = 1 - Double(v) / 254          // blockedness
                    let alpha = 0.55 * a
                    px[o] = UInt8(255 * blocked.0 * alpha); px[o + 1] = UInt8(255 * blocked.1 * alpha)
                    px[o + 2] = UInt8(255 * blocked.2 * alpha); px[o + 3] = UInt8(255 * alpha)
                }
            }
        }
        guard let prov = CGDataProvider(data: Data(px) as CFData) else { return nil }
        return CGImage(width: W, height: H, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: W * 4, space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: prov,
                       decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}
