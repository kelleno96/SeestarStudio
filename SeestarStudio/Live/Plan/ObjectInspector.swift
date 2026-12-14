import SwiftUI
import StudioCore

/// Something picked on the chart or in a list: a catalogue object, a target on the plan, or both.
struct InspectedObject {
    var name: String
    var coord: SkyCoord
    var info: TonightObject?
    /// In your own picks (with any framing).
    var pick: PlanTarget?
    /// Scheduled tonight (your pick or an auto suggestion).
    var planned: Bool
    var suggestion: AutoPlanner.Pick?
    var color: Color
}

/// Everything about one object tonight, and the buttons to plan, frame and point at it.
struct ObjectInspector: View {
    @Environment(AppModel.self) private var model
    let item: InspectedObject
    let plan: NightPlan?
    let tonight: Tonight?
    let site: Site
    @Binding var time: Date
    let profile: [Double]?            // horizon height per degree of azimuth
    var onClose: () -> Void
    var onAdd: () -> Void
    var onRemove: () -> Void
    var onSkip: (() -> Void)?
    var onFraming: (Framing?) -> Void
    /// Set times: (old, new, keepPlanned) as in `PlanModel.changeSlot`, and back to the planner's choice.
    var onSlot: (TimeSlot?, TimeSlot?, Bool) -> Void = { _, _, _ in }
    var onClearSlots: () -> Void = {}
    /// This target's sub-length stretches, as a whole replacement list (empty = the run's sub length all night).
    var onSegments: ([ExposureSegment]) -> Void = { _ in }
    /// One filter all night ("LP" or "IR").
    var onFilter: (String) -> Void = { _ in }
    /// LP for so many minutes, then IR-cut (IR-cut minutes nil = whatever is left of its time).
    var onFilterSplit: (Double, Double?) -> Void = { _, _ in }

    var equatorial: Bool { model.live.equatorialMount }
    /// The run's own sub length, so the stretches are shown against what they change.
    var runExposure: Double { model.runner.settings.exposure }

    /// Altitude, clear flag per step of the night.
    var series: (start: Date, step: TimeInterval, alt: [Double], clear: [Bool])? {
        if let t = tonight, let i = item.info {
            let fromPlan = plan?.visibility[item.name]
            return (t.start, t.grid.step, i.alt.map(Double.init),
                    (0..<i.clear.count).map { k in (fromPlan.map { k < $0.count ? $0[k] : 0 } ?? Double(i.clear[k])) >= t.minClear })
        }
        guard let p = plan else { return nil }
        let times = (0..<max(1, Int(p.end.timeIntervalSince(p.start) / p.step))).map { p.start.addingTimeInterval((Double($0) + 0.5) * p.step) }
        let alt = times.map { Astro.altAz(item.coord, site: site, date: $0).alt }
        let vis = p.visibility[item.name]
        return (p.start, p.step, alt, alt.indices.map { k in (vis.map { k < $0.count ? $0[k] : 0 } ?? 0) >= p.minClear })
    }

