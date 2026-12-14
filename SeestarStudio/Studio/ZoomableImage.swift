import SwiftUI
import AppKit

/// High-performance zoom/pan image canvas (NSScrollView magnification) with before/after split and annotations.
struct ZoomableImage: NSViewRepresentable {
    var image: CGImage?
    var before: CGImage?
    var split: Double?            // nil = no comparison
    var annotations: [Annotation]
    var showAnnotations: Bool
    /// Degrees (clockwise) to turn the shown picture while a straighten render is on its way.
    var previewRotation: Double = 0
    var showGrid = false
    var crop: CropOverlay? = nil

    func makeNSView(context: Context) -> NSScrollView {
        let sv = NSScrollView()
        sv.hasVerticalScroller = true; sv.hasHorizontalScroller = true
        sv.autohidesScrollers = true
        sv.allowsMagnification = true
        sv.minMagnification = 0.05; sv.maxMagnification = 16
        sv.backgroundColor = NSColor(red: 0.02, green: 0.025, blue: 0.04, alpha: 1)
        sv.drawsBackground = true
        let doc = CanvasView()
        sv.documentView = doc
        let clip = CenteringClipView()
        clip.documentView = doc
        clip.drawsBackground = false
        sv.contentView = clip
        context.coordinator.scroll = sv
        return sv
    }

    func updateNSView(_ sv: NSScrollView, context: Context) {
        guard let doc = sv.documentView as? CanvasView else { return }
        let sizeChanged = doc.image.map { $0.width != image?.width || $0.height != image?.height } ?? true
        doc.image = image; doc.before = before; doc.split = split
        doc.annotations = annotations; doc.showAnnotations = showAnnotations
        doc.previewRotation = previewRotation; doc.showGrid = showGrid; doc.crop = crop
        doc.window?.invalidateCursorRects(for: doc)
        if let img = image {
            let size = NSSize(width: img.width, height: img.height)
            if doc.frame.size != size { doc.frame = NSRect(origin: .zero, size: size) }
            if sizeChanged || !context.coordinator.fitted {
                context.coordinator.fitted = true
                DispatchQueue.main.async {
                    let vis = sv.contentView.bounds.size
                    let m = min(vis.width / size.width, vis.height / size.height) * sv.magnification
                    sv.magnification = max(sv.minMagnification, min(m * 0.98, 4))
                }
            }
        }
        doc.needsDisplay = true
    }

    func makeCoordinator() -> Coord { Coord() }
    final class Coord { weak var scroll: NSScrollView?; var fitted = false }
}

final class CenteringClipView: NSClipView {
    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var r = super.constrainBoundsRect(proposedBounds)
        guard let doc = documentView else { return r }
        if r.width > doc.frame.width { r.origin.x = (doc.frame.width - r.width) / 2 }
        if r.height > doc.frame.height { r.origin.y = (doc.frame.height - r.height) / 2 }
        return r
    }
}

/// The crop being edited on the canvas, in the displayed picture's pixel coordinates.
struct CropOverlay {
    var rect: CGRect
    var aspect: Double?                     // width ÷ height to hold, nil = free
    var isValid: (CGRect) -> Bool           // stays on the (turned) picture
    var onChange: (CGRect) -> Void
}

final class CanvasView: NSView {
    var image: CGImage?
    var before: CGImage?
    var split: Double?
    var annotations: [Annotation] = []
    var showAnnotations = false
    var previewRotation: Double = 0
    var showGrid = false
    var crop: CropOverlay?
    override var isFlipped: Bool { true }

    // MARK: Crop dragging

    private struct Drag { var left = false, right = false, top = false, bottom = false, move = false; var start: CGRect; var down: CGPoint }
    private var drag: Drag?
    private var mag: CGFloat { max(0.05, enclosingScrollView?.magnification ?? 1) }

