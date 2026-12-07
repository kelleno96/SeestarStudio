import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// The whole sweep stitched into one equirectangular alt/az picture: azimuth 0…360° left to right, altitude
/// 90° at the top down to −10°. Every frame's pointing and roll are known, so stitching is pure reprojection —
/// no feature matching. Pixel values are radiance (bias-subtracted, vignetting-corrected, per gain-80 second),
/// so frames shot at different exposures blend without seams.
///
/// Segmenting this panorama, instead of single frames, gives the network the context it needs: a frame of
/// blank sky is ambiguous on its own, but not when the trees and the roofline are in the same picture.
public struct SkyPanorama: Sendable {
    public static let resolution = 0.15          // degrees per pixel
    public static let altMax = 90.0, altMin = -10.0
    public static let width = Int((360 / resolution).rounded())
    public static let height = Int(((altMax - altMin) / resolution).rounded())

    /// Weighted sums: RGB radiance × weight, and the weights.
    var acc: [Float]
    var weight: [Float]
    private var lastSignature: UInt64?
    public private(set) var frameCount = 0

    public init() {
        acc = [Float](repeating: 0, count: Self.width * Self.height * 3)
        weight = [Float](repeating: 0, count: Self.width * Self.height)
    }

    @inline(__always) public static func altAz(x: Double, y: Double) -> AltAz {
        AltAz(alt: altMax - y * resolution, az: Astro.norm360(x * resolution))
    }
    @inline(__always) public static func point(alt: Double, az: Double) -> (x: Double, y: Double) {
        (Astro.norm360(az) / resolution, (altMax - alt) / resolution)
    }

    public var isEmpty: Bool { frameCount == 0 }

    /// Reproject one raw Bayer (GRBG) frame. Returns false for a byte-identical repeat of the previous frame
    /// (the driver's stale-buffer bug), which would otherwise paste one view at another pointing.
    @discardableResult
    public mutating func add(cfa: Image, pointing: AltAz, roll: Double, effectiveExposure: Double, bias: Float,
                             cam: WideCameraModel = WideCameraModel()) -> Bool {
        let sig = SeestarRig.signature(cfa)
        if sig == lastSignature { return false }
        lastSignature = sig
        let W = cfa.width, H = cfa.height, hw = W / 2, hh = H / 2
        let f = cam.focalPx
        let a0 = pointing.alt * .pi / 180, z0 = pointing.az * .pi / 180
        let r = (roll + cam.rollDegrees) * .pi / 180, cr = cos(r), sr = sin(r)
        let sa0 = sin(a0), ca0 = cos(a0)
        let PW = Self.width, PH = Self.height
        let inv = 1 / Float(effectiveExposure)
        cfa.data.withUnsafeBufferPointer { src in
            acc.withUnsafeMutableBufferPointer { A in
                weight.withUnsafeMutableBufferPointer { Wt in
                    parallelRows(PH) { py in
                        let alt = (Self.altMax - (Double(py) + 0.5) * Self.resolution) * .pi / 180
                        let sa = sin(alt), ca = cos(alt)
                        for px in 0..<PW {
                            let dz = (Double(px) + 0.5) * Self.resolution * .pi / 180 - z0
                            let cdz = cos(dz)
                            let cc = sa0 * sa + ca0 * ca * cdz
                            guard cc > 0.3 else { continue }
                            let u = ca * sin(dz) / cc, v = (ca0 * sa - sa0 * ca * cdz) / cc
                            let su = u * cr + v * sr, sv = -u * sr + v * cr          // undo the roll
                            let x = Double(W) / 2 + su * f, y = Double(H) / 2 - sv * f
                            let bx = Int(x / 2), by = Int(y / 2)                      // Bayer superpixel
                            guard x >= 0, y >= 0, bx < hw, by < hh else { continue }
                            let i0 = 2 * by * W + 2 * bx
                            let g1 = src[i0], rr = src[i0 + 1], bb = src[i0 + W], g2 = src[i0 + W + 1]
                            let sat = max(max(g1, g2), max(rr, bb)) > 0.95
                            let vig = cam.vignetting(hypot(x - Double(W) / 2, y - Double(H) / 2))
                            let nr = hypot((x - Double(W) / 2) / (Double(W) / 2), (y - Double(H) / 2) / (Double(H) / 2))
                            var w = Float(pow(max(0.02, 1 - nr), 3))
                            if sat { w *= 0.01 }        // a clipped sample only counts where nothing better saw it
                            let k = inv / vig * w
                            let o = py * PW + px
                            A[o * 3] += (rr - bias) * k
                            A[o * 3 + 1] += ((g1 + g2) / 2 - bias) * k
                            A[o * 3 + 2] += (bb - bias) * k
                            Wt[o] += w
                        }
                    }
                }
            }
        }
        frameCount += 1
        return true
    }

