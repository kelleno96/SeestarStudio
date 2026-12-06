import Foundation
import Accelerate

/// A planar Float32 image. Layout: channel-major, then rows, then columns
/// (`data[c * width * height + y * width + x]`). Values are linear, nominally 0...1.
public struct Image: @unchecked Sendable {
    public var width: Int
    public var height: Int
    public var channels: Int
    public var data: [Float]

    public init(width: Int, height: Int, channels: Int, data: [Float]) {
        precondition(data.count == width * height * channels, "image data size mismatch")
        self.width = width; self.height = height; self.channels = channels; self.data = data
    }

    public init(width: Int, height: Int, channels: Int, fill: Float = 0) {
        self.init(width: width, height: height, channels: channels,
                  data: [Float](repeating: fill, count: width * height * channels))
    }

    public var planeSize: Int { width * height }
    public var isColor: Bool { channels == 3 }

    @inline(__always) public subscript(x: Int, y: Int, c: Int) -> Float {
        get { data[c * planeSize + y * width + x] }
        set { data[c * planeSize + y * width + x] = newValue }
    }

    public func plane(_ c: Int) -> ArraySlice<Float> {
        data[(c * planeSize)..<((c + 1) * planeSize)]
    }

    public func channel(_ c: Int) -> Image {
        Image(width: width, height: height, channels: 1, data: Array(plane(c)))
    }

    public static func merge(_ planes: [Image]) -> Image {
        var d = [Float](); d.reserveCapacity(planes.count * planes[0].planeSize)
        for p in planes { d.append(contentsOf: p.data) }
        return Image(width: planes[0].width, height: planes[0].height, channels: planes.count, data: d)
    }

    /// Rec.709-ish luminance (or the single plane for mono images).
    public func luminance() -> Image {
        guard channels == 3 else { return channel(0) }
        var out = [Float](repeating: 0, count: planeSize)
        data.withUnsafeBufferPointer { s in
            out.withUnsafeMutableBufferPointer { o in
                let n = planeSize
                parallelRows(height) { y in
                    let base = y * width
                    for x in 0..<width {
                        let i = base + x
                        o[i] = 0.2126 * s[i] + 0.7152 * s[n + i] + 0.0722 * s[2 * n + i]
                    }
                }
            }
        }
        return Image(width: width, height: height, channels: 1, data: out)
    }

    /// Area-average downscale by an integer-free factor (box filter) so the long edge is <= maxEdge.
    public func downsampled(maxEdge: Int) -> Image {
        let scale = Double(max(width, height)) / Double(maxEdge)
        if scale <= 1 { return self }
        return resized(width: max(1, Int(Double(width) / scale)), height: max(1, Int(Double(height) / scale)))
    }

    /// Box-filter (area) resize. Good for shrinking previews.
    public func resized(width nw: Int, height nh: Int) -> Image {
        var out = [Float](repeating: 0, count: nw * nh * channels)
        let sx = Double(width) / Double(nw), sy = Double(height) / Double(nh)
        let w = width, h = height, ps = planeSize
        data.withUnsafeBufferPointer { s in
            out.withUnsafeMutableBufferPointer { o in
                parallelRows(nh) { oy in
                    let y0 = Int(Double(oy) * sy), y1 = max(y0 + 1, min(h, Int(Double(oy + 1) * sy)))
                    for ox in 0..<nw {
                        let x0 = Int(Double(ox) * sx), x1 = max(x0 + 1, min(w, Int(Double(ox + 1) * sx)))
                        let inv = 1 / Float((y1 - y0) * (x1 - x0))
                        for c in 0..<channels {
                            var acc: Float = 0
                            let cb = c * ps
                            for y in y0..<y1 { let rb = cb + y * w; for x in x0..<x1 { acc += s[rb + x] } }
                            o[c * nw * nh + oy * nw + ox] = acc * inv
                        }
                    }
                }
            }
        }
        return Image(width: nw, height: nh, channels: channels, data: out)
    }

    /// Bilinear resize (smooth; good for enlarging low-frequency maps).
    public func resizedBilinear(width nw: Int, height nh: Int) -> Image {
        var out = [Float](repeating: 0, count: nw * nh * channels)
        let sx = Float(width) / Float(nw), sy = Float(height) / Float(nh)
        let w = width, h = height, ps = planeSize
        data.withUnsafeBufferPointer { s in
            out.withUnsafeMutableBufferPointer { o in
                parallelRows(nh) { y in
                    let fy = max(0, (Float(y) + 0.5) * sy - 0.5)
                    let y0 = min(h - 1, Int(fy)), y1 = min(h - 1, y0 + 1), ty = fy - Float(y0)
                    for x in 0..<nw {
                        let fx = max(0, (Float(x) + 0.5) * sx - 0.5)
                        let x0 = min(w - 1, Int(fx)), x1 = min(w - 1, x0 + 1), tx = fx - Float(x0)
                        for c in 0..<channels {
                            let b = c * ps
                            let a = s[b + y0 * w + x0] * (1 - tx) + s[b + y0 * w + x1] * tx
                            let d = s[b + y1 * w + x0] * (1 - tx) + s[b + y1 * w + x1] * tx
                            o[c * nw * nh + y * nw + x] = a * (1 - ty) + d * ty
                        }
                    }
                }
            }
        }
        return Image(width: nw, height: nh, channels: channels, data: out)
    }