    var body: some View {
        let info = item.info
        let h = Astro.altAz(item.pick?.aim ?? item.coord, site: site, date: time)
        let frameAngle = Framing.frameAngle(item.pick?.aim ?? item.coord, site: site, date: time, equatorial: equatorial)
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                FramingEditor(coord: item.coord, objectSize: info?.size, frameAngle: frameAngle, equatorial: Bindable(model.live).equatorialMount, when: time,
                              framing: Binding(get: { item.pick?.framing }, set: { onFraming($0) }))
                if let s = series {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            PlanLabel("Tonight")
                            Spacer()
                            nowBadge(h)
                        }
                        AltitudeChart(start: s.start, step: s.step, alt: s.alt, clear: s.clear, az: azimuths(s),
                                      profile: profile, blocks: plan?.blocks.filter { $0.target == item.name } ?? [],
                                      color: item.color, time: $time)
                            .frame(height: 130)
                    }
                }
                if let plan, item.planned || item.pick != nil {
                    WhenSection(name: item.name, slots: item.pick?.slots ?? [], plan: plan, time: time,
                                onSlot: onSlot, onClear: onClearSlots)
                    FilterSection(target: item.pick, suggested: item.info?.filter, plan: plan,
                                  runMode: model.runner.settings.filterMode, onFilter: onFilter, onSplit: onFilterSplit)
                    SubLengthSection(segments: item.pick?.exposureSegments ?? [], plan: plan, runExposure: runExposure,
                                     onChange: onSegments)
                }
                facts(h)
                if let why = info?.why ?? item.suggestion?.why, !why.isEmpty {
                    Text(why.prefix(1).uppercased() + why.dropFirst()).font(.callout).foregroundStyle(Theme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let also = info?.alsoInField, !also.isEmpty {
                    Text("Also in the field: " + also.joined(separator: ", ")).font(.caption).foregroundStyle(Theme.faint)
                }
                actions
            }
            .padding(.bottom, 8)
        }
        .scrollIndicators(.never)
    }

    var header: some View {
        HStack(alignment: .top, spacing: 10) {
            Button(action: onClose) {
                Image(systemName: "chevron.left").font(.system(size: 13, weight: .semibold)).frame(width: 26, height: 26)
                    .background(Circle().fill(PlanStyle.ink.opacity(0.07)))
            }
            .buttonStyle(.plain).help("Back")
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    if item.planned { Circle().fill(item.color).frame(width: 9, height: 9) }
                    Text(item.name).font(.title2.weight(.bold))
                    if let f = item.info?.filter ?? item.pick?.filter { FilterTag(filter: f) }
                }
                if let c = item.info?.common { Text(c).font(.callout).foregroundStyle(Theme.muted) }
                Text(Astro.formatRA(item.coord.ra) + "   " + Astro.formatDec(item.coord.dec))
                    .font(.caption.monospacedDigit()).foregroundStyle(Theme.faint)
            }
            Spacer()
        }
    }

    func nowBadge(_ h: AltAz) -> some View {
        let clearNow: Bool = {
            guard let s = series else { return false }
            let i = Int(time.timeIntervalSince(s.start) / s.step)
            return i >= 0 && i < s.clear.count && s.clear[i]
        }()
        let (text, col): (String, Color) = h.alt < 0 ? ("Below the horizon", Theme.faint)
            : h.alt < 25 ? (String(format: "Low · %.0f°", h.alt), Theme.muted)
            : clearNow ? (String(format: "Clear · %.0f° %@", h.alt, Astro.compass(h.az)), Theme.good)
            : (String(format: "Behind something · %.0f° %@", h.alt, Astro.compass(h.az)), Theme.bad)
        return HStack(spacing: 5) {
            Circle().fill(col).frame(width: 6, height: 6)
            Text("\(Fmt.time(time)) · \(text)").font(.caption.weight(.medium).monospacedDigit()).foregroundStyle(col)
        }
    }

    func azimuths(_ s: (start: Date, step: TimeInterval, alt: [Double], clear: [Bool])) -> [Double] {
        s.alt.indices.map { Astro.altAz(item.coord, site: site, date: s.start.addingTimeInterval((Double($0) + 0.5) * s.step)).az }
    }

    func facts(_ h: AltAz) -> some View {
        let info = item.info
        let o = info?.object
        let clearMin = info?.clearMinutes ?? plan.map { p in p.windows(item.name).reduce(0) { $0 + $1.1.timeIntervalSince($1.0) } / 60 } ?? 0
        let peak: (Double, Date)? = series.flatMap { s in
            s.alt.indices.max { s.alt[$0] < s.alt[$1] }.map { (s.alt[$0], s.start.addingTimeInterval((Double($0) + 0.5) * s.step)) }
        }
        let moonSep = Astro.moon(time).separation(item.coord)
        let scheduled = plan?.blocks.filter { $0.target == item.name } ?? []
        let rows: [(String, String)] = [
            ("Type", info?.kind ?? "—"),
            ("Size", info?.size.map { String(format: "%.0f′", $0) } ?? "—"),
            ("Magnitude", o?.m.map { String(format: "%.1f", $0) } ?? "—"),
            ("Clear tonight", clearMin > 0 ? Fmt.hm(clearMin) : "never"),
            ("Highest", peak.map { String(format: "%.0f° at %@", $0.0, Fmt.time($0.1)) } ?? "—"),
            ("Moon", String(format: "%.0f° away · %.0f%%", moonSep, Astro.moonIllumination(time) * 100)),
            ("Scheduled", scheduled.isEmpty ? "—" : scheduled.map { "\(Fmt.time($0.start))–\(Fmt.time($0.end))" }.joined(separator: ", ")),
        ]
        return Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 6) {
            ForEach(rows, id: \.0) { r in
                GridRow {
                    Text(r.0).font(.caption).foregroundStyle(Theme.faint)
                    Text(r.1).font(.callout.monospacedDigit())
                }
            }
        }
    }

    @ViewBuilder var actions: some View {
        HStack(spacing: 10) {
            if item.pick != nil {
                Button(role: .destructive, action: onRemove) { Label("Remove from plan", systemImage: "minus.circle") }
            } else if item.suggestion != nil {
                Button(action: onAdd) { Label("Keep on plan", systemImage: "pin.fill") }.buttonStyle(.borderedProminent)
                    .help("Pin this suggestion so it stays on the plan whatever else changes")
                if let onSkip { Button("Skip tonight", action: onSkip) }
            } else {
                Button(action: onAdd) { Label("Add to plan", systemImage: "plus") }.buttonStyle(.borderedProminent)
            }
            Spacer()
            if model.live.isConnected {
                Button { model.live.goTo(item.pick?.aim ?? item.coord, name: item.name) } label: { Label("Go to now", systemImage: "scope") }
                    .disabled(model.live.busy != nil || model.runner.isActive)
                    .help("Slew and centre on it now (doesn't start imaging)")
            }
        }
        .controlSize(.large)
    }
}

