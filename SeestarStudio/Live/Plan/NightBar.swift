import SwiftUI
import StudioCore

/// The night at a glance and the page's clock: twilight shading, when the Moon is up, every scheduled
/// block in its target's colour, and a playhead you drag (or play) to move the whole page through the night.
struct NightBar: View {
    let start: Date
    let end: Date
    let site: Site
    let blocks: [PlanBlock]
    let colorFor: (String) -> Color
    @Binding var time: Date
    @Binding var selected: String?
    @State private var playing = false
    @State private var samples: (sun: [Double], moon: [Double], lit: Double) = ([], [], 0)

    var total: TimeInterval { max(60, end.timeIntervalSince(start)) }

    var body: some View {
        HStack(spacing: 14) {
            Button { playing.toggle() } label: {
                Image(systemName: playing ? "pause.fill" : "play.fill").font(.system(size: 13, weight: .bold))
                    .frame(width: 34, height: 34)
                    .background(Circle().fill(Theme.accent.opacity(0.18)))
                    .foregroundStyle(Theme.accent)
            }
            .buttonStyle(.plain).help(playing ? "Pause" : "Play the night")
            GeometryReader { geo in bar(geo.size) }
                .frame(height: 64)
            VStack(alignment: .trailing, spacing: 3) {
                Text(Fmt.time(time)).font(.system(size: 22, weight: .semibold).monospacedDigit())
                Button("Now") { time = min(max(Date(), start), end) }
                    .buttonStyle(.plain).font(.caption.weight(.semibold)).foregroundStyle(Theme.accent)
                    .disabled(Date() > end)
            }
            .frame(width: 70, alignment: .trailing)
        }
        .task(id: start) { compute() }
        .task(id: playing) {
            guard playing else { return }
            if time >= end.addingTimeInterval(-60) { time = start }
            while playing && !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(40))
                time = time.addingTimeInterval(total / 300)            // the whole night in ~12 s
                if time >= end { time = end; playing = false }
            }
        }
    }

    func compute() {
        let n = 120
        let ds = (0...n).map { start.addingTimeInterval(total * Double($0) / Double(n)) }
        samples = (ds.map { Astro.sunAltitude(site: site, date: $0) },
                   ds.map { Astro.altAz(Astro.moon($0), site: site, date: $0).alt },
                   Astro.moonIllumination(start.addingTimeInterval(total / 2)))
    }

    func x(_ d: Date, _ w: CGFloat) -> CGFloat { w * CGFloat(d.timeIntervalSince(start) / total) }

    @ViewBuilder func bar(_ size: CGSize) -> some View {
        let w = size.width
        let skyH: CGFloat = 30, moonY: CGFloat = 34
        ZStack(alignment: .topLeading) {
            // Darkness: nautical twilight at the ends, astronomical night in the middle.
            Canvas { ctx, s in
                let n = samples.sun.count
                guard n > 1 else { return }
                let night = Theme.palette.id == "night"
                for i in 0..<(n - 1) {
                    let a = samples.sun[i]
                    let f = min(1, max(0, (-a - 12) / 6))          // 0 at −12°, 1 at −18° and below
                    let col = night ? Color(red: 0.25 * (1 - f) + 0.06, green: 0, blue: 0)
                                    : Color(red: 0.16 - 0.12 * f, green: 0.22 - 0.16 * f, blue: 0.42 - 0.3 * f)
                    let x0 = s.width * CGFloat(i) / CGFloat(n - 1), x1 = s.width * CGFloat(i + 1) / CGFloat(n - 1)
                    ctx.fill(Path(CGRect(x: x0, y: 0, width: x1 - x0 + 0.6, height: skyH)), with: .color(col))
                }
                // Moon above the horizon: a thin glowing strip, brighter the fuller it is.
                for i in 0..<(n - 1) where samples.moon[i] > 0 {
                    let x0 = s.width * CGFloat(i) / CGFloat(n - 1), x1 = s.width * CGFloat(i + 1) / CGFloat(n - 1)
                    ctx.fill(Path(CGRect(x: x0, y: moonY, width: x1 - x0 + 0.6, height: 3)),
                             with: .color(PlanStyle.ink.opacity(0.25 + 0.6 * samples.lit)))
                }
            }
            .frame(width: w, height: 40)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            // Scheduled blocks, in their targets' colours.
            ForEach(blocks) { b in
                let x0 = x(b.start, w), bw = max(3, x(b.end, w) - x0)
                RoundedRectangle(cornerRadius: 3)
                    .fill(colorFor(b.target).opacity(selected == nil || selected == b.target ? 0.95 : 0.35))
                    .frame(width: bw - 1.5, height: 14)
                    .overlay(alignment: .leading) {
                        if bw > 60 {
                            Text(b.target).font(.system(size: 9.5, weight: .bold)).lineLimit(1)
                                .foregroundStyle(.black.opacity(0.75)).padding(.leading, 5)
                        }
                    }
                    .offset(x: x0, y: 8)
                    .allowsHitTesting(false)
            }
            // Hour ticks and labels.
            ForEach(hourTicks, id: \.self) { h in
                Rectangle().fill(PlanStyle.ink.opacity(0.18)).frame(width: 1, height: 5).offset(x: x(h, w), y: 40)
                Text(AllSkyChart.hourLabel(h)).font(.system(size: 9.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(Theme.muted).fixedSize()
                    .offset(x: x(h, w) - 9, y: 46)
            }
            // Playhead.
            let px = x(time, w)
            Rectangle().fill(PlanStyle.ink).frame(width: 2, height: 46).offset(x: px - 1, y: -3)
                .shadow(color: .black.opacity(0.5), radius: 2)
            Circle().fill(PlanStyle.ink).frame(width: 10, height: 10).offset(x: px - 5, y: -7)
        }
        .frame(width: w, height: size.height, alignment: .topLeading)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0).onChanged { g in
            playing = false
            let f = min(1, max(0, g.location.x / w))
            time = start.addingTimeInterval(total * f)
        }.onEnded { g in
            // A click on a block (not a drag) also picks its target.
            guard hypot(g.translation.width, g.translation.height) < 3, g.location.y >= 6, g.location.y <= 24 else { return }
            if let b = blocks.first(where: { x($0.start, w) <= g.location.x && g.location.x <= x($0.end, w) }) { selected = b.target }
        })
    }

    var hourTicks: [Date] {
        guard var h = Calendar.current.nextDate(after: start, matching: DateComponents(minute: 0), matchingPolicy: .nextTime) else { return [] }
        var out = [Date]()
        while h < end { out.append(h); h = h.addingTimeInterval(3600) }
        return out
    }
}
