import SwiftUI
import AppKit

/// High-performance zoom/pan image canvas (NSScrollView magnification) with before/after split and annotations.
struct ZoomableImage: NSViewRepresentable {
    var image: CGImage?
    var before: CGImage?
    var split: Double?            // nil = no comparison
    var annotations: [Annotation]
    var showAnnotations: Bool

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

final class CanvasView: NSView {
    var image: CGImage?
    var before: CGImage?
    var split: Double?
    var annotations: [Annotation] = []
    var showAnnotations = false
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext, let img = image else { return }
        let r = bounds
        ctx.interpolationQuality = .high
        func drawImage(_ i: CGImage, clip: CGRect?) {
            ctx.saveGState()
            if let c = clip { ctx.clip(to: c) }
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
        if showAnnotations {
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