/// Altitude through the night against the trees: the object's curve, the obstruction height in its direction
/// at each moment (so you see it pass behind things), the 25° floor, its scheduled blocks and the time.
struct AltitudeChart: View {
    let start: Date
    let step: TimeInterval
    let alt: [Double]
    let clear: [Bool]
    let az: [Double]
    let profile: [Double]?
    let blocks: [PlanBlock]
    let color: Color
    @Binding var time: Date

    var body: some View {
        GeometryReader { geo in
            let W = geo.size.width, H = geo.size.height - 14
            let n = max(1, alt.count), total = Double(n) * step
            let x: (Double) -> CGFloat = { CGFloat($0 / Double(n)) * W }
            let y: (Double) -> CGFloat = { H - CGFloat(max(0, min(90, $0)) / 90) * H }
            ZStack(alignment: .topLeading) {
                Canvas { ctx, _ in
                    let ink = PlanStyle.ink
                    ctx.fill(Path(roundedRect: CGRect(x: 0, y: 0, width: W, height: H), cornerRadius: 6), with: .color(ink.opacity(0.03)))
                    for b in blocks {
                        let x0 = W * CGFloat(b.start.timeIntervalSince(start) / total), x1 = W * CGFloat(b.end.timeIntervalSince(start) / total)
                        ctx.fill(Path(CGRect(x: x0, y: 0, width: x1 - x0, height: H)), with: .color(color.opacity(0.13)))
                    }
                    // What's in the way, in the direction the object is at each moment.
                    if let profile {
                        var sil = Path(); sil.move(to: CGPoint(x: 0, y: H))
                        for i in 0..<n {
                            let top = profile[Int(Astro.norm360(az[i])) % 360]
                            sil.addLine(to: CGPoint(x: x(Double(i)), y: y(top))); sil.addLine(to: CGPoint(x: x(Double(i + 1)), y: y(top)))
                        }
                        sil.addLine(to: CGPoint(x: W, y: H)); sil.closeSubpath()
                        ctx.fill(sil, with: .color(AllSkyChart.silhouetteColor.opacity(0.95)))
                        ctx.stroke(sil, with: .color(Theme.bad.opacity(0.35)), lineWidth: 0.8)
                    }
                    for a in [25.0, 45, 70] {
                        var l = Path(); l.move(to: CGPoint(x: 0, y: y(a))); l.addLine(to: CGPoint(x: W, y: y(a)))
                        ctx.stroke(l, with: .color(ink.opacity(a == 25 ? 0.3 : 0.08)), style: StrokeStyle(lineWidth: 0.8, dash: a == 25 ? [3, 3] : []))
                        ctx.draw(Text("\(Int(a))°").font(.system(size: 8)).foregroundStyle(ink.opacity(0.4)), at: CGPoint(x: 3, y: y(a) - 6), anchor: .leading)
                    }
                    // The object: solid where it's in clear sky, dashed where blocked or too low.
                    for i in 0..<(n - 1) where alt[i] > 0 || alt[i + 1] > 0 {
                        var seg = Path()
                        seg.move(to: CGPoint(x: x(Double(i) + 0.5), y: y(alt[i])))
                        seg.addLine(to: CGPoint(x: x(Double(i) + 1.5), y: y(alt[i + 1])))
                        let ok = clear[i] && clear[i + 1]
                        ctx.stroke(seg, with: .color(ok ? Theme.good : ink.opacity(0.4)),
                                   style: StrokeStyle(lineWidth: ok ? 2.4 : 1.4, lineCap: .round, dash: ok ? [] : [3, 3]))
                    }
                    // Hours along the bottom.
                    var h = Calendar.current.nextDate(after: start, matching: DateComponents(minute: 0), matchingPolicy: .nextTime)
                    while let d = h, d.timeIntervalSince(start) < total {
                        let xx = W * CGFloat(d.timeIntervalSince(start) / total)
                        ctx.draw(Text(AllSkyChart.hourLabel(d)).font(.system(size: 8.5).monospacedDigit()).foregroundStyle(ink.opacity(0.45)),
                                 at: CGPoint(x: xx, y: H + 7))
                        h = d.addingTimeInterval(3600)
                    }
                    let px = W * CGFloat(time.timeIntervalSince(start) / total)
                    ctx.fill(Path(CGRect(x: px - 0.75, y: 0, width: 1.5, height: H)), with: .color(ink.opacity(0.9)))
                    let i = Int(time.timeIntervalSince(start) / step)
                    if i >= 0, i < n {
                        let p = CGPoint(x: px, y: y(alt[i]))
                        ctx.fill(Path(ellipseIn: CGRect(x: p.x - 4, y: p.y - 4, width: 8, height: 8)), with: .color(clear[i] ? Theme.good : ink))
                    }
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { g in
                time = start.addingTimeInterval(total * Double(min(1, max(0, g.location.x / W))))
            })
        }
    }
}

/// When to image it: the planner's choice, or times you set (as many as you like).
struct WhenSection: View {
    let name: String
    let slots: [TimeSlot]
    let plan: NightPlan
    let time: Date
    var onSlot: (TimeSlot?, TimeSlot?, Bool) -> Void
    var onClear: () -> Void