    public func cropped(_ r: PixelRect) -> Image {
        let r = r.clamped(width: width, height: height)
        var out = [Float](); out.reserveCapacity(r.width * r.height * channels)
        for c in 0..<channels {
            for y in r.y..<(r.y + r.height) {
                let b = c * planeSize + y * width + r.x
                out.append(contentsOf: data[b..<(b + r.width)])
            }
        }
        return Image(width: r.width, height: r.height, channels: channels, data: out)
    }

    public func flippedVertically() -> Image {
        var out = data
        for c in 0..<channels {
            for y in 0..<height {
                let s = c * planeSize + y * width, d = c * planeSize + (height - 1 - y) * width
                out.replaceSubrange(d..<(d + width), with: data[s..<(s + width)])
            }
        }
        return Image(width: width, height: height, channels: channels, data: out)
    }

    /// Apply `f` to every sample in place, in parallel.
    public mutating func mapInPlace(_ f: (Float) -> Float) {
        let n = data.count
        data.withUnsafeMutableBufferPointer { p in
            let chunks = max(1, min(64, n / 65536))
            DispatchQueue.concurrentPerform(iterations: chunks) { k in
                let a = n * k / chunks, b = n * (k + 1) / chunks
                for i in a..<b { p[i] = f(p[i]) }
            }
        }
    }

    public func clamped01() -> Image {
        var c = self; c.mapInPlace { min(1, max(0, $0)) }; return c
    }
}

public struct PixelRect: Codable, Hashable, Sendable {
    public var x: Int, y: Int, width: Int, height: Int
    public init(x: Int, y: Int, width: Int, height: Int) { self.x = x; self.y = y; self.width = width; self.height = height }
    public func clamped(width w: Int, height h: Int) -> PixelRect {
        let x0 = max(0, min(w - 1, x)), y0 = max(0, min(h - 1, y))
        return PixelRect(x: x0, y: y0, width: max(1, min(w - x0, width)), height: max(1, min(h - y0, height)))
    }
}

/// Run `body(row)` for every row using all cores, in coarse chunks.
@inline(__always)
public func parallelRows(_ count: Int, _ body: (Int) -> Void) {
    if count <= 0 { return }
    let chunks = min(count, ProcessInfo.processInfo.activeProcessorCount * 4)
    DispatchQueue.concurrentPerform(iterations: chunks) { k in
        let a = count * k / chunks, b = count * (k + 1) / chunks
        for i in a..<b { body(i) }
    }
}

// MARK: - Robust statistics

public enum Stats {
    /// q-quantile (0…1) of a sample, by sorting a copy.
    public static func percentile(_ v: [Float], _ q: Double) -> Float {
        if v.isEmpty { return 0 }
        let s = v.sorted()
        return s[min(s.count - 1, max(0, Int(Double(s.count - 1) * q)))]
    }
    /// Median of a sample (copies + partially sorts).
    public static func median(_ v: [Float]) -> Float {
        if v.isEmpty { return 0 }
        var a = v
        return quickselect(&a, a.count / 2)
    }

    public static func quickselect(_ a: inout [Float], _ k: Int) -> Float {
        var lo = 0, hi = a.count - 1
        while lo < hi {
            let pivot = a[(lo + hi) / 2]
            var i = lo, j = hi
            while i <= j {
                while a[i] < pivot { i += 1 }
                while a[j] > pivot { j -= 1 }
                if i <= j { a.swapAt(i, j); i += 1; j -= 1 }
            }
            if k <= j { hi = j } else if k >= i { lo = i } else { break }
        }
        return a[k]
    }

    /// Median and MAD-based sigma (1.4826 * MAD).
    public static func medianSigma(_ v: [Float]) -> (median: Float, sigma: Float) {
        if v.isEmpty { return (0, 0) }
        let m = median(v)
        let dev = v.map { abs($0 - m) }
        return (m, 1.4826 * median(dev))
    }

    /// Sample a plane on a regular stride for fast global statistics.
    public static func sample(_ img: Image, channel c: Int = 0, maxSamples: Int = 200_000) -> [Float] {
        let n = img.planeSize
        let step = max(1, n / maxSamples)
        var out = [Float](); out.reserveCapacity(n / step + 1)
        let base = c * n
        img.data.withUnsafeBufferPointer { p in
            var i = 0
            while i < n { out.append(p[base + i]); i += step }
        }
        return out
    }

    /// Sigma-clipped median & sigma of a sample.
    public static func clippedMedianSigma(_ v: [Float], kappa: Float = 3, iterations: Int = 4) -> (median: Float, sigma: Float) {
        var cur = v
        var (m, s) = medianSigma(cur)
        for _ in 0..<iterations {
            if s <= 0 { break }
            let lo = m - kappa * s, hi = m + kappa * s
            let next = cur.filter { $0 >= lo && $0 <= hi }
            if next.count == cur.count || next.count < 8 { break }
            cur = next
            (m, s) = medianSigma(cur)
        }
        return (m, s)
    }
}
