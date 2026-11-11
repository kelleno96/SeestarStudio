import Foundation

/// Midtones transfer function: maps m → 0.5, 0 → 0, 1 → 1.
@inline(__always) public func mtf(_ m: Float, _ x: Float) -> Float {
    if x <= 0 { return 0 }
    if x >= 1 { return 1 }
    return ((m - 1) * x) / ((2 * m - 1) * x - m)
}

public struct STFParams: Codable, Hashable, Sendable {
    public var shadows: [Float]   // per channel
    public var midtones: [Float]
    public var highlights: [Float]
}

public enum Stretch {
    /// Automatic screen transfer function (PixInsight-style): shadows clipped at median − 2.8·MAD,
    /// midtones placed so the background lands at `targetBackground`.
    public static func autoSTF(_ img: Image, targetBackground: Float = 0.2, shadowsClip: Float = -2.8, linked: Bool = false) -> STFParams {
        var med = [Float](), mad = [Float]()
        for c in 0..<img.channels {
            let s = Stats.sample(img, channel: c, maxSamples: 300_000).filter { $0.isFinite }
            let (m, sg) = Stats.medianSigma(s)
            med.append(m); mad.append(sg / 1.4826)
        }
        if linked && img.channels == 3 {
            let m = med.reduce(0, +) / 3, d = mad.reduce(0, +) / 3
            med = [m, m, m]; mad = [d, d, d]
        }
        var sh = [Float](), mid = [Float](), hi = [Float]()
        for c in 0..<img.channels {
            let s = max(0, min(1, med[c] + shadowsClip * 1.4826 * mad[c]))
            let m = mtf(targetBackground, med[c] - s)
            sh.append(s); mid.append(m); hi.append(1)
        }
        return STFParams(shadows: sh, midtones: mid, highlights: hi)
    }

    public static func apply(_ img: Image, _ p: STFParams) -> Image {
        var out = img
        let n = img.planeSize
        out.data.withUnsafeMutableBufferPointer { o in
            parallelRows(img.channels * img.height) { r in
                let c = r / img.height
                let s = p.shadows[min(c, p.shadows.count - 1)], m = p.midtones[min(c, p.midtones.count - 1)]
                let hgh = p.highlights[min(c, p.highlights.count - 1)]
                let scale = 1 / max(1e-6, hgh - s)
                let base = c * n + (r % img.height) * img.width
                for i in base..<(base + img.width) {
                    let v = o[i]
                    o[i] = v.isFinite ? mtf(m, (v - s) * scale) : 0
                }
            }
        }
        return out
    }

    /// Quick display stretch for previews/thumbnails.
    public static func auto(_ img: Image, linked: Bool = false) -> Image { apply(img, autoSTF(img, linked: linked)) }

    /// Generalized Hyperbolic Stretch (single-transform form).
    /// D = stretch factor (ln(D+1)), b = local intensity, SP = symmetry point, LP/HP protect shadows/highlights.
    public static func ghs(_ x: Float, D: Float, b: Float, SP: Float, LP: Float = 0, HP: Float = 1) -> Float {
        if D <= 0 { return x }
        let D = exp(D) - 1
        func T(_ x: Float) -> Float {
            if abs(b) < 1e-4 { return 1 - exp(-D * x) }               // exponential
            if b <= -0.999 { return log(1 + D * x) }                      // logarithmic
            if b < 0 { return 1 - pow(max(0, 1 - b * D * x), (b + 1) / b) } // integral family
            return 1 - pow(1 + b * D * x, -1 / b)                       // hyperbolic / harmonic
        }
        func Tp(_ x: Float) -> Float {  // derivative, for linear segments
            let h: Float = 1e-4
            return (T(x + h) - T(max(0, x - h))) / (x - max(0, x - h) + h)
        }
        // Piecewise: linear below LP, mirrored transform between LP..SP, transform SP..HP, linear above HP.
        func core(_ x: Float) -> Float {
            if x >= SP { return T(x - SP) }
            return -T(SP - x)
        }
        let lo = core(LP), hi = core(HP)
        var y: Float
        if x < LP {
            let slope = Tp(SP - LP); y = lo + (x - LP) * slope
        } else if x > HP {
            let slope = Tp(HP - SP); y = hi + (x - HP) * slope
        } else { y = core(x) }
        let y0 = core(0) + (LP > 0 ? (0 - LP) * Tp(SP - LP) : 0)
        let y1 = HP < 1 ? hi + (1 - HP) * Tp(HP - SP) : core(1)
        return (y - y0) / max(1e-9, y1 - y0)
    }

    /// Arcsinh stretch preserving colour ratios.
    public static func arcsinh(_ img: Image, factor: Float, blackPoint: Float) -> Image {
        guard img.channels == 3 else {
            var o = img
            let norm = asinh(factor)
            o.mapInPlace { v in max(0, asinh(max(0, v - blackPoint) / max(1e-6, 1 - blackPoint) * factor) / norm) }
            return o
        }
        var out = img
        let n = img.planeSize, norm = asinh(factor)
        img.data.withUnsafeBufferPointer { s in
            out.data.withUnsafeMutableBufferPointer { o in
                parallelRows(img.height) { y in
                    for i in (y * img.width)..<((y + 1) * img.width) {
                        let r = max(0, s[i] - blackPoint), g = max(0, s[n + i] - blackPoint), b = max(0, s[2 * n + i] - blackPoint)
                        let l = (r + g + b) / 3 / max(1e-6, 1 - blackPoint)
                        let k: Float = l > 1e-7 ? asinh(l * factor) / (l * norm) : factor / norm
                        let scale = k / max(1e-6, 1 - blackPoint)
                        o[i] = min(1, r * scale); o[n + i] = min(1, g * scale); o[2 * n + i] = min(1, b * scale)
                    }
                }
            }
        }
        return out
    }
}