    var noon: Date { TimeSlot.noon(of: plan.start) }
    var blocks: [PlanBlock] { plan.blocks.filter { $0.target == name } }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                PlanLabel("When")
                Spacer()
                if !slots.isEmpty {
                    Button("Let the planner choose") { onClear() }
                        .buttonStyle(.plain).font(.caption.weight(.semibold)).foregroundStyle(Theme.accent)
                }
            }
            if slots.isEmpty {
                Text(blocks.isEmpty ? "The planner hasn't found it a slot tonight."
                                    : "Planner's choice: " + blocks.map { "\(Fmt.time($0.start))–\(Fmt.time($0.end))" }.joined(separator: ", "))
                    .font(.callout).foregroundStyle(Theme.muted)
            } else {
                ForEach(slots, id: \.self) { s in
                    HStack(spacing: 6) {
                        DatePicker("From", selection: edge(s, start: true), displayedComponents: .hourAndMinute).labelsHidden()
                        Text("–").foregroundStyle(Theme.muted)
                        DatePicker("To", selection: edge(s, start: false), displayedComponents: .hourAndMinute).labelsHidden()
                        Text(Fmt.hm(s.minutes)).font(.caption.monospacedDigit()).foregroundStyle(Theme.muted)
                        Spacer()
                        Button { onSlot(s, nil, false) } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).foregroundStyle(Theme.faint).help("Remove this time")
                    }
                }
            }
            HStack(spacing: 14) {
                Button { onSlot(nil, suggestion(), false) } label: { Label(slots.isEmpty ? "Set a time" : "Add another time", systemImage: "plus") }
                if slots.isEmpty && !blocks.isEmpty {
                    Button("Keep the planned times") { onSlot(nil, nil, true) }
                }
            }
            .buttonStyle(.plain).font(.caption.weight(.semibold)).foregroundStyle(Theme.accent)
            Text(slots.isEmpty
                 ? "Set a time and it's imaged only then; everything else is planned around it. You can also drag on its row in the Schedule."
                 : "Imaged only at these times; everything else is planned around them. Drag them on the Schedule too.")
                .font(.caption2).foregroundStyle(Theme.faint).fixedSize(horizontal: false, vertical: true)
        }
    }

    func edge(_ s: TimeSlot, start: Bool) -> Binding<Date> {
        Binding(get: { start ? s.dates(noon: noon).start : s.dates(noon: noon).end }, set: { d in
            var n = s
            let m = nightMinutes(d)
            if start { n.from = m; if n.to <= n.from + 5 { n.to = n.from + s.minutes } }
            else { n.to = m; if n.to <= n.from + 5 { n.to = n.from + 10 } }
            if n != s { onSlot(s, n, false) }
        })
    }

    /// A new time: the next clear stretch from the time cursor (up to an hour), else an hour from the cursor.
    func suggestion() -> TimeSlot {
        let night = TimeSlot(from: plan.start, to: plan.end, noon: noon)
        let at = time < plan.start || time > plan.end ? plan.start : time
        var from = (TimeSlot(from: at, to: at, noon: noon).from / 5).rounded() * 5
        var length = 60.0
        if let vis = plan.visibility[name] {
            let i0 = max(0, Int(at.timeIntervalSince(plan.start) / plan.step))
            if let i = (i0..<vis.count).first(where: { k in vis[k] >= plan.minClear && !slots.contains { $0.from <= night.from + Double(k) * plan.step / 60 && night.from + Double(k) * plan.step / 60 < $0.to } }) {
                var k = i; while k < vis.count, vis[k] >= plan.minClear { k += 1 }
                from = night.from + Double(i) * plan.step / 60
                length = min(60, Double(k - i) * plan.step / 60)
            }
        }
        from = min(from, night.to - 10)
        return TimeSlot(from: from, to: min(night.to, from + max(10, length)))
    }
}

