import SwiftUI
import AppKit
import StudioCore

/// Tonight's schedule, one row per target, and the place to say *when*: drag along a row to set a time
/// for that target, drag a block to move it or its ends to resize it, right-click for more. Rows show where
/// each target is in clear sky (green) or up but behind something (red), so times are easy to place.
struct ScheduleCard: View {
    let plan: NightPlan
    let targets: [PlanTarget]
    let colorFor: (String) -> Color
    @Binding var time: Date
    @Binding var selected: String?
    var editable = true
    /// (target, old, new, keepPlanned): see `PlanModel.changeSlot`.
    var onSlot: (String, TimeSlot?, TimeSlot?, Bool) -> Void
    var onClear: (String) -> Void

    @State private var drag: Drag?

    struct Drag: Equatable {
        var target: String
        var original: TimeSlot?
        var slot: TimeSlot
        var fromPlanner: Bool
    }
    enum Grip { case start, end, body }

    static let rowH: CGFloat = 34
    static let labelW: CGFloat = 150
    /// Gestures read locations in the timeline's own space, so `.offset` can't skew them.
    static let space = "schedule"
    static let snap = 5.0             // minutes
    static let shortest = 10.0        // minutes

    var noon: Date { TimeSlot.noon(of: plan.start) }
    var total: Double { plan.end.timeIntervalSince(plan.start) }
    var night: TimeSlot { TimeSlot(from: plan.start, to: plan.end, noon: noon) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("Schedule").font(.headline)
                Spacer()
                Text("Imaging \(Fmt.time(plan.start)) – \(Fmt.time(plan.end)) · arm closes at dawn")
                    .font(.caption).foregroundStyle(Theme.muted)
            }
            if targets.isEmpty {
                Text("Add targets from Discover, then set their times here.").font(.callout).foregroundStyle(Theme.muted)
            } else {
                GeometryReader { geo in
                    let w = max(10, geo.size.width - Self.labelW)
                    ZStack(alignment: .topLeading) {
                        ticks(w)
                        ForEach(Array(targets.enumerated()), id: \.element.id) { k, t in
                            row(t, w: w).offset(y: CGFloat(k) * Self.rowH)
                        }
                        Rectangle().fill(Color.white.opacity(0.85)).frame(width: 2, height: CGFloat(targets.count) * Self.rowH)
                            .offset(x: x(time, w) - 1).allowsHitTesting(false)
                        scrubber(w)
                    }
                    .coordinateSpace(name: Self.space)
                }
                .frame(height: CGFloat(targets.count) * Self.rowH + 26)
            }
            footer
        }
        .card()
    }

    // MARK: Geometry

    func x(_ d: Date, _ w: CGFloat) -> CGFloat { Self.labelW + w * CGFloat(d.timeIntervalSince(plan.start) / total) }
    func minutes(atX px: CGFloat, _ w: CGFloat) -> Double { night.from + Double((px - Self.labelW) / w) * total / 60 }
    func fraction(atX px: CGFloat, _ w: CGFloat) -> Double { Double(min(1, max(0, (px - Self.labelW) / w))) }
    func snapped(_ m: Double) -> Double { (m / Self.snap).rounded() * Self.snap }
    func slot(of b: PlanBlock) -> TimeSlot { TimeSlot(from: b.start, to: b.end, noon: noon) }
    func clamp(_ s: TimeSlot) -> TimeSlot {
        var a = max(night.from, min(s.from, night.to - Self.shortest)), b = min(night.to, max(s.to, a + Self.shortest))
        if b - a < Self.shortest { a = b - Self.shortest }
        return TimeSlot(from: a, to: b)
    }
    func label(_ s: TimeSlot) -> String {
        let (a, b) = s.dates(noon: noon)
        return "\(Fmt.time(a))–\(Fmt.time(b))"
    }

    // MARK: Rows

    @ViewBuilder
    func row(_ t: PlanTarget, w: CGFloat) -> some View {
        let isSel = selected == t.name
        let color = colorFor(t.name)
        ZStack(alignment: .topLeading) {
            if isSel {
                RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.06))
                    .frame(width: Self.labelW + w, height: Self.rowH - 2).allowsHitTesting(false)
            }
            HStack(spacing: 6) {
                Circle().fill(color).frame(width: 7, height: 7)
                Text(t.name).font(.callout.weight(isSel ? .bold : .regular)).lineLimit(1)
                if t.hasSetTimes {
                    Image(systemName: "pin.fill").font(.system(size: 9)).foregroundStyle(Theme.muted)
                        .help("Imaged at the times you set")
                }
            }
            .frame(width: Self.labelW - 12, height: Self.rowH - 2, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture { selected = isSel ? nil : t.name }
            .contextMenu { rowMenu(t) }

            visibility(t, w: w)
            createLayer(t, w: w)
            ForEach(plan.blocks.filter { $0.target == t.name }) { b in
                let s = slot(of: b)
                if drag?.target != t.name || drag?.original != s {
                    block(t, s, color: color, w: w)
                }
            }
            if let d = drag, d.target == t.name { preview(d, color: color, w: w) }
        }
        .frame(width: Self.labelW + w, height: Self.rowH, alignment: .topLeading)
    }

    /// Green where it's in clear sky, red where it's up but behind trees or roofs.
    func visibility(_ t: PlanTarget, w: CGFloat) -> some View {
        Canvas { ctx, _ in
            guard let vis = plan.visibility[t.name] else { return }
            let stepW = w * CGFloat(plan.step / total)
            for (i, v) in vis.enumerated() {
                let t0 = plan.start.addingTimeInterval(Double(i) * plan.step)
                guard Astro.altAz(t.aim, site: plan.site, date: t0.addingTimeInterval(plan.step / 2)).alt > 15 else { continue }
                let r = CGRect(x: x(t0, w), y: 4, width: stepW + 0.5, height: Self.rowH - 10)
                ctx.fill(Path(r), with: .color(v >= plan.minClear ? Theme.good.opacity(0.13) : Theme.bad.opacity(0.2)))
            }
        }
        .frame(width: Self.labelW + w, height: Self.rowH)
        .allowsHitTesting(false)
    }

    /// Drag along empty row space to set a new time; a click moves the time cursor and selects the row.
    func createLayer(_ t: PlanTarget, w: CGFloat) -> some View {
        Color.clear.contentShape(Rectangle())
            .frame(width: w, height: Self.rowH - 4)
            .offset(x: Self.labelW, y: 2)
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.space)).onChanged { g in
                guard editable, abs(g.translation.width) >= 4 else { return }
                let a = snapped(minutes(atX: g.startLocation.x, w)), b = snapped(minutes(atX: g.location.x, w))
                drag = Drag(target: t.name, original: nil, slot: clamp(TimeSlot(from: min(a, b), to: max(a, b))), fromPlanner: false)
            }.onEnded { g in
                if let d = drag, d.target == t.name {
                    onSlot(t.name, nil, d.slot, false)
                    drag = nil
                } else {
                    time = plan.start.addingTimeInterval(total * fraction(atX: g.location.x, w))
                    selected = t.name
                }
            })
            .onContinuousHover { phase in
                if case .active = phase, editable { NSCursor.crosshair.set() } else { NSCursor.arrow.set() }
            }
    }

    func block(_ t: PlanTarget, _ s: TimeSlot, color: Color, w: CGFloat) -> some View {
        let (a, b) = s.dates(noon: noon)
        let bw = max(4, x(b, w) - x(a, w))
        let set = t.hasSetTimes
        return ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 4).fill(color.opacity(set ? 1 : 0.5))
            if set {
                RoundedRectangle(cornerRadius: 4).strokeBorder(Color.white.opacity(0.75), lineWidth: 1)
                // grips
                HStack {
                    Capsule().fill(Color.white.opacity(0.8)).frame(width: 2, height: 10)
                    Spacer()
                    Capsule().fill(Color.white.opacity(0.8)).frame(width: 2, height: 10)
                }.padding(.horizontal, 3)
            } else {
                RoundedRectangle(cornerRadius: 4).strokeBorder(color, style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
            }
            if bw > 90 {
                Text(label(s)).font(.system(size: 9, weight: .semibold).monospacedDigit())
                    .foregroundStyle(PlanStyle.ink).padding(.leading, 8).lineLimit(1)
            }
        }
        .frame(width: bw, height: 18)
        .contentShape(Rectangle())
        .offset(x: x(a, w), y: (Self.rowH - 18) / 2)
        .help(set ? "\(label(s)) · your time. Drag to move, drag an end to resize, right-click to remove."
                  : "\(label(s)) · chosen by the planner. Drag it to set its time yourself.")
        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.space)).onChanged { g in
            guard editable, abs(g.translation.width) >= 3 else { return }
            let lx = g.startLocation.x - x(a, w)
            let grip: Grip = lx < 7 ? .start : lx > bw - 7 ? .end : .body
            let dm = Double(g.translation.width / w) * total / 60
            var n = s
            switch grip {
            case .start: n.from = snapped(s.from + dm)
            case .end: n.to = snapped(s.to + dm)
            case .body: n.from = snapped(s.from + dm); n.to = n.from + s.minutes
            }
            if grip == .body {
                if n.from < night.from { n = TimeSlot(from: night.from, to: night.from + s.minutes) }
                if n.to > night.to { n = TimeSlot(from: night.to - s.minutes, to: night.to) }
            }
            drag = Drag(target: t.name, original: s, slot: clamp(n), fromPlanner: !set)
        }.onEnded { _ in
            if let d = drag, d.target == t.name {
                if d.slot != s || d.fromPlanner { onSlot(t.name, s, d.slot, d.fromPlanner) }
                drag = nil
            } else {
                selected = t.name
            }
        })
        .onContinuousHover { phase in
            guard editable else { return }
            switch phase {
            case .active(let p): (p.x < 7 || p.x > bw - 7 ? NSCursor.resizeLeftRight : NSCursor.openHand).set()
            case .ended: NSCursor.arrow.set()
            }
        }
        .contextMenu {
            if set {
                Button("Remove \(label(s))") { onSlot(t.name, s, nil, false) }
                Button("Let the planner choose its times") { onClear(t.name) }
            } else {
                Button("Image it at \(label(s))") { onSlot(t.name, s, s, true) }
            }
        }
    }

    func preview(_ d: Drag, color: Color, w: CGFloat) -> some View {
        let (a, b) = d.slot.dates(noon: noon)
        let bw = max(4, x(b, w) - x(a, w))
        return ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 4).fill(color)
                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.white, lineWidth: 1.5))
                .frame(width: bw, height: 18)
                .offset(x: x(a, w), y: (Self.rowH - 18) / 2)
            Text("\(label(d.slot)) · \(Fmt.hm(d.slot.minutes))")
                .font(.caption2.weight(.semibold).monospacedDigit())
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(Capsule().fill(Theme.card.opacity(0.95)))
                .overlay(Capsule().stroke(Theme.stroke))
                .fixedSize()
                .offset(x: max(Self.labelW, x(a, w)), y: -14)
        }
        .allowsHitTesting(false)
    }

    @ViewBuilder
    func rowMenu(_ t: PlanTarget) -> some View {
        if t.hasSetTimes {
            Button("Let the planner choose its times") { onClear(t.name) }
        } else if editable {
            let blocks = plan.blocks.filter { $0.target == t.name }
            if !blocks.isEmpty {
                Button("Keep it at the planned times") { onSlot(t.name, nil, nil, true) }
            }
        }
    }

    // MARK: Axis and scrubbing

    var hourTicks: [Date] {
        let cal = Calendar.current
        guard var h = cal.nextDate(after: plan.start, matching: DateComponents(minute: 0), matchingPolicy: .nextTime) else { return [] }
        var out = [Date]()
        while h < plan.end { out.append(h); h = h.addingTimeInterval(3600) }
        return out
    }

    func ticks(_ w: CGFloat) -> some View {
        let h = CGFloat(targets.count) * Self.rowH
        return ZStack(alignment: .topLeading) {
            ForEach(hourTicks, id: \.self) { d in
                Rectangle().fill(Color.white.opacity(0.06)).frame(width: 1, height: h + 4).offset(x: x(d, w))
                Text(Fmt.time(d)).font(.caption2.monospacedDigit()).foregroundStyle(Theme.faint)
                    .fixedSize().offset(x: x(d, w) - 14, y: h + 8)
            }
        }
        .allowsHitTesting(false)
    }

    /// The hour axis under the rows: click or drag to move the time cursor.
    func scrubber(_ w: CGFloat) -> some View {
        Color.clear.contentShape(Rectangle())
            .frame(width: w, height: 22)
            .offset(x: Self.labelW, y: CGFloat(targets.count) * Self.rowH + 2)
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.space)).onChanged { g in
                time = plan.start.addingTimeInterval(total * fraction(atX: g.location.x, w))
            })
    }

    // MARK: Footer

    /// Set times that fall where the target is low or behind something.
    var warnings: [String] {
        targets.filter(\.hasSetTimes).flatMap { t -> [String] in
            guard let vis = plan.visibility[t.name] else { return [] }
            return plan.blocks.filter { $0.target == t.name }.compactMap { b in
                let i0 = Int((b.start.timeIntervalSince(plan.start) / plan.step).rounded())
                let i1 = min(vis.count, Int((b.end.timeIntervalSince(plan.start) / plan.step).rounded()))
                guard i1 > i0 else { return nil }
                let blocked = (i0..<i1).filter { vis[$0] < plan.minClear }.count
                guard blocked > 0 else { return nil }
                let mins = Double(blocked) * plan.step / 60
                return blocked == i1 - i0
                    ? "\(t.name) isn't in clear sky at \(label(slot(of: b)))."
                    : "\(t.name) is low or behind something for \(Fmt.hm(mins)) of \(label(slot(of: b)))."
            }
        }
    }

    var footer: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(warnings, id: \.self) { w in
                Label(w, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(Theme.warm)
            }
            HStack(spacing: 14) {
                legend(solid: true, "Your times")
                legend(solid: false, "Planner's choice")
                LegendDot(color: Theme.good.opacity(0.5), text: "In clear sky")
                LegendDot(color: Theme.bad.opacity(0.6), text: "Up, but blocked")
                Spacer()
                if editable {
                    Text("Drag along a row to set a time · drag a block to move it, its ends to resize · right-click for more")
                        .foregroundStyle(Theme.faint)
                }
            }
            .font(.caption)
        }
    }

    func legend(solid: Bool, _ text: String) -> some View {
        HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 2).fill(PlanStyle.color(0).opacity(solid ? 1 : 0.5))
                .overlay(RoundedRectangle(cornerRadius: 2).strokeBorder(solid ? Color.white.opacity(0.75) : PlanStyle.color(0),
                                                                        style: StrokeStyle(lineWidth: 1, dash: solid ? [] : [3, 2])))
                .frame(width: 16, height: 9)
            Text(text).foregroundStyle(Theme.muted)
        }
    }
}