    /// Which edges a point grabs (corners grab two); inside = move; outside = draw a new crop.
    private func grab(_ p: CGPoint, _ r: CGRect) -> Drag {
        let t = 12 / mag
        var d = Drag(start: r, down: p)
        let nearX = p.x > r.minX - t && p.x < r.maxX + t, nearY = p.y > r.minY - t && p.y < r.maxY + t
        if nearY && abs(p.x - r.minX) < t { d.left = true }
        if nearY && abs(p.x - r.maxX) < t { d.right = true }
        if nearX && abs(p.y - r.minY) < t { d.top = true }
        if nearX && abs(p.y - r.maxY) < t { d.bottom = true }
        if !(d.left || d.right || d.top || d.bottom) {
            if r.contains(p) { d.move = true }
            else { d.start = CGRect(origin: p, size: .zero); d.right = true; d.bottom = true }   // new crop from here
        }
        return d
    }

    override func mouseDown(with e: NSEvent) {
        guard let c = crop else { return super.mouseDown(with: e) }
        drag = grab(convert(e.locationInWindow, from: nil), c.rect)
    }

    override func mouseDragged(with e: NSEvent) {
        guard let c = crop, let d = drag else { return super.mouseDragged(with: e) }
        let p = convert(e.locationInWindow, from: nil)
        let b = bounds, s = d.start
        var r: CGRect
        if d.move {
            r = s.offsetBy(dx: p.x - d.down.x, dy: p.y - d.down.y)
            r.origin.x = min(max(r.minX, 0), b.width - r.width); r.origin.y = min(max(r.minY, 0), b.height - r.height)
        } else {
            var x0 = s.minX, x1 = s.maxX, y0 = s.minY, y1 = s.maxY
            let px = min(max(p.x, 0), b.width), py = min(max(p.y, 0), b.height)
            if d.left { x0 = px }; if d.right { x1 = px }; if d.top { y0 = py }; if d.bottom { y1 = py }
            r = CGRect(x: min(x0, x1), y: min(y0, y1), width: abs(x1 - x0), height: abs(y1 - y0))
            if let a = c.aspect {
                let corner = (d.left || d.right) && (d.top || d.bottom)
                if corner || d.start.width == 0 {
                    // Anchor the opposite corner; the larger of the two drags sets the size.
                    let ax = d.left ? s.maxX : s.minX, ay = d.top ? s.maxY : s.minY
                    let w = max(abs(px - ax), abs(py - ay) * a), h = w / a
                    r = CGRect(x: px < ax ? ax - w : ax, y: py < ay ? ay - h : ay, width: w, height: h)
                } else if d.left || d.right {
                    let h = r.width / a; r = CGRect(x: r.minX, y: s.midY - h / 2, width: r.width, height: h)
                } else {
                    let w = r.height * a; r = CGRect(x: s.midX - w / 2, y: r.minY, width: w, height: r.height)
                }
            }
        }
        guard r.width >= 16, r.height >= 16 else { return }
        // Off the picture (or into a corner the turn exposed)? Go as far towards it as stays valid.
        let ok: (CGRect) -> Bool = { q in q.minX >= -0.5 && q.minY >= -0.5 && q.maxX <= b.width + 0.5 && q.maxY <= b.height + 0.5 && c.isValid(q) }
        if !ok(r) {
            let from = d.start.width >= 16 ? c.rect : nil
            guard let f = from, ok(f) else { return }
            var lo: CGFloat = 0, hi: CGFloat = 1
            func lerp(_ t: CGFloat) -> CGRect {
                CGRect(x: f.minX + (r.minX - f.minX) * t, y: f.minY + (r.minY - f.minY) * t,
                       width: f.width + (r.width - f.width) * t, height: f.height + (r.height - f.height) * t)
            }
            for _ in 0..<20 { let m = (lo + hi) / 2; if ok(lerp(m)) { lo = m } else { hi = m } }
            r = lerp(lo)
        }
        crop?.rect = r
        c.onChange(r)
        needsDisplay = true
    }

    override func mouseUp(with e: NSEvent) {
        guard crop != nil else { return super.mouseUp(with: e) }
        drag = nil
    }

