import SwiftUI
import StudioCore

/// One object's path across the night, for the chart.
struct ChartTrack {
    var name: String
    var color: Color
    var points: [(date: Date, h: AltAz, clear: Bool)]
    var scheduled: [(Date, Date)]
    var planned: Bool
}

/// An object worth a look, where it is at the chart's time.
struct ChartMarker {
    var name: String
    var h: AltAz
    var clear: Bool
    var label: Bool
}

struct ChartLayers: Equatable {
    var stars = true
    var suggestions = true
    var paths = true
}

/// Looking straight up from the scope: the horizon map, the real sky (stars and constellations) turning
/// through the night, what's worth imaging and whether it's in clear sky — all at the chosen time.
struct AllSkyChart: View {
    enum Paint: Hashable { case off, clear, blocked }
    static var clearColor: Color { Color(red: Theme.palette.chartClear.0, green: Theme.palette.chartClear.1, blue: Theme.palette.chartClear.2) }
    static var blockedColor: Color { Color(red: Theme.palette.chartBlocked.0, green: Theme.palette.chartBlocked.1, blue: Theme.palette.chartBlocked.2) }
    static var unknownColor: Color { Color(red: Theme.palette.chartUnknown.0, green: Theme.palette.chartUnknown.1, blue: Theme.palette.chartUnknown.2) }

    let map: HorizonMap?
    let site: Site?
    let time: Date
    let tracks: [ChartTrack]
    let markers: [ChartMarker]
    let selected: String?
    let scope: RigStatus?
    let paint: Paint
    let layers: ChartLayers
    @Binding var hover: AltAz?
    var onEdit: (HorizonMap) -> Void
    var onPaintEnded: () -> Void
    var onPick: (String?, Date?) -> Void

    @State private var image: CGImage?

    static let stars: [CatalogStar] = Catalogs.shared.brightStars.filter { $0.vt <= 4.6 }
    static let lines = Catalogs.shared.constellationLines
    static let names = Catalogs.shared.constellationNames

    var night: Bool { Theme.palette.id == "night" }

    var body: some View {
        GeometryReader { geo in
            let size = min(geo.size.width, geo.size.height)
            let R = size / 2 - 34, c = CGPoint(x: geo.size.width / 2, y: geo.size.height / 2)
            ZStack {
                Circle()
                    .fill(RadialGradient(colors: night ? [.black, Color(red: 0.1, green: 0, blue: 0)]
                                                       : [Color(red: 0.02, green: 0.03, blue: 0.08), Color(red: 0.06, green: 0.1, blue: 0.2)],
                                         center: .center, startRadius: 0, endRadius: R))
                    .frame(width: 2 * R, height: 2 * R).position(c)
                Canvas { ctx, _ in drawSky(ctx, c: c, R: R) }
                    .allowsHitTesting(false)
                if let image {
                    Image(decorative: image, scale: 1).resizable().frame(width: 2 * R, height: 2 * R).position(c)
                }
                Canvas { ctx, _ in draw(ctx, c: c, R: R) }
                    .allowsHitTesting(false)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { g in if paint != .off { paintAt(g.location, c: c, R: R) } }
                .onEnded { g in
                    if paint != .off { onPaintEnded(); return }
                    if hypot(g.translation.width, g.translation.height) < 4 { pick(g.location, c: c, R: R) }
                })
            .onContinuousHover { phase in
                if case .active(let p) = phase { hover = Self.altAz(p, c: c, R: R) } else { hover = nil }
            }
        }
        .task(id: map?.cells.hashValue) { await render() }
    }

    // MARK: Drawing

