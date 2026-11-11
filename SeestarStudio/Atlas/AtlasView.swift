import SwiftUI
import StudioCore

struct Footprint: Identifiable {
    let id: String
    let stack: StackRecord
    let corners: [SkyCoord]
    let center: SkyCoord
}

struct AtlasView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @State private var center = SkyCoord(ra: 60, dec: 30)
    @State private var zoom: Double = 1.0           // 1 = ~120° across
    @State private var dragStart: SkyCoord?
    @State private var footprints: [Footprint] = []
    @State private var hover: Footprint?
    @State private var showLines = true
    @State private var showMessier = true
    @State private var showGrid = true
    @State private var search = ""

    private let stars = Catalogs.shared.brightStars
    private let lines = Catalogs.shared.constellationLines
    private let names = Catalogs.shared.constellationNames
    private let messier = Catalogs.shared.deepSky.filter { $0.M != nil }

    var body: some View {
        ZStack(alignment: .topLeading) {
            GeometryReader { geo in
                Canvas { ctx, size in draw(ctx, size) }
                    .background(RadialGradient(colors: [Color(red: 0.05, green: 0.07, blue: 0.13), Color(red: 0.01, green: 0.015, blue: 0.03)],
                                               center: .center, startRadius: 0, endRadius: max(geo.size.width, geo.size.height)))
                    .gesture(DragGesture()
                        .onChanged { g in
                            if dragStart == nil { dragStart = center }
                            let k = 2.0 / (scale(geo.size))
                            let s = dragStart!
                            var ra = s.ra + Double(g.translation.width) * k * 57.3 / max(0.2, cos(s.dec * .pi / 180))
                            ra = (ra.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360)
                            let dec = min(89.9, max(-89.9, s.dec + Double(g.translation.height) * k * 57.3))
                            center = SkyCoord(ra: ra, dec: dec)
                        }
                        .onEnded { _ in dragStart = nil })
                    .simultaneousGesture(MagnifyGesture().onChanged { v in zoom = min(40, max(0.5, zoom * (1 + (v.magnification - 1) * 0.08))) })
                    .onContinuousHover { phase in
                        if case .active(let p) = phase { hover = hitTest(p, geo.size) } else { hover = nil }
                    }
                    .onTapGesture { loc in
                        if let f = hitTest(loc, geo.size) { openWindow(id: "studio", value: f.stack.id) }
                    }
                    .onScrollWheel { dy in zoom = min(40, max(0.5, zoom * (dy > 0 ? 1.08 : 1 / 1.08))) }
            }
            controls.padding(20)
            if let h = hover {
                VStack(alignment: .leading, spacing: 4) {
                    Text(h.stack.target).font(.headline)
                    Text(h.stack.title).font(.caption).foregroundStyle(Theme.muted)
                    Text("\(Fmt.duration(h.stack.totalExposure)) · click to open").font(.caption2).foregroundStyle(Theme.accent)
                }
                .padding(10).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
                .padding(20).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            }
        }
        .task(id: model.stacks.map(\.id)) { await loadFootprints() }
    }

    var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Sky atlas").font(.largeTitle.weight(.bold))
            Text("Everything you've photographed, where it lives in the sky. Drag to look around, scroll to zoom.")
                .foregroundStyle(Theme.muted).frame(maxWidth: 360, alignment: .leading)
            HStack {
                TextField("Go to (e.g. M 31, NGC 7000)", text: $search).textFieldStyle(.roundedBorder).frame(width: 230)
                    .onSubmit { goTo(search) }
                Button("Go") { goTo(search) }
            }
            HStack {
                Toggle("Constellations", isOn: $showLines)
                Toggle("Messier", isOn: $showMessier)
                Toggle("Grid", isOn: $showGrid)
            }.toggleStyle(.button).controlSize(.small)
            if !footprints.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        ForEach(uniqueTargets) { f in
                            Button(f.stack.target) { withAnimation(.easeInOut(duration: 0.6)) { center = f.center; zoom = 12 } }
                                .buttonStyle(.bordered).controlSize(.small)
                        }
                    }
                }.frame(maxWidth: 520)
            }
        }
        .padding(16)
        .background(.ultraThinMaterial.opacity(0.6), in: RoundedRectangle(cornerRadius: 16))
    }

    /// One entry per target (prefer your own stacks over Seestar's).
    var uniqueTargets: [Footprint] {
        var seen = Set<String>(), out = [Footprint]()
        for f in footprints.sorted(by: { ($0.stack.kind == .seestar ? 1 : 0) < ($1.stack.kind == .seestar ? 1 : 0) }) where seen.insert(f.stack.target).inserted { out.append(f) }
        return out.sorted { $0.stack.target < $1.stack.target }
    }

    func goTo(_ name: String) {
        if let o = Catalogs.shared.resolve(name) {
            withAnimation(.easeInOut(duration: 0.6)) { center = o.coord; zoom = 10 }
        }
    }

    func loadFootprints() async {
        let stacks = model.stacks
        let fps: [Footprint] = await Task.detached {
            var out = [Footprint]()
            var seen = Set<String>()
            for s in stacks {
                guard let h = try? FITS.readHeader(s.fits), let w = WCS(header: h) else { continue }
                let W = h.int("NAXIS1") ?? 2160, H = h.int("NAXIS2") ?? 3840
                let key = "\(s.target)-\(Int(w.pixelToSky(Double(W) / 2, Double(H) / 2).ra * 20))"
                if seen.contains(key) && s.kind == .seestar { continue }
                seen.insert(key)
                out.append(Footprint(id: s.id, stack: s, corners: w.footprint(width: W, height: H),
                                     center: w.pixelToSky(Double(W) / 2, Double(H) / 2)))
            }
            return out
        }.value
        footprints = fps
        if let f = fps.first, dragStart == nil { center = f.center; zoom = 1.6 }
    }

    // MARK: Projection (stereographic, viewed from inside the sphere: east to the left)

    func scale(_ size: CGSize) -> Double { Double(min(size.width, size.height)) * 0.5 * zoom }

    func project(_ s: SkyCoord, _ size: CGSize) -> CGPoint? {
        let l = s.ra * .pi / 180, p = s.dec * .pi / 180, l0 = center.ra * .pi / 180, p0 = center.dec * .pi / 180
        let cosc = sin(p0) * sin(p) + cos(p0) * cos(p) * cos(l - l0)
        if cosc < -0.6 { return nil }
        let k = 2 / (1 + cosc)
        let x = -k * cos(p) * sin(l - l0)
        let y = k * (cos(p0) * sin(p) - sin(p0) * cos(p) * cos(l - l0))
        let sc = scale(size)
        return CGPoint(x: Double(size.width) / 2 + x * sc, y: Double(size.height) / 2 - y * sc)
    }

    func hitTest(_ p: CGPoint, _ size: CGSize) -> Footprint? {
        for f in footprints {
            let pts = f.corners.compactMap { project($0, size) }
            guard pts.count == 4 else { continue }
            var path = Path(); path.addLines(pts); path.closeSubpath()
            if path.contains(p) { return f }
            if let c = project(f.center, size), hypot(c.x - p.x, c.y - p.y) < 10 { return f }
        }
        return nil
    }

    func draw(_ ctx: GraphicsContext, _ size: CGSize) {
        // Grid
        if showGrid {
            for dec in stride(from: -80.0, through: 80, by: 20) {
                var path = Path(); var started = false
                for ra in stride(from: 0.0, through: 360, by: 3) {
                    if let p = project(SkyCoord(ra: ra, dec: dec), size) { if started { path.addLine(to: p) } else { path.move(to: p); started = true } } else { started = false }
                }
                ctx.stroke(path, with: .color(.white.opacity(dec == 0 ? 0.14 : 0.06)), lineWidth: 1)
            }
            for ra in stride(from: 0.0, to: 360, by: 30) {
                var path = Path(); var started = false
                for dec in stride(from: -88.0, through: 88, by: 3) {
                    if let p = project(SkyCoord(ra: ra, dec: dec), size) { if started { path.addLine(to: p) } else { path.move(to: p); started = true } } else { started = false }
                }
                ctx.stroke(path, with: .color(.white.opacity(0.06)), lineWidth: 1)
                if let p = project(SkyCoord(ra: ra, dec: 0), size) {
                    ctx.draw(Text("\(Int(ra / 15))h").font(.caption2).foregroundColor(.white.opacity(0.3)), at: CGPoint(x: p.x, y: p.y + 10))
                }
            }
        }
        // Constellations
        if showLines {
            for c in lines {
                for seg in c.l {
                    var path = Path(); var started = false
                    for pt in seg where pt.count >= 2 {
                        var ra = pt[0]; if ra < 0 { ra += 360 }
                        if let p = project(SkyCoord(ra: ra, dec: pt[1]), size) { if started { path.addLine(to: p) } else { path.move(to: p); started = true } } else { started = false }
                    }
                    ctx.stroke(path, with: .color(Theme.accent.opacity(0.22)), lineWidth: 1)
                }
            }
            for n in names where n.c.count >= 2 {
                var ra = n.c[0]; if ra < 0 { ra += 360 }
                if let p = project(SkyCoord(ra: ra, dec: n.c[1]), size) {
                    ctx.draw(Text(n.name.uppercased()).font(.system(size: 9, weight: .medium)).tracking(2).foregroundColor(Theme.accent.opacity(0.4)), at: p)
                }
            }
        }
        // Stars
        let magLimit = min(6.5, 4.5 + log2(zoom) * 0.9)
        for s in stars where s.vt <= magLimit {
            guard let p = project(SkyCoord(ra: s.ra, dec: s.dec), size), p.x > -10, p.y > -10, p.x < size.width + 10, p.y < size.height + 10 else { continue }
            let r = max(0.5, (magLimit + 0.8 - s.vt) * 0.85)
            let bv = s.bv
            let col = bv < 0 ? Color(red: 0.7, green: 0.8, blue: 1) : (bv > 1 ? Color(red: 1, green: 0.8, blue: 0.6) : Color(red: 1, green: 0.97, blue: 0.9))
            ctx.fill(Path(ellipseIn: CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r)), with: .color(col.opacity(0.92)))
            if zoom > 2.5, s.vt < 2.5, let name = Catalogs.shared.starNames[s.hip] {
                ctx.draw(Text(name).font(.caption2).foregroundColor(.white.opacity(0.55)), at: CGPoint(x: p.x + r + 4, y: p.y), anchor: .leading)
            }
        }
        // Messier
        if showMessier {
            for o in messier {
                guard let p = project(o.coord, size) else { continue }
                let r = max(3, (o.a ?? 5) / 60 * scale(size) * .pi / 180 / 2)
                ctx.stroke(Path(ellipseIn: CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r)), with: .color(Theme.warm.opacity(0.5)), lineWidth: 1)
                if zoom > 1.2 { ctx.draw(Text("M\(o.M!)").font(.caption2).foregroundColor(Theme.warm.opacity(0.7)), at: CGPoint(x: p.x, y: p.y - r - 7)) }
            }
        }
        // Your images
        var labelled = Set<String>()
        for f in footprints {
            let pts = f.corners.compactMap { project($0, size) }
            guard pts.count == 4 else { continue }
            var path = Path(); path.addLines(pts); path.closeSubpath()
            let isHover = hover?.id == f.id
            ctx.fill(path, with: .color(Theme.accent.opacity(isHover ? 0.35 : 0.16)))
            ctx.stroke(path, with: .color(Theme.accent.opacity(0.95)), lineWidth: isHover ? 2.5 : 1.5)
            if let c = project(f.center, size), labelled.insert(f.stack.target).inserted {
                ctx.draw(Text(f.stack.target).font(.caption.weight(.bold)).foregroundColor(.white), at: CGPoint(x: c.x, y: min(pts.map(\.y).min() ?? c.y, c.y) - 10))
            }
        }
    }
}

// Scroll-wheel support for SwiftUI on macOS.
struct ScrollWheelModifier: ViewModifier {
    let action: (CGFloat) -> Void
    func body(content: Content) -> some View {
        content.overlay(ScrollCatcher(action: action).allowsHitTesting(false))
    }
}

struct ScrollCatcher: NSViewRepresentable {
    let action: (CGFloat) -> Void
    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        context.coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { e in
            if let w = v.window, e.window == w {
                let p = v.convert(e.locationInWindow, from: nil)
                if v.bounds.contains(p) { action(e.scrollingDeltaY) }
            }
            return e
        }
        return v
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
    func makeCoordinator() -> C { C() }
    final class C { var monitor: Any?; deinit { if let m = monitor { NSEvent.removeMonitor(m) } } }
}

extension View {
    func onScrollWheel(_ action: @escaping (CGFloat) -> Void) -> some View { modifier(ScrollWheelModifier(action: action)) }
}
