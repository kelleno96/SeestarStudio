import Foundation

public enum Drizzle {
    /// Bayer drizzle: each raw CFA sample is "dropped" onto a finer output grid in its own colour channel,
    /// so no interpolation (debayering) is needed. Outliers are rejected against the regular stack.
    public static func bayerDrizzle(frames: [StackFrame], transforms: [Affine], normalization: [NormalizedInput],
                                    reference: Image, scale S: Int, pixfrac: Double,
                                    prepare: (StackFrame) throws -> (rgb: Image, header: FITSHeader, cfa: Image, dark: DarkInfo?, darkScale: Float, clip: ClipMask?),
                                    cancel: CancelToken, progress: (Double) -> Void) throws -> Image {
        let W = reference.width * S, H = reference.height * S, n = W * H
        var sum = [Float](repeating: 0, count: n * 3), wsum = [Float](repeating: 0, count: n * 3)
        let refW = reference.width, refH = reference.height, refN = reference.planeSize
        let half = pixfrac / 2
        let outHalf = 0.5 / Double(S)
        let reach = half + outHalf

        for (fi, f) in frames.enumerated() {
            try cancel.check()
            let p = try prepare(f)
            let cfa = p.cfa
            let pattern = BayerPattern(p.header.bayerPattern ?? "GRBG")
            let inv = transforms[fi].inverse
            let norm = normalization[fi]
            let cw = cfa.width, chh = cfa.height
            // Per-frame noise of a raw sample, for rejection.
            let (_, rawSigma) = Stats.clippedMedianSigma(Stats.sample(cfa, maxSamples: 100_000))
            let sigma = rawSigma * norm.scale
            let kappa: Float = 5

            sum.withUnsafeMutableBufferPointer { SUM in
                wsum.withUnsafeMutableBufferPointer { WS in
                    cfa.data.withUnsafeBufferPointer { src in
                        reference.data.withUnsafeBufferPointer { ref in
                            parallelRows(H) { Y in
                                let ry = (Double(Y) + 0.5) / Double(S) - 0.5
                                for X in 0..<W {
                                    let rx = (Double(X) + 0.5) / Double(S) - 0.5
                                    let (sx, sy) = inv.apply(rx, ry)
                                    if sx < -1 || sy < -1 || sx > Double(cw) || sy > Double(chh) { continue }
                                    // Reference value for rejection (nearest).
                                    let ix = min(refW - 1, max(0, Int(rx.rounded()))), iy = min(refH - 1, max(0, Int(ry.rounded())))
                                    let x0 = Int(floor(sx - reach)), x1 = Int(ceil(sx + reach))
                                    let y0 = Int(floor(sy - reach)), y1 = Int(ceil(sy + reach))
                                    for yy in max(0, y0)...min(chh - 1, max(0, y1)) {
                                        let oy = overlap(Double(yy), half, sy, outHalf)
                                        if oy <= 0 { continue }
                                        for xx in max(0, x0)...min(cw - 1, max(0, x1)) {
                                            let ox = overlap(Double(xx), half, sx, outHalf)
                                            if ox <= 0 { continue }
                                            let c = pattern.color(xx, yy)
                                            let v = (src[yy * cw + xx] - norm.offset[c]) * norm.scale + norm.target[c]
                                            let rv = ref[c * refN + iy * refW + ix]
                                            if rv.isFinite && abs(v - rv) > kappa * sigma + 0.1 * abs(rv) { continue }
                                            let wgt = Float(ox * oy) * norm.weight
                                            let o = c * n + Y * W + X
                                            SUM[o] += v * wgt; WS[o] += wgt
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            progress(Double(fi + 1) / Double(frames.count))
        }
        // Fill holes (no drops) from the upsampled regular stack.
        let up = Image.upsampleBilinear(reference, scale: S)
        var out = [Float](repeating: 0, count: n * 3)
        for i in 0..<(n * 3) { out[i] = wsum[i] > 1e-6 ? sum[i] / wsum[i] : up.data[i] }
        return Image(width: W, height: H, channels: 3, data: out)
    }

    /// 1-D overlap of a drop [c-h, c+h] with an output pixel [o-oh, o+oh].
    @inline(__always) static func overlap(_ c: Double, _ h: Double, _ o: Double, _ oh: Double) -> Double {
        max(0, min(c + h, o + oh) - max(c - h, o - oh))
    }
}

extension Image {
    /// Bilinear upsample by an integer factor.
    public static func upsampleBilinear(_ src: Image, scale S: Int) -> Image {
        let W = src.width * S, H = src.height * S
        var out = [Float](repeating: 0, count: W * H * src.channels)
        src.data.withUnsafeBufferPointer { s in
            out.withUnsafeMutableBufferPointer { o in
                parallelRows(H) { Y in
                    let fy = (Double(Y) + 0.5) / Double(S) - 0.5
                    let y0 = max(0, min(src.height - 1, Int(floor(fy)))), y1 = min(src.height - 1, y0 + 1)
                    let ty = Float(max(0, min(1, fy - Double(y0))))
                    for X in 0..<W {
                        let fx = (Double(X) + 0.5) / Double(S) - 0.5
                        let x0 = max(0, min(src.width - 1, Int(floor(fx)))), x1 = min(src.width - 1, x0 + 1)
                        let tx = Float(max(0, min(1, fx - Double(x0))))
                        for c in 0..<src.channels {
                            let b = c * src.planeSize
                            let a = s[b + y0 * src.width + x0] * (1 - tx) + s[b + y0 * src.width + x1] * tx
                            let d = s[b + y1 * src.width + x0] * (1 - tx) + s[b + y1 * src.width + x1] * tx
                            o[c * W * H + Y * W + X] = a * (1 - ty) + d * ty
                        }
                    }
                }
            }
        }
        return Image(width: W, height: H, channels: src.channels, data: out)
    }
}
