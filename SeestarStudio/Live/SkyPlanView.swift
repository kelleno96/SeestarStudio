import SwiftUI
import StudioCore

/// The yard's sky map (what the scope can actually see) and tonight's obstruction-aware plan.
struct SkyPlanView: View {
    @Environment(AppModel.self) private var model
    @State private var targets: [PlanTarget] = PlanStore.load()
    /// Auto mode: the app picks good-looking targets that stay in clear sky, and fills the night with them.
    @State private var autoMode = UserDefaults.standard.object(forKey: "planAuto") as? Bool ?? true
    @State private var variety = AutoPlanner.Variety(rawValue: UserDefaults.standard.string(forKey: "planVariety") ?? "") ?? .balanced
    @State private var picks: [AutoPlanner.Pick] = []
    /// What the chart, timeline and runner work from: the auto picks or your own list.
    var activeTargets: [PlanTarget] { autoMode ? picks.map(\.target) : targets }
    @State private var plan: NightPlan?
    @State private var paint: AllSkyChart.Paint = .off
    @State private var query = ""
    @State private var time = Date()
    @State private var selected: String?
    @State private var hover: AltAz?
    @State private var playing = false
    @State private var avoidMoon = UserDefaults.standard.bool(forKey: "planAvoidMoon")

    var site: Site? { model.live.status?.site ?? model.live.horizon?.site }