    override func resetCursorRects() {
        guard let c = crop else { return }
        let r = c.rect, t = 12 / mag
        addCursorRect(r.insetBy(dx: t, dy: t), cursor: .openHand)
        addCursorRect(CGRect(x: r.minX - t, y: r.minY + t, width: 2 * t, height: r.height - 2 * t), cursor: .resizeLeftRight)
        addCursorRect(CGRect(x: r.maxX - t, y: r.minY + t, width: 2 * t, height: r.height - 2 * t), cursor: .resizeLeftRight)
        addCursorRect(CGRect(x: r.minX + t, y: r.minY - t, width: r.width - 2 * t, height: 2 * t), cursor: .resizeUpDown)
        addCursorRect(CGRect(x: r.minX + t, y: r.maxY - t, width: r.width - 2 * t, height: 2 * t), cursor: .resizeUpDown)
        for (x, y) in [(r.minX, r.minY), (r.maxX, r.minY), (r.minX, r.maxY), (r.maxX, r.maxY)] {
            addCursorRect(CGRect(x: x - t, y: y - t, width: 2 * t, height: 2 * t), cursor: .crosshair)
        }
    }

    private func drawCrop(_ ctx: CGContext, _ c: CropOverlay) {
        let r = c.rect, b = bounds, m = mag
        ctx.saveGState()
        ctx.addRect(b); ctx.addRect(r)
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.6).cgColor)
        ctx.fillPath(using: .evenOdd)
        // Thirds.
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.35).cgColor); ctx.setLineWidth(1 / m)
        for k in 1...2 {
            let x = r.minX + r.width * CGFloat(k) / 3, y = r.minY + r.height * CGFloat(k) / 3
            ctx.move(to: CGPoint(x: x, y: r.minY)); ctx.addLine(to: CGPoint(x: x, y: r.maxY))
            ctx.move(to: CGPoint(x: r.minX, y: y)); ctx.addLine(to: CGPoint(x: r.maxX, y: y))
        }
        ctx.strokePath()
        ctx.setStrokeColor(NSColor.white.cgColor); ctx.setLineWidth(1.5 / m); ctx.stroke(r)
        // Handles: L-shaped corners and edge bars.
        let L = 18 / m, T = 4 / m
        ctx.setFillColor(NSColor.white.cgColor)
        for (x, y, sx, sy) in [(r.minX, r.minY, 1.0, 1.0), (r.maxX, r.minY, -1.0, 1.0), (r.minX, r.maxY, 1.0, -1.0), (r.maxX, r.maxY, -1.0, -1.0)] {
            ctx.fill(CGRect(x: sx > 0 ? x - T / 2 : x - L + T / 2, y: sy > 0 ? y - T / 2 : y - T / 2, width: L, height: T).standardized)
            ctx.fill(CGRect(x: x - T / 2, y: sy > 0 ? y - T / 2 : y - L + T / 2, width: T, height: L).standardized)
        }
        for (x, y, horiz) in [(r.midX, r.minY, true), (r.midX, r.maxY, true), (r.minX, r.midY, false), (r.maxX, r.midY, false)] {
            ctx.fill(horiz ? CGRect(x: x - L / 2, y: y - T / 2, width: L, height: T) : CGRect(x: x - T / 2, y: y - L / 2, width: T, height: L))
        }
        ctx.restoreGState()
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 11 / m, weight: .semibold),
                                                    .foregroundColor: NSColor.white, .backgroundColor: NSColor.black.withAlphaComponent(0.55)]
        NSAttributedString(string: " \(Int(r.width.rounded())) × \(Int(r.height.rounded())) ", attributes: attrs)
            .draw(at: CGPoint(x: r.minX + 6 / m, y: r.minY + 6 / m))
    }

    private func drawGrid(_ ctx: CGContext) {
        let b = bounds, step = min(b.width, b.height) / 12
        ctx.saveGState()
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.28).cgColor); ctx.setLineWidth(1 / mag)
        var x = b.midX.truncatingRemainder(dividingBy: step); while x < b.width { ctx.move(to: CGPoint(x: x, y: 0)); ctx.addLine(to: CGPoint(x: x, y: b.height)); x += step }
        var y = b.midY.truncatingRemainder(dividingBy: step); while y < b.height { ctx.move(to: CGPoint(x: 0, y: y)); ctx.addLine(to: CGPoint(x: b.width, y: y)); y += step }
        ctx.strokePath()
        ctx.restoreGState()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext, let img = image else { return }
        let r = bounds
        ctx.interpolationQuality = .high
        func drawImage(_ i: CGImage, clip: CGRect?) {
            ctx.saveGState()
            if let c = clip { ctx.clip(to: c) }
            if previewRotation != 0 {
                ctx.translateBy(x: r.midX, y: r.midY); ctx.rotate(by: CGFloat(previewRotation * .pi / 180)); ctx.translateBy(x: -r.midX, y: -r.midY)
            }
            // flipped view: flip back for CGImage drawing
            ctx.translateBy(x: 0, y: r.height); ctx.scaleBy(x: 1, y: -1)
            ctx.draw(i, in: CGRect(x: 0, y: 0, width: r.width, height: r.height))
            ctx.restoreGState()
        }
        drawImage(img, clip: nil)
        if let s = split, let b = before {
            let x = r.width * s
            drawImage(b, clip: CGRect(x: 0, y: 0, width: x, height: r.height))
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.9).cgColor)
            ctx.setLineWidth(2 / max(0.05, enclosingScrollView?.magnification ?? 1))
            ctx.move(to: CGPoint(x: x, y: 0)); ctx.addLine(to: CGPoint(x: x, y: r.height)); ctx.strokePath()
            label("BEFORE", at: CGPoint(x: x - 12, y: 14), alignRight: true)
            label("AFTER", at: CGPoint(x: x + 12, y: 14), alignRight: false)
        }
        if showGrid { drawGrid(ctx) }
        if let c = crop { drawCrop(ctx, c) }
        if showAnnotations && crop == nil {
            let mag = max(0.05, enclosingScrollView?.magnification ?? 1)
            for a in annotations {
                let color = a.kind == .deepSky ? NSColor(red: 0.45, green: 0.85, blue: 1, alpha: 0.95) : NSColor(red: 1, green: 0.85, blue: 0.45, alpha: 0.9)
                ctx.saveGState()
                ctx.setStrokeColor(color.cgColor)
                ctx.setLineWidth(1.5 / mag)
                ctx.translateBy(x: a.x, y: a.y)
                ctx.rotate(by: CGFloat(-a.angle * .pi / 180))
                if a.kind == .deepSky {
                    ctx.strokeEllipse(in: CGRect(x: -a.rx, y: -a.ry, width: 2 * a.rx, height: 2 * a.ry))
                } else {
                    let g = 10 / mag
                    ctx.move(to: CGPoint(x: -2.2 * g, y: 0)); ctx.addLine(to: CGPoint(x: -g, y: 0))
                    ctx.move(to: CGPoint(x: 2.2 * g, y: 0)); ctx.addLine(to: CGPoint(x: g, y: 0))
                    ctx.strokePath()
                }
                ctx.restoreGState()
                let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12 / mag, weight: .semibold), .foregroundColor: color,
                                                            .strokeColor: NSColor.black, .strokeWidth: -3.0]
                let s = NSAttributedString(string: a.label, attributes: attrs)
                s.draw(at: CGPoint(x: a.x + max(a.rx * 0.7, 12 / mag), y: a.y + max(a.ry * 0.7, 6 / mag)))
            }
        }
    }

    private func label(_ text: String, at p: CGPoint, alignRight: Bool) {
        let mag = max(0.05, enclosingScrollView?.magnification ?? 1)
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11 / mag, weight: .bold),
                                                    .foregroundColor: NSColor.white, .backgroundColor: NSColor.black.withAlphaComponent(0.5)]
        let s = NSAttributedString(string: " \(text) ", attributes: attrs)
        let vis = enclosingScrollView?.contentView.bounds ?? bounds
        let y = vis.minY + 14 / mag
        let x = alignRight ? p.x - s.size().width : p.x
        s.draw(at: CGPoint(x: x, y: y))
    }

    override func magnify(with event: NSEvent) { super.magnify(with: event); needsDisplay = true }
}