/// A clock time as minutes after the night's noon, whatever day the picker put it on.
private func nightMinutes(_ d: Date) -> Double {
    let c = Calendar.current.dateComponents([.hour, .minute], from: d)
    var m = Double((c.hour ?? 0) * 60 + (c.minute ?? 0) - 720)
    if m < 0 { m += 1440 }
    return m
}

/// Sub lengths for stretches of the night — 10 s to start with, longer once it's high — on top of the run's
/// one sub length. A stretch covers its own start and not its end, so two that meet hand over cleanly.
struct SubLengthSection: View {
    let segments: [ExposureSegment]
    let plan: NightPlan
    /// The run's sub length, for everything no stretch covers.
    let runExposure: Double
    var onChange: ([ExposureSegment]) -> Void

    var noon: Date { TimeSlot.noon(of: plan.start) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                PlanLabel("Sub length")
                Spacer()
                if !segments.isEmpty {
                    Button("Use the run's length") { onChange([]) }
                        .buttonStyle(.plain).font(.caption.weight(.semibold)).foregroundStyle(Theme.accent)
                }
            }
            ForEach(segments.indices, id: \.self) { i in
                HStack(spacing: 6) {
                    DatePicker("From", selection: edge(i, start: true), displayedComponents: .hourAndMinute).labelsHidden()
                    Text("–").foregroundStyle(Theme.muted)
                    DatePicker("To", selection: edge(i, start: false), displayedComponents: .hourAndMinute).labelsHidden()
                    Stepper {
                        Text("\(Int(segments[i].seconds)) s subs").font(.caption.monospacedDigit())
                    } onIncrement: { setSeconds(i, SubLength.step(segments[i].seconds, up: true)) }
                      onDecrement: { setSeconds(i, SubLength.step(segments[i].seconds, up: false)) }
                    .fixedSize()
                    Spacer()
                    Button { remove(i) } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(Theme.faint).help("Remove this stretch")
                }
            }
            Button { add() } label: { Label(segments.isEmpty ? "Set a stretch" : "Add another stretch", systemImage: "plus") }
                .buttonStyle(.plain).font(.caption.weight(.semibold)).foregroundStyle(Theme.accent)
            Text(segments.isEmpty
                 ? "Shot at the run's sub length (\(Int(runExposure)) s) all night. Set a stretch to change it for part of the night — 10 s to start, then longer."
                 : "Only these stretches change; everywhere else it's shot at the run's sub length (\(Int(runExposure)) s).")
                .font(.caption2).foregroundStyle(Theme.faint).fixedSize(horizontal: false, vertical: true)
        }
    }

    /// A stretch's edge, as a clock time: keep it at least a minute long, so the schedule stays usable.
    func edge(_ i: Int, start: Bool) -> Binding<Date> {
        Binding(get: {
            let s = segments[i]
            return start ? s.slot.dates(noon: noon).start : s.slot.dates(noon: noon).end
        }, set: { d in
            var all = segments
            var m = nightMinutes(d)
            if start {
                all[i].from = m
                if all[i].to <= m + 1 { all[i].to = m + max(10, segments[i].minutes) }
            } else {
                all[i].to = m
                if m <= all[i].from + 1 { all[i].to = all[i].from + 10 }
            }
            onChange(all)
        })
    }

    func setSeconds(_ i: Int, _ v: Double) {
        var all = segments
        all[i].seconds = min(SubLength.maxSeconds, max(1, v.rounded()))
        onChange(all)
    }

    func remove(_ i: Int) { onChange(segments.enumerated().filter { $0.offset != i }.map(\.element)) }

    /// A new stretch: after the last one (or from the time cursor), up to an hour long, and inside the night.
    func add() {
        let night = TimeSlot(from: plan.start, to: plan.end, noon: noon)
        var from = segments.map(\.to).max() ?? (plan.start.timeIntervalSince(noon) / 60)
        from = min(max(from, night.from), night.to - 10)
        onChange(ExposureSegment.normalized(segments + [ExposureSegment(from: from, to: min(night.to, from + 60), seconds: runExposure)]))
    }
}