    var body: some View {
        let live = model.live
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("Sky map & plan").font(.largeTitle.weight(.bold))
                HStack(alignment: .top, spacing: 20) {
                    VStack(alignment: .leading, spacing: 10) {
                        AllSkyChart(map: live.horizon, plan: plan, targets: activeTargets, time: time, selected: selected,
                                    scope: live.status, paint: paint, hover: $hover) { edited in
                            live.horizon = edited
                        } onPaintEnded: {
                            live.saveHorizon()
                        } onPick: { name, t in
                            selected = name
                            if let t { time = t }
                        }
                        .frame(width: 560, height: 560)
                        .overlay(alignment: .bottomLeading) { hoverReadout }
                        legend
                        if let plan { timeControls(plan) }
                        if let plan, let sel = selected, let t = activeTargets.first(where: { $0.name == sel }) {
                            SelectedTargetInfo(target: t, plan: plan, time: time, horizon: live.horizon) { selected = nil }
                        }
                    }
                    .frame(width: 560)
                    .card()
                    VStack(spacing: 20) {
                        surveyCard
                        targetsCard
                    }
                    .frame(minWidth: 300, maxWidth: .infinity)
                }
                if let pano = live.panorama {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("Panorama").font(.headline)
                            Spacer()
                            Text(paint == .off ? "Pick Paint clear / Paint blocked to fix the map right on the picture."
                                               : "Drag over the picture to paint. Painted areas survive re-mapping.")
                                .font(.caption).foregroundStyle(Theme.muted)
                        }
                        SkyPanoramaEditor(image: pano, map: live.horizon, paint: paint, hover: $hover) { edited in
                            live.horizon = edited
                        } onPaintEnded: {
                            live.saveHorizon()
                        }
                    }
                    .card()
                }
                RunPlanCard(plan: plan, targets: activeTargets)
                if let plan = model.runner.isActive ? model.runner.plan : plan {
                    TimelineCard(plan: plan, targets: activeTargets, time: $time, selected: $selected)
                }
            }
            .padding(28)
        }
        .task(id: PlanKey(targets: targets, mapStamp: live.horizon?.cells.hashValue ?? 0, site: site, avoidMoon: avoidMoon,
                          auto: autoMode, variety: variety)) { await replan() }
        .onChange(of: targets) { PlanStore.save(targets) }
        .onChange(of: autoMode) { UserDefaults.standard.set(autoMode, forKey: "planAuto") }
        .onChange(of: variety) { UserDefaults.standard.set(variety.rawValue, forKey: "planVariety") }
        .onChange(of: avoidMoon) { UserDefaults.standard.set(avoidMoon, forKey: "planAvoidMoon") }
    }

    struct PlanKey: Equatable {
        var targets: [PlanTarget]; var mapStamp: Int; var site: Site?; var avoidMoon: Bool
        var auto: Bool; var variety: AutoPlanner.Variety
    }

    func replan() async {
        guard let site else { plan = nil; return }
        let t = targets, map = model.live.horizon, auto = autoMode, v = variety
        var o = NightPlanner.Options(); o.avoidMoon = avoidMoon
        let (p, pk) = await Task.detached(priority: .userInitiated) { () -> (NightPlan, [AutoPlanner.Pick]) in
            if auto {
                let r = AutoPlanner.plan(site: site, horizon: map, options: o, variety: v)
                return (r.plan, r.picks)
            }
            return (NightPlanner.plan(targets: t, site: site, horizon: map, options: o), [])
        }.value
        plan = p; picks = pk
        if time < p.start || time > p.end { time = Date() >= p.start && Date() <= p.end ? Date() : p.start }
        // Testing hooks: `-planSelect "M 42" -planHour 1.5` (hours after the plan starts)
        if let sel = UserDefaults.standard.string(forKey: "planSelect"), selected == nil { selected = sel }
        let hr = UserDefaults.standard.double(forKey: "planHour")
        if hr > 0 { time = p.start.addingTimeInterval(hr * 3600) }
    }

    var hoverReadout: some View {
        Group {
            if let h = hover, h.alt >= 0 {
                let c = model.live.horizon?.clear(alt: h.alt, az: h.az)
                Text(String(format: "Alt %.0f°  Az %.0f° %@  ·  %@", h.alt, h.az, Astro.compass(h.az),
                            c == nil ? "not surveyed" : (c! >= 0.5 ? "clear" : "blocked")))
                    .font(.caption.monospacedDigit()).padding(.horizontal, 8).padding(.vertical, 4)
                    .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 5))
                    .padding(6)
            }
        }
    }

    func timeControls(_ plan: NightPlan) -> some View {
        HStack(spacing: 10) {
            Button { playing.toggle() } label: { Image(systemName: playing ? "pause.fill" : "play.fill").frame(width: 16) }
                .help("Play the night")
            Slider(value: Binding(get: { time.timeIntervalSince(plan.start) },
                                  set: { time = plan.start.addingTimeInterval($0) }),
                   in: 0...max(60, plan.end.timeIntervalSince(plan.start)))
            Text(Fmt.time(time)).font(.callout.monospacedDigit()).frame(width: 52, alignment: .trailing)
            Button("Now") { time = min(max(Date(), plan.start), plan.end) }
        }
        .task(id: playing) {
            guard playing else { return }
            if time >= plan.end.addingTimeInterval(-60) { time = plan.start }
            while playing && !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(40))
                time = time.addingTimeInterval(120)
                if time >= plan.end { time = plan.end; playing = false }
            }
        }
    }

    var legend: some View {
        HStack(spacing: 14) {
            LegendDot(color: AllSkyChart.clearColor, text: "Clear")
            LegendDot(color: AllSkyChart.blockedColor, text: "Blocked")
            LegendDot(color: AllSkyChart.unknownColor, text: "Not surveyed")
            Spacer()
            Text("Looking up · N at top, E on the left").font(.caption).foregroundStyle(Theme.faint)
        }.font(.caption)
    }

    // MARK: Survey

    var surveyCard: some View {
        let live = model.live
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Sky map").font(.headline)
                Spacer()
                if let m = live.horizon {
                    Text(String(format: "%.0f%% surveyed · %@", m.coverage * 100, Fmt.shortDate(m.created)))
                        .font(.caption).foregroundStyle(Theme.muted)
                }
            }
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
            Picker("Edit", selection: $paint) {
                Text("View").tag(AllSkyChart.Paint.off)
                Text("Paint clear").tag(AllSkyChart.Paint.clear)
                Text("Paint blocked").tag(AllSkyChart.Paint.blocked)
            }
            .pickerStyle(.segmented).labelsHidden()
            .disabled(live.horizon == nil)
            if paint != .off {
                Text("Drag on the chart to fix anything the survey got wrong. Painted areas survive re-mapping.")
                    .font(.caption).foregroundStyle(Theme.muted)
            }
            if !live.isConnected && live.horizon == nil {
                Text("Connect on the Live control page to survey.").font(.caption).foregroundStyle(Theme.muted)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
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

    // MARK: Targets

    var targetsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Tonight's targets").font(.headline)
                Spacer()
                Picker("Mode", selection: $autoMode) {
                    Text("Auto").tag(true)
                    Text("My list").tag(false)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            if autoMode { autoSection } else { manualSection }
            Toggle("Keep clear of the Moon", isOn: $avoidMoon)
                .help("Skip a target while the Moon is within 30° of it and more than 40 % lit — the bright sky washes out faint targets.")
            if avoidMoon {
                Text("Targets within 30° of a Moon brighter than 40 % are treated as blocked until it moves away.")
                    .font(.caption).foregroundStyle(Theme.muted)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    /// The app's own picks: good-looking on a Seestar, in clear sky for long stretches, filling the night.
    @ViewBuilder var autoSection: some View {
        Picker("Share the night", selection: $variety) {
            ForEach(AutoPlanner.Variety.allCases) { Text($0.label).tag($0) }
        }
        .pickerStyle(.segmented)
        Text(varietyBlurb)
        .font(.caption).foregroundStyle(Theme.muted)
        if model.live.horizon == nil {
            Text("No sky map yet — picks assume a clear horizon above 25°. Map your sky first for picks that dodge your trees.")
                .font(.caption).foregroundStyle(Theme.warm).fixedSize(horizontal: false, vertical: true)
        }
        if picks.isEmpty {
            Text("Nothing good stays in clear sky long enough tonight.").font(.caption).foregroundStyle(Theme.muted)
        }
        ForEach(picks) { p in
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline) {
                    Circle().fill(selected == p.target.name ? Theme.accent : Color.clear).frame(width: 7, height: 7)
                    Text(p.title).font(.callout.weight(.medium)).lineLimit(1)
                    Spacer()
                    if let f = p.target.filter {
                        Text(f == "LP" ? "LP" : "IR-cut").font(.caption2.weight(.semibold))
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(RoundedRectangle(cornerRadius: 4).stroke(Theme.faint))
                            .foregroundStyle(Theme.muted)
                    }
                    Text(Fmt.duration(p.minutes * 60)).font(.caption.monospacedDigit()).foregroundStyle(Theme.muted)
                }
                Text([p.kind, windowText(p.target.name)].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(Theme.muted).padding(.leading, 15)
                if !p.why.isEmpty {
                    Text(p.why).font(.caption2).foregroundStyle(Theme.faint).padding(.leading, 15)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { selected = selected == p.target.name ? nil : p.target.name }
        }
        if !picks.isEmpty {
            Button("Copy to my list") {
                targets = picks.map(\.target)
                autoMode = false
            }
            .help("Switch to your own list, starting from these picks.")
        }
    }

    var varietyBlurb: String {
        switch variety {
        case .deep: "A few targets, hours each — the deepest pictures."
        case .balanced: "Four or five targets, two to three hours each."
        case .many: "Lots of targets, about an hour and a half each."
        }
    }

    /// "21:10–02:40" for a target's scheduled blocks.
    func windowText(_ name: String) -> String {
        guard let plan else { return "" }
        let b = plan.blocks.filter { $0.target == name }
        guard let first = b.first, let last = b.last else { return "" }
        return "\(Fmt.time(first.start))–\(Fmt.time(last.end))"
    }

    @ViewBuilder var manualSection: some View {
            HStack {
                TextField("Add a target: M 31, NGC 7000…", text: $query).textFieldStyle(.roundedBorder)
                    .onSubmit(addQuery)
                Menu {
                    ForEach(model.targets.filter { $0.ra != nil }) { t in Button(t.name) { add(t.name) } }
                } label: { Image(systemName: "list.bullet") }
                .menuStyle(.borderlessButton).fixedSize()
                Button("Add", action: addQuery).disabled(query.isEmpty)
            }
            if targets.isEmpty {
                Text("Add a few targets and the plan fills the night with whichever one is in clear sky.")
                    .font(.caption).foregroundStyle(Theme.muted)
            }
            ForEach($targets) { $t in
                HStack {
                    Circle().fill(selected == t.name ? Theme.accent : Color.clear).frame(width: 7, height: 7)
                    Text(t.name).font(.callout.weight(.medium))
                        .onTapGesture { selected = selected == t.name ? nil : t.name }
                    if let plan {
                        let w = plan.windows(t.name)
                        let mins = w.reduce(0) { $0 + $1.1.timeIntervalSince($1.0) } / 60
                        Text(mins > 0 ? "clear \(Fmt.duration(mins * 60)) tonight" : "never clear tonight")
                            .font(.caption).foregroundStyle(mins > 0 ? Theme.muted : Theme.bad)
                    }
                    Spacer()
                    Stepper(value: $t.wantedMinutes, in: 30...600, step: 30) {
                        Text("want \(Fmt.duration(t.wantedMinutes * 60))").font(.caption.monospacedDigit())
                    }.fixedSize()
                    Button { targets.removeAll { $0.name == t.name } } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(Theme.faint)
                }
            }
    }

    func addQuery() { add(query); query = "" }

    func add(_ name: String) {
        let q = name.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty, !targets.contains(where: { $0.name.caseInsensitiveCompare(q) == .orderedSame }) else { return }
        if let t = model.targets.first(where: { $0.name.caseInsensitiveCompare(q) == .orderedSame }), let ra = t.ra, let dec = t.dec {
            targets.append(PlanTarget(name: t.name, coord: SkyCoord(ra: ra, dec: dec)))
        } else if let o = Catalogs.shared.resolve(q) {
            targets.append(PlanTarget(name: o.displayName, coord: o.coord, filter: AutoPlanner.preferredFilter(for: o)))
        } else {
            model.errorMessage = "Couldn't find “\(q)” in the catalogue or your library."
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

// MARK: All-sky chart

struct AllSkyChart: View {
    enum Paint: Hashable { case off, clear, blocked }
    static var clearColor: Color { Color(red: Theme.palette.chartClear.0, green: Theme.palette.chartClear.1, blue: Theme.palette.chartClear.2) }
    static var blockedColor: Color { Color(red: Theme.palette.chartBlocked.0, green: Theme.palette.chartBlocked.1, blue: Theme.palette.chartBlocked.2) }
    static var unknownColor: Color { Color(red: Theme.palette.chartUnknown.0, green: Theme.palette.chartUnknown.1, blue: Theme.palette.chartUnknown.2) }

    let map: HorizonMap?
    let plan: NightPlan?
    let targets: [PlanTarget]
    let time: Date
    let selected: String?
    let scope: RigStatus?
    let paint: Paint
    @Binding var hover: AltAz?
    var onEdit: (HorizonMap) -> Void
    var onPaintEnded: () -> Void
    var onPick: (String?, Date?) -> Void

    @State private var image: CGImage?

    /// One target's track across the night, sampled every `plan.step`.
    struct Track { var name: String; var points: [(date: Date, h: AltAz, clear: Bool)] }

    var tracks: [Track] {
        guard let plan else { return [] }
        let times = plan.times
        return targets.map { t in
            let vis = plan.visibility[t.name] ?? []
            return Track(name: t.name, points: times.enumerated().map { i, d in
                (d, Astro.altAz(t.coord, site: plan.site, date: d), i < vis.count ? vis[i] >= plan.minClear : false)
            })
        }
    }

    var body: some View {
        GeometryReader { geo in
            let size = min(geo.size.width, geo.size.height)
            let R = size / 2 - 24, c = CGPoint(x: geo.size.width / 2, y: geo.size.height / 2)
            let tracks = self.tracks
            ZStack {
                if let image {
                    Image(decorative: image, scale: 1).resizable().frame(width: 2 * R, height: 2 * R).position(c)
                } else {
                    Circle().fill(Self.unknownColor).frame(width: 2 * R, height: 2 * R).position(c)
                }
                Canvas { ctx, _ in draw(ctx, c: c, R: R, tracks: tracks) }
                    .allowsHitTesting(false)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { g in if paint != .off { paintAt(g.location, c: c, R: R) } }
                .onEnded { g in
                    if paint != .off { onPaintEnded(); return }
                    if hypot(g.translation.width, g.translation.height) < 4 { pick(g.location, c: c, R: R, tracks: tracks) }
                })
            .onContinuousHover { phase in
                if case .active(let p) = phase { hover = Self.altAz(p, c: c, R: R) } else { hover = nil }
            }
        }
        .task(id: map?.cells.hashValue) { await render() }
    }

    // MARK: Drawing

    func draw(_ ctx: GraphicsContext, c: CGPoint, R: Double, tracks: [Track]) {
        func pt(_ h: AltAz) -> CGPoint { Self.point(alt: h.alt, az: h.az, c: c, R: R) }
        let faint = Color.white.opacity(0.16)

        // Altitude rings: horizon, the 15° imaging floor (dashed), 30°, 60°.
        for a in [0.0, 15, 30, 60] {
            let r = R * (1 - a / 90)
            let ring = Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r))
            if a == 15 { ctx.stroke(ring, with: .color(.white.opacity(0.22)), style: StrokeStyle(lineWidth: 1, dash: [3, 4])) }
            else { ctx.stroke(ring, with: .color(a == 0 ? .white.opacity(0.5) : faint), lineWidth: 1) }
            if a > 0 {
                ctx.draw(Text("\(Int(a))°").font(.system(size: 9)).foregroundStyle(.white.opacity(0.45)),
                         at: pt(AltAz(alt: a, az: 202)) + CGPoint(x: 0, y: -6))
            }
        }
        // Azimuth ticks every 10°, labels every 30°.
        for az in stride(from: 0.0, to: 360, by: 10) {
            let major = az.truncatingRemainder(dividingBy: 30) == 0
            var p = Path(); p.move(to: pt(AltAz(alt: 0, az: az))); p.addLine(to: pt(AltAz(alt: major ? -3 : -1.6, az: az)))
            ctx.stroke(p, with: .color(.white.opacity(0.45)), lineWidth: 1)
            if major && az.truncatingRemainder(dividingBy: 90) != 0 {
                ctx.draw(Text("\(Int(az))").font(.system(size: 9)).foregroundStyle(.white.opacity(0.45)), at: pt(AltAz(alt: -7, az: az)))
            }
        }
        for (label, az) in [("N", 0.0), ("E", 90), ("S", 180), ("W", 270)] {
            ctx.draw(Text(label).font(.caption.weight(.bold)).foregroundStyle(.white.opacity(0.85)), at: pt(AltAz(alt: -7, az: az)))
        }
        guard let plan else { return }

        // Paths. Unselected ones are dimmed when something is selected.
        let cal = Calendar.current
        for tr in tracks {
            let isSel = tr.name == selected
            let dim = selected != nil && !isSel
            // Scheduled stretches underneath, as a wide soft band.
            for b in plan.blocks where b.target == tr.name {
                var band = Path(), started = false
                for q in tr.points where q.date >= b.start && q.date <= b.end && q.h.alt > 0 {
                    if started { band.addLine(to: pt(q.h)) } else { band.move(to: pt(q.h)); started = true }
                }
                ctx.stroke(band, with: .color(Theme.accent.opacity(dim ? 0.12 : 0.3)), style: StrokeStyle(lineWidth: isSel ? 12 : 9, lineCap: .round))
            }
            var last: (CGPoint, Bool)? = nil
            for q in tr.points {
                guard q.h.alt > 0 else { last = nil; continue }
                let p = pt(q.h), ok = q.clear && q.h.alt >= 15
                if let (lp, lok) = last {
                    var seg = Path(); seg.move(to: lp); seg.addLine(to: p)
                    let col = lok && ok ? Theme.good : Theme.bad
                    ctx.stroke(seg, with: .color(col.opacity(dim ? 0.3 : 1)), style: StrokeStyle(lineWidth: isSel ? 3.5 : 2.5, lineCap: .round))
                }
                last = (p, ok)
            }
            // Hour marks along the path; labelled on the selected one.
            for q in tr.points where q.h.alt > 0 && cal.component(.minute, from: q.date) < Int(plan.step / 60) {
                let p = pt(q.h)
                ctx.fill(Path(ellipseIn: CGRect(x: p.x - 2, y: p.y - 2, width: 4, height: 4)), with: .color(.white.opacity(dim ? 0.2 : 0.7)))
                if isSel {
                    ctx.draw(Text(Self.hourLabel(q.date)).font(.system(size: 9, weight: .medium)).foregroundStyle(.white.opacity(0.85)),
                             at: p + CGPoint(x: 0, y: 9))
                }
            }
        }

        // The Moon at the chosen time.
        let mh = Astro.altAz(Astro.moon(time), site: plan.site, date: time)
        if mh.alt > 0 {
            let p = pt(mh), lit = Astro.moonIllumination(time)
            ctx.fill(Path(ellipseIn: CGRect(x: p.x - 8, y: p.y - 8, width: 16, height: 16)), with: .color(Color(white: 0.85).opacity(0.35 + 0.6 * lit)))
            ctx.draw(Text("Moon \(Int((lit * 100).rounded()))%").font(.caption2).foregroundStyle(.white.opacity(0.8)), at: p + CGPoint(x: 0, y: 15))
        }

        // Every target where it is at the chosen time.
        for tr in tracks {
            guard let q = Self.sample(tr, at: time), q.h.alt > -2 else { continue }
            let p = pt(AltAz(alt: max(0, q.h.alt), az: q.h.az))
            let isSel = tr.name == selected
            let col: Color = q.h.alt < 15 ? Color(white: 0.6) : (q.clear ? Theme.good : Theme.bad)
            let r: Double = isSel ? 7 : 5.5
            ctx.fill(Path(ellipseIn: CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r)), with: .color(col))
            ctx.stroke(Path(ellipseIn: CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r)), with: .color(.white.opacity(isSel ? 1 : 0.7)), lineWidth: isSel ? 2 : 1)
            ctx.draw(Text(tr.name).font(.caption.weight(isSel ? .bold : .semibold)).foregroundStyle(.white), at: p + CGPoint(x: 0, y: -14))
        }

        if let s = scope, !s.armClosed, let alt = s.altitude, let az = s.azimuth {
            let p = pt(AltAz(alt: alt, az: az))
            ctx.stroke(Path(ellipseIn: CGRect(x: p.x - 9, y: p.y - 9, width: 18, height: 18)), with: .color(Theme.accent), lineWidth: 2)
            var cross = Path()
            cross.move(to: p + CGPoint(x: -13, y: 0)); cross.addLine(to: p + CGPoint(x: -9, y: 0))
            cross.move(to: p + CGPoint(x: 9, y: 0)); cross.addLine(to: p + CGPoint(x: 13, y: 0))
            ctx.stroke(cross, with: .color(Theme.accent), lineWidth: 2)
        }
    }

    static func hourLabel(_ d: Date) -> String {
        let f = DateFormatter(); f.dateFormat = "ha"; f.amSymbol = "a"; f.pmSymbol = "p"
        return f.string(from: d)
    }

    /// The track point nearest a moment.
    static func sample(_ tr: Track, at t: Date) -> (date: Date, h: AltAz, clear: Bool)? {
        tr.points.min { abs($0.date.timeIntervalSince(t)) < abs($1.date.timeIntervalSince(t)) }
    }

    /// Click: select the nearest target marker or path point (and jump to that moment on a path).
    func pick(_ loc: CGPoint, c: CGPoint, R: Double, tracks: [Track]) {
        var best: (String, Date?, Double)? = nil
        for tr in tracks {
            if let q = Self.sample(tr, at: time), q.h.alt > 0 {
                let d = hypot(Self.point(alt: q.h.alt, az: q.h.az, c: c, R: R).x - loc.x, Self.point(alt: q.h.alt, az: q.h.az, c: c, R: R).y - loc.y)
                if d < 14, d < (best?.2 ?? .infinity) { best = (tr.name, nil, d) }
            }
        }
        if best == nil {
            for tr in tracks {
                for q in tr.points where q.h.alt > 0 {
                    let p = Self.point(alt: q.h.alt, az: q.h.az, c: c, R: R)
                    let d = hypot(p.x - loc.x, p.y - loc.y)
                    if d < 9, d < (best?.2 ?? .infinity) { best = (tr.name, q.date, d) }
                }
            }
        }
        onPick(best?.0, best?.1)
    }

    /// Looking up from below: north at the top, east on the LEFT.
    static func point(alt: Double, az: Double, c: CGPoint, R: Double) -> CGPoint {
        let r = R * (1 - alt / 90), a = az * .pi / 180
        return CGPoint(x: c.x - r * sin(a), y: c.y - r * cos(a))
    }

    static func altAz(_ p: CGPoint, c: CGPoint, R: Double) -> AltAz {
        let dx = p.x - c.x, dy = p.y - c.y
        return AltAz(alt: 90 * (1 - hypot(dx, dy) / R), az: Astro.norm360(atan2(-dx, -dy) * 180 / .pi))
    }

    func paintAt(_ p: CGPoint, c: CGPoint, R: Double) {
        guard paint != .off, var m = map else { return }
        let h = Self.altAz(p, c: c, R: R)
        guard h.alt >= 0 else { return }
        m.paint(alt: h.alt, az: h.az, radius: 2, clear: paint == .clear)
        onEdit(m)
    }

    func render() async {
        guard let map else { image = nil; return }
        let p = Theme.palette
        image = await Task.detached(priority: .userInitiated) {
            Self.renderImage(map, size: 900, clear: p.chartClear, blocked: p.chartBlocked, unknown: p.chartUnknown)
        }.value
    }

    nonisolated static func renderImage(_ map: HorizonMap, size N: Int,
                                        clear: RGB, blocked: RGB, unknown: RGB) -> CGImage? {
        var px = [UInt8](repeating: 0, count: N * N * 4)
        let R = Double(N) / 2, c = CGPoint(x: R, y: R)
        for y in 0..<N {
            for x in 0..<N {
                let h = altAz(CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5), c: c, R: R)
                guard h.alt >= 0 else { continue }
                let i = (y * N + x) * 4
                if let v = map.clear(alt: h.alt, az: h.az) {
                    px[i] = UInt8(255 * (v * clear.0 + (1 - v) * blocked.0))
                    px[i + 1] = UInt8(255 * (v * clear.1 + (1 - v) * blocked.1))
                    px[i + 2] = UInt8(255 * (v * clear.2 + (1 - v) * blocked.2))
                } else {
                    px[i] = UInt8(255 * unknown.0); px[i + 1] = UInt8(255 * unknown.1); px[i + 2] = UInt8(255 * unknown.2)
                }
                px[i + 3] = 255
            }
        }
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let prov = CGDataProvider(data: Data(px) as CFData) else { return nil }
        return CGImage(width: N, height: N, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: N * 4, space: cs,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: prov,
                       decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

private extension CGPoint {
    static func + (a: CGPoint, b: CGPoint) -> CGPoint { CGPoint(x: a.x + b.x, y: a.y + b.y) }
}

// MARK: Timeline

private struct TimelineCard: View {
    let plan: NightPlan
    let targets: [PlanTarget]
    @Binding var time: Date
    @Binding var selected: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Tonight").font(.headline)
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
                        Text(t.name).font(.callout.weight(selected == t.name ? .bold : .regular)).lineLimit(1)
                            .frame(width: labelW - 10, alignment: .leading).offset(y: y + 4)
                            .onTapGesture { selected = selected == t.name ? nil : t.name }
                        // visibility: green where clear, red where above the horizon but blocked
                        if let vis = plan.visibility[t.name] {
                            ForEach(Array(vis.enumerated()), id: \.offset) { i, v in
                                let t0 = plan.start.addingTimeInterval(Double(i) * plan.step)
                                let up = Astro.altAz(t.coord, site: plan.site, date: t0.addingTimeInterval(plan.step / 2)).alt > 15
                                if up {
                                    Rectangle().fill(v >= plan.minClear ? Theme.good.opacity(0.25) : Theme.bad.opacity(0.3))
                                        .frame(width: max(1, w * CGFloat(plan.step / total)), height: 22)
                                        .offset(x: x(t0), y: y).allowsHitTesting(false)
                                }
                            }
                        }
                        ForEach(plan.blocks.filter { $0.target == t.name }) { b in
                            RoundedRectangle(cornerRadius: 4).fill(Theme.accent)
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
                LegendDot(color: Theme.accent, text: "Scheduled")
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

/// Details for the target picked on the chart, at the slider's time.
private struct SelectedTargetInfo: View {
    @Environment(AppModel.self) private var model
    let target: PlanTarget
    let plan: NightPlan
    let time: Date
    let horizon: HorizonMap?
    var onClose: () -> Void

    var body: some View {
        let h = Astro.altAz(target.coord, site: plan.site, date: time)
        let vis = horizon?.visibility(h, radius: 0.8) ?? 1
        let windows = plan.windows(target.name)
        let blocks = plan.blocks.filter { $0.target == target.name }
        let peak = plan.times.map { ($0, Astro.altAz(target.coord, site: plan.site, date: $0).alt) }.max { $0.1 < $1.1 }
        let moonSep = Astro.moon(time).separation(target.coord)
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(target.name).font(.headline)
                Text(Astro.formatRA(target.coord.ra) + "  " + Astro.formatDec(target.coord.dec))
                    .font(.caption.monospacedDigit()).foregroundStyle(Theme.faint)
                Spacer()
                Button { onClose() } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain).foregroundStyle(Theme.faint)
            }
            HStack(spacing: 6) {
                Circle().fill(h.alt < 15 ? Color.gray : (vis >= plan.minClear ? Theme.good : Theme.bad)).frame(width: 8, height: 8)
                Text("At \(Fmt.time(time)): ").font(.callout) +
                Text(String(format: "alt %.0f°, az %.0f° %@ — ", h.alt, h.az, Astro.compass(h.az))).font(.callout.monospacedDigit()) +
                Text(h.alt < 0 ? "below the horizon" : h.alt < 15 ? "too low" : vis >= plan.minClear ? "clear" : String(format: "blocked (%.0f%% clear)", vis * 100)).font(.callout.weight(.semibold))
            }
            Group {
                Text("Clear tonight: " + (windows.isEmpty ? "never" : windows.map { "\(Fmt.time($0.0))–\(Fmt.time($0.1))" }.joined(separator: ", ")))
                Text("Scheduled: " + (blocks.isEmpty ? "not scheduled" : blocks.map { "\(Fmt.time($0.start))–\(Fmt.time($0.end))" }.joined(separator: ", ")))
                if let peak { Text(String(format: "Highest: %.0f° at %@", peak.1, Fmt.time(peak.0))) }
                Text(String(format: "Moon: %.0f° away, %.0f%% lit", moonSep, Astro.moonIllumination(time) * 100))
            }
            .font(.caption).foregroundStyle(Theme.muted)
            if model.live.isConnected {
                Button { model.live.goTo(target.coord, name: target.name) } label: { Label("Go to now", systemImage: "scope") }
                    .disabled(model.live.busy != nil || model.runner.isActive)
                    .help("Slew and centre on it now (doesn't start imaging)")
            }
        }
        .padding(12)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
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
