import SwiftUI
import StudioCore

/// Plan mode: tonight's sky from *this* spot. What's worth imaging, when each thing is in clear sky past the
/// trees and roofs, a schedule that fills the night, framing and mosaics, and the run itself.
struct SkyPlanView: View {
    @Environment(AppModel.self) private var model
    // The plan itself lives on the app model (`PlanModel`), so the agent server sees and edits the same plan.
    var planner: PlanModel { model.planner }
    var bp: Bindable<PlanModel> { Bindable(model.planner) }
    var targets: [PlanTarget] { planner.targets }
    var autoFill: Bool { planner.autoFill }
    var skipped: Set<String> { planner.skipped }
    var picks: [AutoPlanner.Pick] { planner.picks }
    var plan: NightPlan? { planner.plan }
    var tonight: Tonight? { planner.tonight }
    var computing: Bool { planner.computing }
    var time: Date { get { planner.time } nonmutating set { planner.time = newValue } }
    var selected: String? { get { planner.selected } nonmutating set { planner.selected = newValue } }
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
    var activeTargets: [PlanTarget] { planner.activeTargets }
    var site: Site? { planner.site }

    var body: some View {
        let live = model.live
        ScrollViewReader { scroller in
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                if let site, let p = plan {
                    NightBar(start: p.start, end: p.end, site: site, blocks: p.blocks, colorFor: color(of:), time: bp.time, selected: bp.selected)
                        .padding(.horizontal, 16).padding(.vertical, 12)
                        .background(RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous).fill(Theme.card))
                        .overlay(RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous).stroke(Theme.stroke))
                }
                if site == nil {
                    VStack(spacing: 0) {
                        EmptyState(icon: "location.slash", title: "Where's the scope?",
                                   message: "Plan mode needs your location. Connect to the Seestar once on Live control (it knows where it is), or type your location in Settings.")
                        SettingsLink { Text("Set location in Settings…") }.padding(.bottom, 28)
                    }
                    .frame(height: 300).card()
                } else {
                    HStack(alignment: .top, spacing: 18) {
                        chartCard
                        rightColumn
                    }
                    .frame(height: 680)
                }
                if let p = model.runner.isActive ? model.runner.plan : plan, !p.blocks.isEmpty {
                    ScheduleCard(plan: p, targets: activeTargets, colorFor: color(of:), time: bp.time, selected: bp.selected,
                                 editable: !model.runner.isActive,
                                 onSlot: { n, a, b, keep in planner.changeSlot(n, from: a, to: b, keepPlanned: keep) },
                                 onClear: planner.clearSlots)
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
        .task(id: PlanKey(mapStamp: live.horizon?.cells.hashValue ?? 0, site: site)) { await planner.refreshIfNeeded() }
        .task(id: live.horizon?.cells.hashValue ?? 0) { await mapStats() }
        .onAppear {
            if live.horizon == nil { skyOpen = true }
            if UserDefaults.standard.string(forKey: "planTab") == "plan" { tab = .plan }      // testing hook
        }
    }

    /// The sky map and location: when either changes, replan.
    struct PlanKey: Equatable { var mapStamp: Int; var site: Site? }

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