/// Which filter it's shot through: LP or IR-cut all night, or LP for a set time and then IR-cut.
struct FilterSection: View {
    let target: PlanTarget?
    /// The catalogue's choice for the object, when the target hasn't one of its own.
    let suggested: String?
    let plan: NightPlan
    let runMode: PlanRunner.FilterMode
    var onFilter: (String) -> Void
    var onSplit: (Double, Double?) -> Void

    var lp: Double? { target?.splitsFilters == true ? target?.lpMinutes : nil }
    var hasSetTimes: Bool { target?.hasSetTimes ?? false }
    /// Its imaging time: its set times if it has any, else the time you want on it.
    var total: Double {
        if let t = target, t.hasSetTimes { return (t.slots ?? []).reduce(0) { $0 + $1.minutes } }
        return target?.wantedMinutes ?? 120
    }
    var scheduled: Double { plan.blocks.filter { $0.target == target?.name }.reduce(0) { $0 + $1.minutes } }

    var choice: Binding<String> {
        Binding(get: { lp != nil ? "split" : (target?.filter ?? suggested ?? "IR") }, set: { v in
            if v == "split" {
                // Start from an even split of its time, in quarter hours.
                let half = max(15, (total / 2 / 15).rounded() * 15)
                onSplit(half, hasSetTimes ? nil : max(0, total - half))
            } else { onFilter(v) }
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            PlanLabel("Filter")
            Picker("Filter", selection: choice) {
                Text("LP").tag("LP")
                Text("IR-cut").tag("IR")
                Text("LP, then IR-cut").tag("split")
            }
            .pickerStyle(.segmented).labelsHidden()
            if let lp {
                let ir = max(0, total - lp)
                HStack(spacing: 14) {
                    Stepper(value: Binding(get: { lp }, set: { onSplit($0, hasSetTimes ? nil : ir) }), in: 15...720, step: 15) {
                        Text("LP \(Fmt.hm(lp))").font(.callout.monospacedDigit())
                    }.fixedSize()
                    if hasSetTimes {
                        Text(ir > 0 ? "then IR-cut \(Fmt.hm(ir))" : "IR-cut: none (LP fills its set times)")
                            .font(.callout.monospacedDigit()).foregroundStyle(Theme.muted)
                    } else {
                        Stepper(value: Binding(get: { ir }, set: { onSplit(lp, $0) }), in: 0...720, step: 15) {
                            Text("then IR-cut \(ir > 0 ? Fmt.hm(ir) : "0m")").font(.callout.monospacedDigit())
                        }.fixedSize()
                    }
                }
                Text(note(lp: lp))
                    .font(.caption2).foregroundStyle(Theme.faint).fixedSize(horizontal: false, vertical: true)
            }
            if runMode != .byTarget {
                Text("The run's Filter is set to “\(runMode.label)”, which overrides this. Choose “By target” in Run the plan to use it.")
                    .font(.caption2).foregroundStyle(Theme.warm).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    func note(lp: Double) -> String {
        var s = "LP comes first; the time counts while it's exposing on this target, so slews and other targets don't use it up."
        if !hasSetTimes { s += " Its wanted time is LP + IR-cut." }
        if scheduled > 0, scheduled + 1 < total {
            s += " Only \(Fmt.hm(scheduled)) is scheduled tonight\(scheduled <= lp ? ", all of it LP" : "")."
        }
        return s
    }
}
