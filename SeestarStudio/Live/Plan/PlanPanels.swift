import SwiftUI
import StudioCore

// MARK: Discover

/// What's worth imaging tonight from this spot — best of the night, or what's in clear sky at the chosen time.
struct DiscoverPanel: View {
    enum Mode: Hashable { case best, clearAt }
    let tonight: Tonight?
    let time: Date
    @Binding var selected: String?
    @Binding var group: TonightObject.Group?
    let isPlanned: (TonightObject) -> Bool
    let colorFor: (TonightObject) -> Color?
    let onAdd: (TonightObject) -> Void
    let onAddName: (String) -> Void
    @State private var mode: Mode = .best
    @State private var query = ""

    var list: [TonightObject] {
        guard let t = tonight else { return [] }
        var base = mode == .best ? t.objects.filter { $0.clearMinutes > 0 } : t.clear(at: time)
        if let g = group { base = base.filter { $0.group == g } }
        let q = query.lowercased().replacingOccurrences(of: " ", with: "")
        if !q.isEmpty {
            base = t.objects.filter { o in
                [o.name, o.common ?? "", o.object.n, o.kind].contains { $0.lowercased().replacingOccurrences(of: " ", with: "").contains(q) }
            }
        }
        return Array(base.prefix(80))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Picker("", selection: $mode) {
                    Text("Best tonight").tag(Mode.best)
                    Text("Clear at \(Fmt.time(time))").tag(Mode.clearAt)
                }
                .pickerStyle(.segmented).labelsHidden()
            }
            HStack(spacing: 6) {
                PlanChip(text: "All", on: group == nil) { group = nil }
                ForEach(TonightObject.Group.allCases) { g in PlanChip(text: g.label, on: group == g) { group = group == g ? nil : g } }
            }
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").font(.caption).foregroundStyle(Theme.faint)
                TextField("Search: M 31, Veil, globular…", text: $query).textFieldStyle(.plain).onSubmit(submit)
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain).foregroundStyle(Theme.faint)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 8).fill(PlanStyle.ink.opacity(0.05)))
            subtitle
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(list) { o in row(o) }
                    if list.isEmpty { empty }
                }
            }
            .scrollIndicators(.never)
        }
    }

    var subtitle: some View {
        Group {
            if tonight == nil {
                HStack(spacing: 6) { ProgressView().controlSize(.mini); Text("Looking at tonight's sky…") }
            } else if !query.isEmpty {
                Text("\(list.count) match\(list.count == 1 ? "" : "es")")
            } else if mode == .best {
                Text("Good-looking on a Seestar and in clear sky from your spot, longest-clear first.")
            } else {
                Text("In clear sky at \(Fmt.time(time)), best first. Drag the night bar to look later.")
            }
        }
        .font(.caption).foregroundStyle(Theme.muted)
    }

    @ViewBuilder var empty: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !query.isEmpty {
                Text("Nothing by that name rises high enough from here tonight.").font(.callout).foregroundStyle(Theme.muted)
                Button("Add “\(query)” to the plan anyway") { submit() }
            } else if tonight != nil {
                Text(mode == .clearAt ? "Nothing good is in clear sky at \(Fmt.time(time))." : "Nothing good is in clear sky tonight.")
                    .font(.callout).foregroundStyle(Theme.muted)
            }
        }
        .padding(.vertical, 20)
    }

    func submit() {
        if let first = list.first, !query.isEmpty, list.count == 1 { selected = first.name; return }
        if list.isEmpty, !query.isEmpty { onAddName(query); query = "" }
    }

    func row(_ o: TonightObject) -> some View {
        let sel = selected == o.name
        let planned = isPlanned(o)
        let t = tonight!
        let i = t.step(at: time)
        return HStack(spacing: 11) {
            SkyCutoutView(coord: o.coord, fov: SkyCutouts.fov(for: o.size), px: 128)
                .frame(width: 54, height: 54)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(colorFor(o) ?? Theme.stroke, lineWidth: colorFor(o) == nil ? 1 : 2))
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(o.name).font(.callout.weight(.semibold)).lineLimit(1)
                    if let c = o.common { Text(c).font(.callout).foregroundStyle(Theme.muted).lineLimit(1) }
                }
                HStack(spacing: 6) {
                    Text([o.kind, o.size.map { String(format: "%.0f′", $0) }].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(Theme.faint).lineLimit(1)
                    FilterTag(filter: o.filter)
                    if let s = o.size, s > Framing.fieldLong * 0.9 {
                        Image(systemName: "square.grid.2x2").font(.system(size: 9)).foregroundStyle(Theme.faint)
                            .help("Bigger than one frame — a mosaic fits it")
                    }
                }
                HStack(spacing: 8) {
                    ClearSparkline(clear: o.clear, alt: o.alt, minClear: t.minClear,
                                   playhead: time.timeIntervalSince(t.start) / max(1, t.end.timeIntervalSince(t.start)))
                        .frame(width: 130, height: 7)
                    Text(clearText(o, i)).font(.caption2.monospacedDigit()).foregroundStyle(Theme.muted).lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            Button { if !planned { onAdd(o) } else { selected = o.name } } label: {
                Image(systemName: planned ? "checkmark" : "plus").font(.system(size: 11, weight: .bold))
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(planned ? Theme.good.opacity(0.18) : Theme.accent.opacity(0.16)))
                    .foregroundStyle(planned ? Theme.good : Theme.accent)
            }
            .buttonStyle(.plain)
            .help(planned ? "On tonight's plan" : "Add to tonight's plan")
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(sel ? Theme.accent.opacity(0.12) : Color.clear))
        .contentShape(Rectangle())
        .onTapGesture { selected = o.name }
    }

    func clearText(_ o: TonightObject, _ i: Int?) -> String {
        if mode == .clearAt, let i, o.isClear(i, minClear: tonight!.minClear) {
            let run = Double(o.clearRun(from: i)) * tonight!.grid.step
            return "clear till \(Fmt.time(time.addingTimeInterval(run)))"
        }
        return Fmt.hm(o.clearMinutes) + " clear"
    }
}