    public func isValid(_ i: Int) -> Bool { weight[i] > 1e-6 }

    /// Tone-mapped 8-bit RGB. Twilight sky is ten times brighter at the horizon than at the zenith, so each
    /// altitude is first divided by its sky level (the 90th percentile around the whole horizon — no
    /// obstruction fills 360°). Then the zenith sky is coloured `skyColor`: the segmenter leans on colour to
    /// recognise sky, and a night sky rendered grey or orange reads as a ceiling.
    /// `fillGaps` paints spots no frame covered with their row's median colour: a black hole reads to the
    /// segmenter as "not sky" and bleeds into its neighbours (the map leaves those spots unknown regardless).
    public func render(skyColor: (Float, Float, Float) = (0.42, 0.60, 0.95), fillGaps: Bool = false) -> [UInt8] {
        let PW = Self.width, PH = Self.height
        var p = [Float](repeating: 0, count: PW * PH * 3)
        for i in 0..<(PW * PH) where weight[i] > 1e-6 { for c in 0..<3 { p[i * 3 + c] = acc[i * 3 + c] / weight[i] } }
        // Sky envelope per row, smoothed in log over ±3°.
        var env = [Double?](repeating: nil, count: PH)
        for y in 0..<PH {
            var l = [Float]()
            for x in 0..<PW where weight[y * PW + x] > 1e-6 { let i = (y * PW + x) * 3; l.append((p[i] + p[i + 1] + p[i + 2]) / 3) }
            if l.count > 50 { env[y] = log(max(1e-9, Double(Stats.percentile(l, 0.9)))) }
        }
        let known = env.enumerated().compactMap { i, v in v.map { (i, $0) } }
        guard !known.isEmpty else { return [UInt8](repeating: 0, count: PW * PH * 3) }
        var filled = [Double](repeating: 0, count: PH)
        for y in 0..<PH {
            if let v = env[y] { filled[y] = v; continue }
            let below = known.last { $0.0 < y }, above = known.first { $0.0 > y }   // linear between the nearest known rows
            switch (below, above) {
            case let (b?, a?): filled[y] = b.1 + Double(y - b.0) / Double(a.0 - b.0) * (a.1 - b.1)
            case let (b?, nil): filled[y] = b.1
            case let (nil, a?): filled[y] = a.1
            default: break
            }
        }
        let sigma = 3 / Self.resolution, rad = Int(3 * sigma)
        var smooth = [Double](repeating: 0, count: PH)
        for y in 0..<PH {
            var s = 0.0, n = 0.0
            for j in max(0, y - rad)...min(PH - 1, y + rad) { let w = exp(-Double((j - y) * (j - y)) / (2 * sigma * sigma)); s += filled[j] * w; n += w }
            smooth[y] = exp(s / n)
        }
        for y in 0..<PH { let e = Float(smooth[y]); for x in 0..<PW { let i = (y * PW + x) * 3; for c in 0..<3 { p[i + c] /= e } } }
        // Colour: the zenith cap (alt ≥ 60°) becomes `skyColor`.
        let capRows = Int(30 / Self.resolution)
        var ref = [Float](repeating: 1, count: 3)
        for c in 0..<3 {
            var v = [Float]()
            for y in 0..<capRows { for x in 0..<PW where weight[y * PW + x] > 1e-6 { v.append(p[(y * PW + x) * 3 + c]) } }
            if !v.isEmpty { ref[c] = max(1e-9, Stats.percentile(v, 0.5)) }
        }
        let target = [skyColor.0, skyColor.1, skyColor.2]
        var peaks = [Float]()
        for i in 0..<(PW * PH) where weight[i] > 1e-6 {
            for c in 0..<3 { p[i * 3 + c] = p[i * 3 + c] / ref[c] * target[c] }
            if i % 7 == 0 { peaks.append(max(p[i * 3], max(p[i * 3 + 1], p[i * 3 + 2]))) }
        }
        let scale = 1 / max(1e-6, Stats.percentile(peaks, 0.99))
        var out = [UInt8](repeating: 0, count: PW * PH * 3)
        for i in 0..<(PW * PH) where weight[i] > 1e-6 {
            for c in 0..<3 { out[i * 3 + c] = UInt8(255 * pow(min(1, max(0, p[i * 3 + c] * scale)), 0.6)) }
        }
        if fillGaps {
            var last: [UInt8]? = nil
            for y in 0..<PH {
                var cols: [[UInt8]] = [[], [], []]
                for x in 0..<PW where weight[y * PW + x] > 1e-6 { for c in 0..<3 { cols[c].append(out[(y * PW + x) * 3 + c]) } }
                let fill = cols[0].isEmpty ? last : (0..<3).map { c in cols[c].sorted()[cols[c].count / 2] }
                last = fill ?? last
                guard let f = fill else { continue }
                for x in 0..<PW where weight[y * PW + x] <= 1e-6 { for c in 0..<3 { out[(y * PW + x) * 3 + c] = f[c] } }
            }
        }
        return out
    }