    func plannedTarget(for o: TonightObject) -> PlanTarget? { planner.plannedTarget(for: o) }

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
                ObjectInspector(item: item, plan: plan, tonight: tonight, site: site, time: bp.time, profile: profile,
                                onClose: { selected = nil },
                                onAdd: { add(item) },
                                onRemove: { remove(item.name) },
                                onSkip: autoFill && item.suggestion != nil && item.pick == nil ? { skip(item.name); selected = nil } : nil,
                                onFraming: { setFraming(item, $0) },
                                onSlot: { a, b, keep in planner.changeSlot(item.name, from: a, to: b, keepPlanned: keep) },
                                onClearSlots: { planner.clearSlots(item.name) },
                                onSegments: { planner.setExposureSegments(item.name, $0) },
                                onFilter: { planner.setFilter(item.name, filter: $0) },
                                onFilterSplit: { planner.setFilterSplit(item.name, lpMinutes: $0, irMinutes: $1) })
                    .id(item.name)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            } else {
                Picker("", selection: $tab) {
                    Text("Discover").tag(Tab.discover)
                    Text(activeTargets.isEmpty ? "Plan" : "Plan · \(activeTargets.count)").tag(Tab.plan)
                }
                .pickerStyle(.segmented).labelsHidden()
                if tab == .discover {
                    DiscoverPanel(tonight: tonight, time: time, selected: bp.selected, group: $group,
                                  isPlanned: { plannedTarget(for: $0) != nil },
                                  colorFor: { o in plannedTarget(for: o).map { color(of: $0.name) } },
                                  onAdd: { o in planner.add(name: o.name, coord: o.coord, filter: o.filter) },
                                  onAddName: addName)
                } else {
                    PlanPanel(entries: entries, plan: plan, autoFill: bp.autoFill, variety: bp.variety, avoidMoon: bp.avoidMoon,
                              selected: bp.selected, skippedCount: skipped.count,
                              onRemove: remove, onKeep: planner.keep, onSkip: planner.skip,
                              onWant: { n, m in planner.setWanted(n, minutes: m) },
                              onResetSkipped: { planner.skipped = [] },
                              onKeepAll: planner.keepAll)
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
        if let s = item.suggestion { planner.keep(s.target.name); return }
        planner.add(name: item.name, coord: item.coord,
                    filter: item.info?.filter ?? Catalogs.shared.resolve(item.name).map(AutoPlanner.preferredFilter(for:)))
    }

    func remove(_ name: String) { planner.remove(name) }
    func skip(_ name: String) { planner.skip(name) }

    func setFraming(_ item: InspectedObject, _ f: Framing?) {
        planner.setFraming(name: item.name, coord: item.coord, filter: item.info?.filter, f)
    }

    func addName(_ name: String) {
        guard !name.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        if planner.addName(name, library: model.targets) == nil {
            model.errorMessage = "Couldn't find “\(name)” in the catalogue or your library."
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
                if let why = live.surveyEnded {
                    Text(why).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    if let dir = live.unfinishedSurvey {
                        Button { live.startSurvey(resume: true) } label: { Label("Continue survey", systemImage: "play.fill") }
                            .buttonStyle(.borderedProminent)
                            .disabled(!live.isConnected || live.busy != nil)
                            .help("Shoots only the pointings \(dir.lastPathComponent) is missing, keeping the frames it has. Only if the scope hasn't been moved since.")
                    }
                    let remap = Button { live.startSurvey() } label: { Label(live.horizon == nil ? "Map my sky" : "Re-map my sky", systemImage: "camera.metering.matrix") }
                        .disabled(!live.isConnected || live.busy != nil)
                    if live.unfinishedSurvey == nil { remap.buttonStyle(.borderedProminent) } else { remap.buttonStyle(.bordered) }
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

struct LegendDot: View {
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
                    Stepper {
                        Text("Sub length \(Int(runner.settings.exposure)) s")
                    } onIncrement: {
                        runner.settings.exposure = SubLength.step(runner.settings.exposure, up: true, in: 2...SubLength.maxSeconds)
                    } onDecrement: {
                        runner.settings.exposure = SubLength.step(runner.settings.exposure, up: false, in: 2...SubLength.maxSeconds)
                    }.fixedSize()
                    Stepper(value: $runner.settings.gain, in: 0...300, step: 10) {
                        Text("Gain \(runner.settings.gain)")
                    }.fixedSize()
                    if !ownSubLengths.isEmpty {
                        Text(ownSubLengths).font(.caption).foregroundStyle(Theme.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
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
            return "No darks at gain \(r.settings.gain) yet — it'll shoot \(r.darkCount) (about \(Int(Double(r.darkCount) * (r.settings.exposure + 8) / 60) + 1) min) after the first frame." + nowText
        }
        return String(format: "Your gain-%d darks cover %.1f–%.1f °C; it shoots %d more (about %d min, arm stays put) if the sensor goes over 1° outside that.",
                      r.settings.gain, range.lowerBound, range.upperBound, r.darkCount,
                      Int(Double(r.darkCount) * (r.settings.exposure + 8) / 60) + 1) + nowText
    }

    var canStart: Bool { model.live.isConnected && model.live.busy == nil && !model.live.surveying && !targets.isEmpty }

    /// Targets with their own sub lengths: the stepper above is the default for everything else.
    var ownSubLengths: String {
        let own = targets.filter(\.hasExposureSegments)
        guard !own.isEmpty else { return "" }
        let list = own.map { t in
            let secs = (t.exposureSegments ?? []).map { "\(Int($0.seconds))" }.joined(separator: " → ")
            return "\(t.name) keeps its own (\(secs) s)"
        }.joined(separator: "; ")
        return "\(list). This is the length for everything else."
    }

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