// MARK: Plan

/// One line of tonight's plan.
struct PlanEntry: Identifiable {
    var target: PlanTarget
    var title: String?
    var kind: String
    var size: Double?
    var color: Color
    var minutes: Double
    var windows: String
    var pinned: Bool
    var id: String { target.name }
}

/// Tonight's plan: your picks, the app's suggestions around them, and how the night is shared.
struct PlanPanel: View {
    let entries: [PlanEntry]
    let plan: NightPlan?
    @Binding var autoFill: Bool
    @Binding var variety: AutoPlanner.Variety
    @Binding var avoidMoon: Bool
    @Binding var selected: String?
    let skippedCount: Int
    var onRemove: (String) -> Void
    var onKeep: (String) -> Void
    var onSkip: (String) -> Void
    var onWant: (String, Double) -> Void
    var onResetSkipped: () -> Void
    var onKeepAll: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 8) {
                Toggle(isOn: $autoFill) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Fill the night for me").font(.callout.weight(.semibold))
                        Text("Adds good targets around your picks whenever the sky's free.").font(.caption).foregroundStyle(Theme.muted)
                    }
                }
                .toggleStyle(.switch).controlSize(.small)
                if autoFill {
                    Picker("Share the night", selection: $variety) {
                        ForEach(AutoPlanner.Variety.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented).labelsHidden()
                    Text(varietyBlurb).font(.caption).foregroundStyle(Theme.faint)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(PlanStyle.ink.opacity(0.04)))

            if let plan {
                let used = plan.blocks.reduce(0) { $0 + $1.minutes }, night = plan.end.timeIntervalSince(plan.start) / 60
                HStack {
                    PlanLabel("\(entries.count) target\(entries.count == 1 ? "" : "s")")
                    Spacer()
                    Text("\(Fmt.hm(used)) of \(Fmt.hm(night)) imaging").font(.caption.monospacedDigit()).foregroundStyle(Theme.muted)
                }
            }
            ScrollView {
                VStack(spacing: 4) {
                    ForEach(entries) { e in row(e) }
                    if entries.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "sparkles").font(.title2).foregroundStyle(Theme.accent.opacity(0.7))
                            Text(autoFill ? "Nothing good stays in clear sky long enough tonight." : "Nothing planned yet.")
                                .font(.callout.weight(.medium))
                            Text("Find targets in Discover, or turn on “Fill the night for me”.")
                                .font(.caption).foregroundStyle(Theme.muted).multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity).padding(.vertical, 28)
                    }
                }
            }
            .scrollIndicators(.never)
            HStack(spacing: 12) {
                Toggle("Keep clear of the Moon", isOn: $avoidMoon).toggleStyle(.checkbox).font(.caption)
                    .help("Skip a target while the Moon is within 30° of it and more than 40 % lit — the bright sky washes out faint targets.")
                Spacer()
                if skippedCount > 0 {
                    Button("Show \(skippedCount) skipped", action: onResetSkipped).buttonStyle(.plain).font(.caption).foregroundStyle(Theme.accent)
                }
                if autoFill, entries.contains(where: { !$0.pinned }) {
                    Button("Keep all", action: onKeepAll).buttonStyle(.plain).font(.caption.weight(.semibold)).foregroundStyle(Theme.accent)
                        .help("Pin every suggestion so the plan stays exactly as it is")
                }
            }
        }
    }

    var varietyBlurb: String {
        switch variety {
        case .deep: "A few targets, hours each — the deepest pictures."
        case .balanced: "Four or five targets, two to three hours each."
        case .many: "Lots of targets, about an hour and a half each."
        }
    }

    func row(_ e: PlanEntry) -> some View {
        let sel = selected == e.target.name
        return HStack(spacing: 10) {
            RoundedRectangle(cornerRadius: 2).fill(e.color).frame(width: 4, height: 40)
            SkyCutoutView(coord: e.target.coord, fov: SkyCutouts.fov(for: e.size), px: 128)
                .frame(width: 42, height: 42).clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(e.target.name).font(.callout.weight(.semibold)).lineLimit(1)
                    if let t = e.title { Text(t).font(.caption).foregroundStyle(Theme.muted).lineLimit(1) }
                }
                HStack(spacing: 6) {
                    if e.pinned { Image(systemName: "pin.fill").font(.system(size: 8.5)).foregroundStyle(Theme.accent) }
                    else { Text("Suggested").font(.system(size: 9.5, weight: .semibold)).foregroundStyle(Theme.faint) }
                    if e.target.splitsFilters, let lp = e.target.lpMinutes {
                        Text("LP \(Fmt.hm(lp)) → IR-cut").font(.system(size: 9.5, weight: .bold)).lineLimit(1).fixedSize()
                            .padding(.horizontal, 5).padding(.vertical, 1.5)
                            .background(Capsule().fill(Theme.warm.opacity(0.16))).foregroundStyle(Theme.warm)
                            .help("LP first, then IR-cut — set on its page")
                    } else if let f = e.target.filter { FilterTag(filter: f) }
                    if let s = e.target.exposureSegments, !s.isEmpty {
                        Text(s.map { "\(Int($0.seconds)) s" }.joined(separator: " → ")).font(.system(size: 9.5, weight: .bold))
                            .padding(.horizontal, 5).padding(.vertical, 1.5)
                            .background(Capsule().fill(Theme.accent.opacity(0.14))).foregroundStyle(Theme.accent)
                            .help("Its own sub lengths for stretches of the night — set them on its page")
                    }
                    if e.target.isMosaic, let f = e.target.framing {
                        Text("\(Self.k(f.width))×\(Self.k(f.height)) mosaic").font(.system(size: 9.5, weight: .bold))
                            .padding(.horizontal, 5).padding(.vertical, 1.5)
                            .background(Capsule().fill(Theme.good.opacity(0.16))).foregroundStyle(Theme.good)
                    }
                    Text(e.windows.isEmpty ? "not in clear sky tonight" : e.windows).font(.caption.monospacedDigit())
                        .foregroundStyle(e.windows.isEmpty ? Theme.bad : Theme.muted).lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            VStack(alignment: .trailing, spacing: 3) {
                Text(Fmt.hm(e.minutes)).font(.callout.weight(.semibold).monospacedDigit())
                if !autoFill {
                    Stepper("want \(Fmt.hm(e.target.wantedMinutes))", value: Binding(get: { e.target.wantedMinutes }, set: { onWant(e.target.name, $0) }),
                            in: 30...600, step: 30)
                        .font(.caption2).foregroundStyle(Theme.faint).controlSize(.mini).fixedSize()
                }
            }
            Menu {
                if !e.pinned { Button("Keep on the plan") { onKeep(e.target.name) } }
                if e.pinned { Button("Remove", role: .destructive) { onRemove(e.target.name) } }
                else { Button("Skip tonight") { onSkip(e.target.name) } }
            } label: { Image(systemName: "ellipsis").frame(width: 20, height: 20) }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(sel ? Theme.accent.opacity(0.12) : PlanStyle.ink.opacity(0.025)))
        .contentShape(Rectangle())
        .onTapGesture { selected = e.target.name }
    }

    static func k(_ v: Double) -> String { v == v.rounded() ? String(Int(v)) : String(format: "%.1f", v) }
}
