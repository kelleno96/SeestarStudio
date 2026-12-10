import SwiftUI
import StudioCore

/// Frame a target on a real picture of the sky: the Seestar's field drawn the way it will lie on the sky
/// (alt-az: turned towards the zenith; wedge: along declination), dragged to re-centre, turned, and grown
/// up to 2 × 2 panels for a mosaic.
struct FramingEditor: View {
    let coord: SkyCoord
    let objectSize: Double?           // arcminutes
    /// The way one frame lies on the sky at the moment shown (position angle, degrees).
    let frameAngle: Double
    @Binding var equatorial: Bool
    let when: Date
    @Binding var framing: Framing?

    @State private var dragStart: Framing?
    var f: Framing { framing ?? Framing(angle: frameAngle) }
    var panels: [(east: Double, north: Double)] { f.layout(frameAngle: frameAngle) }

    /// Field of the picture, in degrees.
    var fov: Double {
        let need = max(f.extentRadius * 2 * 1.15, (objectSize ?? 0) / 60 * 1.3)
        // A few fixed steps, so the picture isn't re-fetched on every tweak; big enough for a 2 × 2 mosaic
        // on the wider-field Seestars (about 2.5° × 4.5°).
        for step in [1.8, 3.2, 4.5, 6.0] where need <= step * 0.97 { return step }
        return 7
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            GeometryReader { geo in
                let W = geo.size.width
                ZStack {
                    SkyCutoutView(coord: coord, fov: fov, px: 512)
                    Canvas { ctx, size in draw(ctx, size) }.allowsHitTesting(false)
                }
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Theme.stroke))
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 1)
                    .onChanged { g in
                        let base = dragStart ?? f
                        if dragStart == nil { dragStart = base }
                        let scale = W / (fov * 60)                         // px per arcminute
                        var n = base
                        n.offsetEast = base.offsetEast - g.translation.width / scale   // east is left
                        n.offsetNorth = base.offsetNorth - g.translation.height / scale
                        let lim = fov * 60 / 2
                        n.offsetEast = max(-lim, min(lim, n.offsetEast)); n.offsetNorth = max(-lim, min(lim, n.offsetNorth))
                        framing = n
                    }
                    .onEnded { _ in dragStart = nil })
                .overlay(alignment: .topLeading) {
                    HStack(spacing: 6) {
                        Text("N ↑  E ←").font(.system(size: 9.5, weight: .semibold))
                        Text(String(format: "%.1f°", fov)).font(.system(size: 9.5).monospacedDigit())
                    }
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(.black.opacity(0.55), in: Capsule()).foregroundStyle(.white.opacity(0.85))
                    .padding(8)
                }
                .overlay(alignment: .bottomLeading) {
                    Text(panels.count == 1 ? "One frame" : "\(panels.count)-panel mosaic")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(.black.opacity(0.55), in: Capsule()).foregroundStyle(.white.opacity(0.9))
                        .padding(8)
                }
            }
            .aspectRatio(1, contentMode: .fit)
            .frame(maxWidth: 320, maxHeight: 320)
            .frame(maxWidth: .infinity)

            controls
        }
    }

    @ViewBuilder var controls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text("Size").font(.caption).foregroundStyle(Theme.muted).frame(width: 44, alignment: .leading)
                sizePicker("Across", value: \.width)
                Text("×").foregroundStyle(Theme.faint)
                sizePicker("Along", value: \.height)
                Spacer()
                if let fit = fitSize, framing?.width != fit.0 || framing?.height != fit.1 {
                    Button("Fit object") { var n = f; n.width = fit.0; n.height = fit.1; framing = n }
                        .buttonStyle(.plain).font(.caption.weight(.semibold)).foregroundStyle(Theme.accent)
                        .help("Make the picture big enough for the whole object")
                }
            }
            HStack(spacing: 10) {
                Text("Turn").font(.caption).foregroundStyle(Theme.muted).frame(width: 44, alignment: .leading)
                Slider(value: Binding(get: { Self.norm180(f.angle) }, set: { var n = f; n.angle = $0; framing = n }), in: 0...180)
                    .controlSize(.small)
                Text(String(format: "%3.0f°", Self.norm180(f.angle))).font(.caption.monospacedDigit()).foregroundStyle(Theme.muted)
                    .frame(width: 34, alignment: .trailing)
                Button("Match scope") { var n = f; n.angle = frameAngle; framing = n }
                    .buttonStyle(.plain).font(.caption.weight(.semibold)).foregroundStyle(Theme.accent)
                    .help("Turn the picture to lie the way the camera does, so each panel is used fully")
            }
            if f.misalignment(frameAngle: frameAngle) > 12 {
                Label("Turned \(Int(f.misalignment(frameAngle: frameAngle).rounded()))° from the camera, so the frames don't fill the corners. Match scope tiles it exactly.",
                      systemImage: "exclamationmark.triangle")
                    .font(.caption2).foregroundStyle(Theme.warm).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                PlanLabel("Mount")
                Picker("Mount", selection: $equatorial) {
                    Text("Alt-az").tag(false)
                    Text("Wedge (EQ)").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                .help("How the scope is set up. On alt-az the frame turns with the sky through the night; on the wedge it stays lined up with north. Connecting to the scope sets this from what it reports.")
                Spacer(minLength: 0)
            }
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: equatorial ? "globe.americas" : "arrow.triangle.2.circlepath").font(.caption2).foregroundStyle(Theme.faint)
                Text(note).font(.caption2).foregroundStyle(Theme.faint).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if framing != nil {
                    Button("Reset") { framing = nil }.buttonStyle(.plain).font(.caption.weight(.semibold)).foregroundStyle(Theme.muted)
                }
            }
        }
    }

    var note: String {
        let (w, h) = f.size
        let size = String(format: "%.0f′ × %.0f′", w, h)
        return equatorial
            ? "\(size). On the wedge the frame stays lined up with north all night. Drag the picture to re-centre."
            : "\(size). On alt-az the frame turns with the sky; shown as it lies at \(Fmt.time(when)). Drag the picture to re-centre."
    }

    func sizePicker(_ label: String, value: WritableKeyPath<Framing, Double>) -> some View {
        Picker(label, selection: Binding(get: { f[keyPath: value] }, set: { var n = f; n[keyPath: value] = $0; framing = n })) {
            Text("1").tag(1.0); Text("1.5").tag(1.5); Text("2").tag(2.0)
        }
        .pickerStyle(.segmented).labelsHidden().fixedSize()
        .help(label == "Across" ? "Panels across the short side of the frame" : "Panels along the long side of the frame")
    }

    /// The smallest size (in the 1 / 1.5 / 2 steps) that holds the object, if it's bigger than one frame.
    var fitSize: (Double, Double)? {
        guard let s = objectSize, s > Framing.fieldLong * 0.9 else { return nil }
        let need = s * 1.1
        func steps(_ frame: Double) -> Double {
            for k in [1.0, 1.5, 2.0] where frame * (1 + (k - 1) * (1 - Framing.overlap)) >= need { return k }
            return 2
        }
        return (steps(Framing.fieldShort), steps(Framing.fieldLong))
    }

    static func norm180(_ a: Double) -> Double { let r = a.truncatingRemainder(dividingBy: 180); return r < 0 ? r + 180 : r }

    // MARK: Drawing

    func draw(_ ctx: GraphicsContext, _ size: CGSize) {
        let scale = size.width / (fov * 60)                       // px per arcminute
        let c = CGPoint(x: size.width / 2, y: size.height / 2)
        func p(_ e: Double, _ n: Double) -> CGPoint { CGPoint(x: c.x - e * scale, y: c.y - n * scale) }
        func rect(_ e: Double, _ n: Double, w: Double, h: Double, angle: Double) -> Path {
            let a = angle * .pi / 180
            let up = (e: sin(a), n: cos(a)), right = (e: cos(a), n: -sin(a))
            var path = Path()
            let corners = [(-0.5, -0.5), (0.5, -0.5), (0.5, 0.5), (-0.5, 0.5)].map { sx, sy in
                p(e + sx * w * right.e + sy * h * up.e, n + sx * w * right.n + sy * h * up.n)
            }
            path.addLines(corners); path.closeSubpath()
            return path
        }
        let accent = Theme.palette.id == "night" ? Theme.fg : Color(red: 1, green: 0.84, blue: 0.35)

        // Each frame the scope will take.
        for (i, q) in panels.enumerated() {
            let r = rect(q.east, q.north, w: Framing.fieldShort, h: Framing.fieldLong, angle: frameAngle)
            ctx.fill(r, with: .color(accent.opacity(0.06)))
            ctx.stroke(r, with: .color(accent.opacity(panels.count == 1 ? 0.95 : 0.7)), lineWidth: panels.count == 1 ? 1.6 : 1.1)
            if panels.count > 1 {
                ctx.draw(Text("\(i + 1)").font(.system(size: 10, weight: .bold)).foregroundStyle(accent.opacity(0.85)), at: p(q.east, q.north))
            }
        }
        // The picture you asked for, when it differs from a single frame.
        let (w, h) = f.size
        if panels.count > 1 || abs(Self.norm180(f.angle - frameAngle)) > 0.5 {
            ctx.stroke(rect(f.offsetEast, f.offsetNorth, w: w, h: h, angle: f.angle), with: .color(.white.opacity(0.85)),
                       style: StrokeStyle(lineWidth: 1.2, dash: [5, 4]))
        }
        // Which way is "up" in the frame (towards the zenith on alt-az, north on the wedge).
        let a = frameAngle * .pi / 180
        let tip = p(f.offsetEast + sin(a) * Framing.fieldLong * 0.5, f.offsetNorth + cos(a) * Framing.fieldLong * 0.5)
        let base = p(f.offsetEast + sin(a) * Framing.fieldLong * 0.38, f.offsetNorth + cos(a) * Framing.fieldLong * 0.38)
        if panels.count == 1 {
            var arrow = Path(); arrow.move(to: base); arrow.addLine(to: tip)
            ctx.stroke(arrow, with: .color(accent.opacity(0.9)), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
            ctx.draw(Text(equatorial ? "N" : "up").font(.system(size: 9, weight: .bold)).foregroundStyle(accent), at: tip + CGPoint(x: 0, y: -8))
        }
        // The object's catalogue position.
        let o = p(0, 0)
        var cross = Path()
        cross.move(to: o + CGPoint(x: -6, y: 0)); cross.addLine(to: o + CGPoint(x: -2.5, y: 0))
        cross.move(to: o + CGPoint(x: 6, y: 0)); cross.addLine(to: o + CGPoint(x: 2.5, y: 0))
        cross.move(to: o + CGPoint(x: 0, y: -6)); cross.addLine(to: o + CGPoint(x: 0, y: -2.5))
        cross.move(to: o + CGPoint(x: 0, y: 6)); cross.addLine(to: o + CGPoint(x: 0, y: 2.5))
        ctx.stroke(cross, with: .color(.white.opacity(0.7)), lineWidth: 1)
    }
}