    /// P(open sky) for every panorama pixel, from overlapping 120°-wide windows (wrapping around north),
    /// blended with a Hann taper so window edges don't show.
    ///
    /// The top row is the zenith, and an image border there leaves the net without context (it called a
    /// strip of open zenith sky "not sky"). So the picture is extended over the top first: carrying on past
    /// the zenith at azimuth a is looking down the far side at a + 180°, which is just that column mirrored.
    public func skyProbability(rgb: [UInt8], segmenter: SkySegmenter) throws -> [Float] {
        let PW = Self.width, PH = Self.height, win = PW / 3, step = win / 2
        let pad = Int(15 / Self.resolution), TH = PH + pad
        @inline(__always) func src(_ ty: Int, _ x: Int) -> Int {          // tile row → panorama pixel
            ty >= pad ? ((ty - pad) * PW + x % PW) : ((pad - 1 - ty) * PW + (x + PW / 2) % PW)
        }
        var sum = [Float](repeating: 0, count: PW * PH), n = [Float](repeating: 0, count: PW * PH)
        let taper = (0..<win).map { Float(0.5 - 0.5 * cos(2 * .pi * (Double($0) + 0.5) / Double(win))) + 1e-3 }
        var tile = [UInt8](repeating: 0, count: win * TH * 3)
        for x0 in stride(from: 0, to: PW, by: step) {
            for y in 0..<TH { for j in 0..<win {
                let s = src(y, x0 + j) * 3, d = (y * win + j) * 3
                tile[d] = rgb[s]; tile[d + 1] = rgb[s + 1]; tile[d + 2] = rgb[s + 2]
            } }
            let p = try segmenter.skyProbability(rgb: tile, width: win, height: TH).sky
            for y in 0..<PH { for j in 0..<win {
                let o = y * PW + (x0 + j) % PW
                sum[o] += p[(y + pad) * win + j] * taper[j]; n[o] += taper[j]
            } }
        }
        return (0..<(PW * PH)).map { n[$0] > 0 ? sum[$0] / n[$0] : 0 }
    }

    /// Physical prior: whatever blocks the sky stands on the ground — trees, roofs, poles and fences all reach
    /// down to the horizon. A "not sky" region floating in open sky is the net's hesitation on a featureless
    /// patch (seen on the purplish night sky above a lit house), so it's turned back into sky. Regions are
    /// traced through not-sky pixels (P < 0.5) up from everything below 3° altitude and from the area no
    /// frame covered under the horizon.
    public func groundedObstructions(_ sky: [Float]) -> [Float] {
        let PW = Self.width, PH = Self.height
        var reached = [Bool](repeating: false, count: PW * PH)
        var stack = [Int]()
        let groundRow = Int((Self.altMax - 3) / Self.resolution)
        for y in groundRow..<PH { for x in 0..<PW {
            let i = y * PW + x
            if sky[i] < 0.5 || weight[i] <= 1e-6 { reached[i] = true; stack.append(i) }
        } }
        while let i = stack.popLast() {
            let x = i % PW, y = i / PW
            for (nx, ny) in [((x + PW - 1) % PW, y), ((x + 1) % PW, y), (x, y - 1), (x, y + 1)] where ny >= 0 && ny < PH {
                let j = ny * PW + nx
                if !reached[j], sky[j] < 0.5 || weight[j] <= 1e-6 { reached[j] = true; stack.append(j) }
            }
        }
        var out = sky
        for i in 0..<(PW * PH) where !reached[i] && sky[i] < 0.5 { out[i] = 1 - sky[i] }
        return out
    }

