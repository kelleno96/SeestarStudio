import Foundation

/// Free rotation for framing: turn the image by any angle about its centre, and the geometry that goes with
/// it (where a point lands, which crops stay inside the turned picture).
///
/// Coordinates are image data coordinates with rows running top-down, as the picture is displayed, in the
/// continuous convention: pixel (i, j) covers [i, i+1) × [j, j+1), the image spans [0, w] × [0, h]. A
/// positive angle turns the picture clockwise on screen.
public enum Straighten {
    /// The image turned by `degrees` about its centre, same size. Corners the turn exposes repeat the nearest
    /// edge pixel; a crop inside `inscribed`/`contains` never shows them.
    public static func rotate(_ img: Image, degrees: Double) -> Image {
        guard degrees != 0 else { return img }
        let w = img.width, h = img.height
        let t = degrees * .pi / 180, c = cos(t), s = sin(t)
        let cx = Double(w) / 2, cy = Double(h) / 2
        var out = [Float](repeating: 0, count: img.data.count)
        img.data.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                DispatchQueue.concurrentPerform(iterations: h) { y in
                    let v = Double(y) + 0.5 - cy
                    for x in 0..<w {
                        let u = Double(x) + 0.5 - cx
                        // Inverse of the clockwise turn: where this output pixel comes from.
                        let sx = min(max(u * c + v * s + cx - 0.5, 0), Double(w - 1))
                        let sy = min(max(-u * s + v * c + cy - 0.5, 0), Double(h - 1))
                        let x0 = min(Int(sx), max(0, w - 2)), y0 = min(Int(sy), max(0, h - 2))
                        let x1 = min(x0 + 1, w - 1), y1 = min(y0 + 1, h - 1)
                        let fx = Float(sx - Double(x0)), fy = Float(sy - Double(y0))
                        for ch in 0..<img.channels {
                            let b = ch * img.planeSize
                            let a = src[b + y0 * w + x0] * (1 - fx) + src[b + y0 * w + x1] * fx
                            let d = src[b + y1 * w + x0] * (1 - fx) + src[b + y1 * w + x1] * fx
                            dst[b + y * w + x] = a * (1 - fy) + d * fy
                        }
                    }
                }
            }
        }
        return Image(width: w, height: h, channels: img.channels, data: out)
    }

    /// Where pixel position (x, y) of the original lands in the turned image (pixel-index coordinates, as
    /// star positions are given).
    public static func forward(_ x: Double, _ y: Double, width: Int, height: Int, degrees: Double) -> (x: Double, y: Double) {
        guard degrees != 0 else { return (x, y) }
        let t = degrees * .pi / 180, c = cos(t), s = sin(t)
        let cx = Double(width) / 2, cy = Double(height) / 2
        let u = x + 0.5 - cx, v = y + 0.5 - cy
        return (u * c - v * s + cx - 0.5, u * s + v * c + cy - 0.5)
    }

    /// The largest crop of the image's own shape, centred, that the turn leaves fully covered.
    public static func inscribed(width w: Int, height h: Int, degrees: Double) -> PixelRect {
        let t = abs(degrees * .pi / 180), c = abs(cos(t)), s = abs(sin(t))
        let W = Double(w), H = Double(h)
        let a = min(1, W / (W * c + H * s), H / (W * s + H * c))
        let cw = (W * a).rounded(.down) - 2, ch = (H * a).rounded(.down) - 2
        let r = PixelRect(x: Int(((W - cw) / 2).rounded(.up)), y: Int(((H - ch) / 2).rounded(.up)), width: Int(cw), height: Int(ch))
        return degrees == 0 ? PixelRect(x: 0, y: 0, width: w, height: h) : r
    }

    /// True when every corner of the rectangle (continuous coordinates) lies on the turned picture.
    public static func contains(x: Double, y: Double, width rw: Double, height rh: Double,
                                imageWidth w: Int, imageHeight h: Int, degrees: Double) -> Bool {
        let W = Double(w), H = Double(h), eps = 0.01
        guard x >= -eps, y >= -eps, x + rw <= W + eps, y + rh <= H + eps else { return false }
        guard degrees != 0 else { return true }
        let t = degrees * .pi / 180, c = cos(t), s = sin(t)
        for (px, py) in [(x, y), (x + rw, y), (x, y + rh), (x + rw, y + rh)] {
            let u = px - W / 2, v = py - H / 2
            let sx = u * c + v * s, sy = -u * s + v * c
            if abs(sx) > W / 2 + 0.5 || abs(sy) > H / 2 + 0.5 { return false }
        }
        return true
    }

    public static func contains(_ r: PixelRect, width w: Int, height h: Int, degrees: Double) -> Bool {
        contains(x: Double(r.x), y: Double(r.y), width: Double(r.width), height: Double(r.height), imageWidth: w, imageHeight: h, degrees: degrees)
    }

    /// The crop shrunk about its own centre (shape kept) just enough to lie on the turned picture. A crop
    /// whose centre is off the picture comes back as the inscribed crop.
    public static func fit(_ r: PixelRect, width w: Int, height h: Int, degrees: Double) -> PixelRect {
        if contains(r, width: w, height: h, degrees: degrees) { return r }
        let cx = Double(r.x) + Double(r.width) / 2, cy = Double(r.y) + Double(r.height) / 2
        func at(_ k: Double) -> (Double, Double, Double, Double) {
            let rw = Double(r.width) * k, rh = Double(r.height) * k
            return (cx - rw / 2, cy - rh / 2, rw, rh)
        }
        var lo = 0.0, hi = 1.0
        for _ in 0..<30 {
            let m = (lo + hi) / 2, q = at(m)
            if contains(x: q.0, y: q.1, width: q.2, height: q.3, imageWidth: w, imageHeight: h, degrees: degrees) { lo = m } else { hi = m }
        }
        let q = at(lo)
        let out = PixelRect(x: Int(q.0.rounded(.up)), y: Int(q.1.rounded(.up)), width: Int(q.2.rounded(.down)) - 1, height: Int(q.3.rounded(.down)) - 1)
        return out.width >= 16 && out.height >= 16 ? out : inscribed(width: w, height: h, degrees: degrees)
    }
}
