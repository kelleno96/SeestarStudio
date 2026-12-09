import SwiftUI
import StudioCore

/// Shared look for plan mode: target colours, section labels, chips and the clear-sky sparkline.
@MainActor
enum PlanStyle {
    /// One colour per planned target, used on the chart, the night bar, the schedule and the list.
    static func color(_ i: Int) -> Color {
        if Theme.palette.id == "night" {
            let reds: [Color] = [Color(red: 1, green: 0.3, blue: 0.25), Color(red: 0.75, green: 0.12, blue: 0.1),
                                 Color(red: 1, green: 0.55, blue: 0.45), Color(red: 0.55, green: 0.05, blue: 0.05)]
            return reds[i % reds.count]
        }
        let hues: [Color] = [Color(red: 0.36, green: 0.78, blue: 0.95), Color(red: 1.0, green: 0.62, blue: 0.38),
                             Color(red: 0.72, green: 0.56, blue: 1.0), Color(red: 0.45, green: 0.88, blue: 0.62),
                             Color(red: 1.0, green: 0.46, blue: 0.66), Color(red: 0.98, green: 0.84, blue: 0.4),
                             Color(red: 0.4, green: 0.62, blue: 1.0), Color(red: 0.62, green: 0.9, blue: 0.9)]
        return hues[i % hues.count]
    }

    /// Light-on-dark ink for charts: white in Studio, red in night vision.
    static var ink: Color { Theme.palette.id == "night" ? Theme.fg : .white }
}

/// Small uppercase label over a group of controls.
struct PlanLabel: View {
    let text: String
    init(_ t: String) { text = t }
    var body: some View {
        Text(text.uppercased()).font(.system(size: 10, weight: .semibold)).tracking(1.1).foregroundStyle(Theme.faint)
    }
}

/// A selectable capsule.
struct PlanChip: View {
    let text: String
    var icon: String? = nil
    let on: Bool
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let icon { Image(systemName: icon).font(.system(size: 9, weight: .semibold)) }
                Text(text)
            }
            .font(.caption.weight(.medium))
            .padding(.horizontal, 9).padding(.vertical, 4)
            .background(Capsule().fill(on ? Theme.accent.opacity(0.22) : PlanStyle.ink.opacity(0.05)))
            .overlay(Capsule().stroke(on ? Theme.accent.opacity(0.6) : Theme.stroke))
            .foregroundStyle(on ? Theme.accent : Theme.muted)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

/// Tiny stat: icon, value, caption.
struct PlanStat: View {
    let icon: String
    let value: String
    let caption: String
    var tint: Color = Theme.accent
    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: icon).font(.system(size: 15, weight: .medium)).foregroundStyle(tint).frame(width: 20)
            VStack(alignment: .leading, spacing: 1) {
                Text(value).font(.callout.weight(.semibold).monospacedDigit())
                Text(caption).font(.caption2).foregroundStyle(Theme.muted)
            }
        }
    }
}

/// When an object is in clear sky through the night, at a glance: clear stretches lit, the rest dim,
/// with a tick at the chosen time.
struct ClearSparkline: View {
    let clear: [Float]
    let alt: [Float]
    let minClear: Double
    var playhead: Double? = nil          // 0…1 through the night
    var tint: Color = Theme.good

    var body: some View {
        Canvas { ctx, size in
            let n = max(1, clear.count), w = size.width / CGFloat(n), h = size.height
            ctx.fill(Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: h / 2), with: .color(PlanStyle.ink.opacity(0.06)))
            var i = 0
            while i < clear.count {
                let ok = clear[i] >= Float(minClear)
                let up = alt[i] > 0
                var j = i
                while j < clear.count, (clear[j] >= Float(minClear)) == ok, (alt[j] > 0) == up { j += 1 }
                let r = CGRect(x: CGFloat(i) * w, y: 0, width: CGFloat(j - i) * w, height: h)
                if ok { ctx.fill(Path(roundedRect: r, cornerRadius: h / 2), with: .color(tint)) }
                else if up { ctx.fill(Path(roundedRect: r.insetBy(dx: 0, dy: h * 0.3), cornerRadius: h / 4), with: .color(Theme.bad.opacity(0.35))) }
                i = j
            }
            if let p = playhead, p >= 0, p <= 1 {
                let x = size.width * p
                ctx.fill(Path(CGRect(x: x - 0.75, y: -2, width: 1.5, height: h + 4)), with: .color(PlanStyle.ink.opacity(0.9)))
            }
        }
    }
}

struct FilterTag: View {
    let filter: String
    var body: some View {
        Text(filter == "LP" ? "LP" : "IR-cut")
            .font(.system(size: 9.5, weight: .bold)).lineLimit(1).fixedSize()
            .padding(.horizontal, 5).padding(.vertical, 1.5)
            .background(Capsule().fill((filter == "LP" ? Theme.warm : Theme.accent).opacity(0.16)))
            .foregroundStyle(filter == "LP" ? Theme.warm : Theme.accent)
    }
}

extension Fmt {
    /// "3h 10m" / "45m", no seconds.
    static func hm(_ minutes: Double) -> String {
        let m = Int(minutes.rounded())
        if m <= 0 { return "—" }
        return m >= 60 ? (m % 60 == 0 ? "\(m / 60)h" : "\(m / 60)h \(m % 60)m") : "\(m)m"
    }
    static func dayTitle(_ d: Date) -> String {
        let f = DateFormatter(); f.dateFormat = "EEEE, MMMM d"
        return f.string(from: d)
    }
}