    /// The horizon map: each 0.5° cell holds the mean sky probability of the panorama pixels in it; cells
    /// no frame saw stay unknown; hand-painted cells from `previous` win.
    public func horizonMap(sky: [Float], site: Site?, previous: HorizonMap?) -> HorizonMap {
        var map = HorizonMap(resolution: 0.5, site: site)
        var s = [Double](repeating: 0, count: map.cells.count), n = s
        let PW = Self.width
        for y in 0..<Self.height {
            for x in 0..<PW where weight[y * PW + x] > 1e-6 {
                let h = Self.altAz(x: Double(x) + 0.5, y: Double(y) + 0.5)
                guard let i = map.index(alt: h.alt, az: h.az) else { continue }
                s[i] += Double(sky[y * PW + x]); n[i] += 1
            }
        }
        for i in 0..<map.cells.count where n[i] > 0 { map.cells[i] = UInt8(max(0, min(254, (s[i] / n[i] * 254).rounded()))) }
        if let previous, previous.resolution == map.resolution {
            map.manual = previous.manual
            for (i, v) in previous.manual where i < map.cells.count { map.cells[i] = v }
        }
        return map
    }

    /// Segment and map in one go.
    public func classify(segmenter: SkySegmenter, site: Site?, previous: HorizonMap?) throws -> (map: HorizonMap, sky: [Float], rgb: [UInt8]) {
        let rgb = render()
        let sky = groundedObstructions(try skyProbability(rgb: rgb, segmenter: segmenter))
        return (horizonMap(sky: sky, site: site, previous: previous), sky, rgb)
    }

    // MARK: Files

    /// The picture people look at and paint on: same tone mapping, but a neutral sky.
    public func displayImage() -> CGImage? {
        Self.cgImage(rgb: render(skyColor: (0.50, 0.58, 0.72)), width: Self.width, height: Self.height)
    }

    public static func cgImage(rgb: [UInt8], width W: Int, height H: Int) -> CGImage? {
        var rgba = [UInt8](repeating: 255, count: W * H * 4)
        for i in 0..<(W * H) { rgba[i * 4] = rgb[i * 3]; rgba[i * 4 + 1] = rgb[i * 3 + 1]; rgba[i * 4 + 2] = rgb[i * 3 + 2] }
        guard let prov = CGDataProvider(data: Data(rgba) as CFData) else { return nil }
        return CGImage(width: W, height: H, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: W * 4, space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: prov,
                       decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    public static func writeJPEG(_ img: CGImage, to url: URL, quality: Double = 0.9) throws {
        guard let d = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw AlpacaError.badResponse("can't write \(url.lastPathComponent)")
        }
        CGImageDestinationAddImage(d, img, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(d) else { throw AlpacaError.badResponse("can't write \(url.lastPathComponent)") }
    }

    /// Rebuild a panorama from a survey folder's FITS frames (MNT-ALT/MNT-AZ; MNT-ROLL and BIASLVL when the
    /// sweep recorded them). Older equatorial sweeps lack MNT-ROLL: pass `equatorial: true` to derive it.
    public static func build(fromSurveyFolder folder: URL, equatorial: Bool = false) throws -> SkyPanorama {
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("horizon_") && $0.pathExtension.lowercased() == "fits" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        var pano = SkyPanorama()
        for url in files {
            let (img, h) = try FITS.read(url)
            guard let alt = h.double("MNT-ALT"), let az = h.double("MNT-AZ"), let exp = h.exposure else { continue }
            let at = AltAz(alt: alt, az: az)
            var roll = h.double("MNT-ROLL") ?? 0
            if h.double("MNT-ROLL") == nil, equatorial, let lat = h.double("SITELAT") { roll = -Astro.parallacticAngle(at, latitude: lat) }
            let gain = Int(h.double("GAIN") ?? 80)
            pano.add(cfa: img, pointing: at, roll: roll, effectiveExposure: exp * HorizonSurvey.gainFactor(gain),
                     bias: Float(h.double("BIASLVL") ?? 0.0625))
        }
        return pano
    }
}