    /// The real sky at this moment, under the obstructions.
    func drawSky(_ ctx: GraphicsContext, c: CGPoint, R: Double) {
        func pt(_ h: AltAz) -> CGPoint { Self.point(alt: h.alt, az: h.az, c: c, R: R) }
        let ink = PlanStyle.ink

        if layers.stars, let site {
            let lst = Astro.lst(time, longitude: site.longitude), lat = site.latitude * .pi / 180
            func h(_ ra: Double, _ dec: Double) -> AltAz {
                let ha = (lst - ra) * .pi / 180, d = dec * .pi / 180
                let alt = asin(max(-1, min(1, sin(d) * sin(lat) + cos(d) * cos(lat) * cos(ha))))
                let az = atan2(-cos(d) * sin(ha), sin(d) * cos(lat) - cos(d) * sin(lat) * cos(ha))
                return AltAz(alt: alt * 180 / .pi, az: Astro.norm360(az * 180 / .pi))
            }
            var lines = Path()
            for con in Self.lines { for seg in con.l {
                var last: AltAz? = nil
                for p in seg where p.count >= 2 {
                    let q = h(p[0] < 0 ? p[0] + 360 : p[0], p[1])
                    if let l = last, l.alt > -2, q.alt > -2 { lines.move(to: pt(l)); lines.addLine(to: pt(q)) }
                    last = q
                }
            } }
            ctx.stroke(lines, with: .color(ink.opacity(0.13)), lineWidth: 0.8)
            for n in Self.names where n.c.count >= 2 {
                let q = h(n.c[0] < 0 ? n.c[0] + 360 : n.c[0], n.c[1])
                guard q.alt > 8 else { continue }
                ctx.draw(Text(n.name.uppercased()).font(.system(size: 7.5, weight: .medium)).tracking(1.5)
                            .foregroundStyle(ink.opacity(0.2)), at: pt(q))
            }
            for s in Self.stars {
                let q = h(s.ra, s.dec)
                guard q.alt > 0 else { continue }
                let p = pt(q), r = max(0.5, 2.6 - 0.42 * s.vt)
                ctx.fill(Path(ellipseIn: CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r)),
                         with: .color(ink.opacity(min(0.95, 0.35 + 0.13 * (5 - s.vt)))))
            }
        }
    }

    func draw(_ ctx: GraphicsContext, c: CGPoint, R: Double) {
        func pt(_ h: AltAz) -> CGPoint { Self.point(alt: h.alt, az: h.az, c: c, R: R) }
        let ink = PlanStyle.ink

        // Altitude rings: horizon, the 25° imaging floor (dashed), 45°, 70°.
        for a in [0.0, 25, 45, 70] {
            let r = R * (1 - a / 90)
            let ring = Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r))
            if a == 25 { ctx.stroke(ring, with: .color(ink.opacity(0.25)), style: StrokeStyle(lineWidth: 1, dash: [2, 4])) }
            else { ctx.stroke(ring, with: .color(ink.opacity(a == 0 ? 0.45 : 0.08)), lineWidth: a == 0 ? 1.2 : 0.8) }
            if a > 0 {
                ctx.draw(Text("\(Int(a))°").font(.system(size: 8.5, weight: .medium)).foregroundStyle(ink.opacity(0.4)),
                         at: pt(AltAz(alt: a, az: 200)) + CGPoint(x: 0, y: -6))
            }
        }
        for az in stride(from: 0.0, to: 360, by: 10) {
            let major = az.truncatingRemainder(dividingBy: 30) == 0
            var p = Path(); p.move(to: pt(AltAz(alt: 0, az: az))); p.addLine(to: pt(AltAz(alt: major ? -3.5 : -1.8, az: az)))
            ctx.stroke(p, with: .color(ink.opacity(major ? 0.5 : 0.25)), lineWidth: 1)
        }
        for (label, az) in [("N", 0.0), ("E", 90), ("S", 180), ("W", 270)] {
            ctx.draw(Text(label).font(.system(size: 12, weight: .bold)).foregroundStyle(ink.opacity(0.9)), at: pt(AltAz(alt: -8, az: az)))
        }

        // Paths across the night.
        if layers.paths {
            let cal = Calendar.current
            for tr in tracks {
                let isSel = tr.name == selected
                let dim = selected != nil && !isSel
                for (s, e) in tr.scheduled {
                    var band = Path(), started = false
                    for q in tr.points where q.date >= s && q.date <= e && q.h.alt > 0 {
                        if started { band.addLine(to: pt(q.h)) } else { band.move(to: pt(q.h)); started = true }
                    }
                    ctx.stroke(band, with: .color(tr.color.opacity(dim ? 0.12 : 0.28)), style: StrokeStyle(lineWidth: isSel ? 13 : 10, lineCap: .round, lineJoin: .round))
                }
                var last: (CGPoint, Bool)? = nil
                for q in tr.points {
                    guard q.h.alt > 0 else { last = nil; continue }
                    let p = pt(q.h)
                    if let (lp, lok) = last {
                        var seg = Path(); seg.move(to: lp); seg.addLine(to: p)
                        let ok = lok && q.clear
                        ctx.stroke(seg, with: .color((ok ? tr.color : Theme.bad).opacity(dim ? 0.25 : (ok ? 1 : 0.7))),
                                   style: StrokeStyle(lineWidth: isSel ? 3 : 2, lineCap: .round, dash: ok ? [] : [3, 3]))
                    }
                    last = (p, q.clear)
                }
                for q in tr.points where q.h.alt > 0 && cal.component(.minute, from: q.date) < 5 {
                    let p = pt(q.h)
                    ctx.fill(Path(ellipseIn: CGRect(x: p.x - 1.8, y: p.y - 1.8, width: 3.6, height: 3.6)), with: .color(ink.opacity(dim ? 0.2 : 0.75)))
                    if isSel {
                        ctx.draw(Text(Self.hourLabel(q.date)).font(.system(size: 9, weight: .semibold)).foregroundStyle(ink.opacity(0.85)),
                                 at: p + CGPoint(x: 0, y: 10))
                    }
                }
            }
        }

        // Planned targets get their labels first; everything else only where there's room.
        var placed: [CGRect] = []
        for tr in tracks {
            if let q = Self.sample(tr, at: time), q.h.alt > -2 {
                let p = pt(AltAz(alt: max(0, q.h.alt), az: q.h.az))
                placed.append(CGRect(x: p.x - 30, y: p.y - 24, width: 60, height: 30))
            }
        }
        func room(_ r: CGRect) -> Bool {
            if placed.contains(where: { $0.intersects(r) }) { return false }
            placed.append(r); return true
        }
        // Suggestions at this moment: filled when in clear sky, hollow when something's in the way.
        if layers.suggestions {
            for m in markers where m.h.alt > 0 {
                let p = pt(m.h), r = 3.2
                let rect = CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r)
                if m.clear { ctx.fill(Path(ellipseIn: rect), with: .color(Theme.good.opacity(0.9))) }
                else { ctx.stroke(Path(ellipseIn: rect), with: .color(ink.opacity(0.35)), lineWidth: 1) }
                if m.label && m.clear, room(CGRect(x: p.x - Double(m.name.count) * 3, y: p.y - 16, width: Double(m.name.count) * 6, height: 12)) {
                    ctx.draw(Text(m.name).font(.system(size: 9, weight: .medium)).foregroundStyle(ink.opacity(0.7)),
                             at: p + CGPoint(x: 0, y: -10))
                }
            }
        }

        // The Moon, lit side and all.
        if let site {
            let mh = Astro.altAz(Astro.moon(time), site: site, date: time)
            if mh.alt > 0 {
                let p = pt(mh), lit = Astro.moonIllumination(time), r = 9.0
                let disc = Path(ellipseIn: CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r))
                ctx.fill(Path(ellipseIn: CGRect(x: p.x - r * 2.4, y: p.y - r * 2.4, width: r * 4.8, height: r * 4.8)),
                         with: .radialGradient(Gradient(colors: [ink.opacity(0.25 * lit), .clear]), center: p, startRadius: r, endRadius: r * 2.4))
                ctx.fill(disc, with: .color(ink.opacity(0.18 + 0.72 * lit)))
                ctx.stroke(disc, with: .color(ink.opacity(0.6)), lineWidth: 1)
                ctx.draw(Text("Moon \(Int((lit * 100).rounded()))%").font(.system(size: 9, weight: .medium)).foregroundStyle(ink.opacity(0.7)),
                         at: p + CGPoint(x: 0, y: 17))
            }
        }

        // Planned targets (and the selected object) where they are now.
        for tr in tracks {
            guard let q = Self.sample(tr, at: time), q.h.alt > -2 else { continue }
            let p = pt(AltAz(alt: max(0, q.h.alt), az: q.h.az))
            let isSel = tr.name == selected
            let r: Double = isSel ? 7.5 : 6
            let rect = CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r)
            let up = q.h.alt >= 25
            ctx.fill(Path(ellipseIn: rect), with: .color(up && q.clear ? tr.color : tr.color.opacity(0.25)))
            ctx.stroke(Path(ellipseIn: rect), with: .color(isSel ? ink : .black.opacity(0.6)), lineWidth: isSel ? 2 : 1)
            if isSel {
                ctx.stroke(Path(ellipseIn: rect.insetBy(dx: -5, dy: -5)), with: .color(ink.opacity(0.5)), lineWidth: 1)
            }
            let label = Text(tr.name).font(.system(size: 11, weight: isSel ? .bold : .semibold)).foregroundStyle(ink)
            ctx.draw(label, at: p + CGPoint(x: 0, y: -r - 9))
        }

        if let s = scope, !s.armClosed, let alt = s.altitude, let az = s.azimuth {
            let p = pt(AltAz(alt: alt, az: az))
            ctx.stroke(Path(ellipseIn: CGRect(x: p.x - 10, y: p.y - 10, width: 20, height: 20)), with: .color(Theme.accent), lineWidth: 2)
            var cross = Path()
            for (dx, dy) in [(-1.0, 0.0), (1, 0), (0, -1), (0, 1)] {
                cross.move(to: p + CGPoint(x: dx * 10, y: dy * 10)); cross.addLine(to: p + CGPoint(x: dx * 15, y: dy * 15))
            }
            ctx.stroke(cross, with: .color(Theme.accent), lineWidth: 2)
        }
    }

    static func hourLabel(_ d: Date) -> String {
        let f = DateFormatter(); f.dateFormat = "ha"; f.amSymbol = "a"; f.pmSymbol = "p"
        return f.string(from: d)
    }

    static func sample(_ tr: ChartTrack, at t: Date) -> (date: Date, h: AltAz, clear: Bool)? {
        tr.points.min { abs($0.date.timeIntervalSince(t)) < abs($1.date.timeIntervalSince(t)) }
    }

    /// Click: the nearest planned target, suggestion or path point (a path point also moves the time there).
    func pick(_ loc: CGPoint, c: CGPoint, R: Double) {
        func d(_ h: AltAz) -> Double { let p = Self.point(alt: h.alt, az: h.az, c: c, R: R); return hypot(p.x - loc.x, p.y - loc.y) }
        var best: (String, Date?, Double)? = nil
        for tr in tracks { if let q = Self.sample(tr, at: time), q.h.alt > 0, d(q.h) < 14, d(q.h) < (best?.2 ?? .infinity) { best = (tr.name, nil, d(q.h)) } }
        if best == nil, layers.suggestions {
            for m in markers where m.h.alt > 0 && d(m.h) < 9 && d(m.h) < (best?.2 ?? .infinity) { best = (m.name, nil, d(m.h)) }
        }
        if best == nil, layers.paths {
            for tr in tracks { for q in tr.points where q.h.alt > 0 && d(q.h) < 8 && d(q.h) < (best?.2 ?? .infinity) { best = (tr.name, q.date, d(q.h)) } }
        }
        onPick(best?.0, best?.1)
    }

    /// Looking up from below: north at the top, east on the LEFT.
    static func point(alt: Double, az: Double, c: CGPoint, R: Double) -> CGPoint {
        let r = R * (1 - alt / 90), a = az * .pi / 180
        return CGPoint(x: c.x - r * sin(a), y: c.y - r * cos(a))
    }

    static func altAz(_ p: CGPoint, c: CGPoint, R: Double) -> AltAz {
        let dx = Double(p.x - c.x), dy = Double(p.y - c.y)   // Double, not CGFloat: older Swift finds `*` ambiguous
        return AltAz(alt: 90 * (1 - hypot(dx, dy) / R), az: Astro.norm360(atan2(-dx, -dy) * 180 / .pi))
    }

    func paintAt(_ p: CGPoint, c: CGPoint, R: Double) {
        guard paint != .off, var m = map else { return }
        let h = Self.altAz(p, c: c, R: R)
        guard h.alt >= 0 else { return }
        m.paint(alt: h.alt, az: h.az, radius: 2, clear: paint == .clear)
        onEdit(m)
    }

    /// Trees and roofs as a dark silhouette with a hint of the palette's "blocked" colour.
    nonisolated static func silhouette(_ p: ThemePalette) -> RGB {
        p.id == "night" ? (0.07, 0.0, 0.0) : (0.105, 0.09, 0.095)
    }
    static var silhouetteColor: Color { let s = silhouette(Theme.palette); return Color(red: s.0, green: s.1, blue: s.2) }

    func render() async {
        guard let map else { image = nil; return }
        let p = Theme.palette
        image = await Task.detached(priority: .userInitiated) {
            Self.renderImage(map, size: 900, blocked: Self.silhouette(p), unknown: p.chartUnknown)
        }.value
    }

    /// The obstructions as an overlay: open sky left transparent (the real sky shows through), blocked sky
    /// a dark silhouette, never-surveyed sky greyed.
    nonisolated static func renderImage(_ map: HorizonMap, size N: Int, blocked: RGB, unknown: RGB) -> CGImage? {
        var px = [UInt8](repeating: 0, count: N * N * 4)
        let R = Double(N) / 2, c = CGPoint(x: R, y: R)
        for y in 0..<N {
            for x in 0..<N {
                let h = altAz(CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5), c: c, R: R)
                guard h.alt >= 0 else { continue }
                let i = (y * N + x) * 4
                let (col, a): (RGB, Double)
                if let v = map.clear(alt: h.alt, az: h.az) { (col, a) = (blocked, 0.94 * (1 - v)) }
                else { (col, a) = (unknown, 0.55) }
                // premultiplied
                px[i] = UInt8(255 * col.0 * a); px[i + 1] = UInt8(255 * col.1 * a); px[i + 2] = UInt8(255 * col.2 * a)
                px[i + 3] = UInt8(255 * a)
            }
        }
        guard let prov = CGDataProvider(data: Data(px) as CFData) else { return nil }
        return CGImage(width: N, height: N, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: N * 4, space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: prov,
                       decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

extension CGPoint {
    static func + (a: CGPoint, b: CGPoint) -> CGPoint { CGPoint(x: a.x + b.x, y: a.y + b.y) }
}
