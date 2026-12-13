import Foundation

/// One night's own stack: the unit a multi-night stack combines, instead of pooling every night's frames
/// into a single integration.
///
/// Nights are usually shot from different places under different skies, so each night carries its own
/// gradient. Fitting one polynomial to the blend of those gradients fits none of them, which leaves
/// residual tilt in the finished image; so the night is stacked on its own, flattened on its own, and
/// only then combined with the other nights.
public struct NightMaster: Sendable {
    public var label: String            // the library's night label (Library.night(for:))
    public var image: Image             // linear master, this night's own framing and crop
    public var header: FITSHeader
    public var reports: [FrameReport]
    /// Robust sky level per channel of the master as it comes off the stacker.
    public var skyLevel: [Float]
    /// MAD-based scatter of the same sample: how lumpy the sky is (cloud, moon gradient, light pollution).
    public var skySpread: [Float]

    public init(label: String, image: Image, header: FITSHeader, reports: [FrameReport],
                sky: (level: [Float], spread: [Float])? = nil) {
        self.label = label
        self.image = image
        self.header = header
        self.reports = reports
        let measured = sky ?? NightMaster.measureSky(image)
        self.skyLevel = measured.level
        self.skySpread = measured.spread
    }

    public var accepted: [FrameReport] { reports.filter { $0.accepted } }
    /// Accepted integration time, seconds.
    public var integration: Double { accepted.reduce(0) { $0 + $1.exposure } }
    public var frameCount: Int { accepted.count }

    /// Median FWHM of the accepted frames, in pixels.
    public var fwhm: Double? {
        let v = accepted.compactMap { $0.metrics.map { Double($0.fwhm) } }
        guard !v.isEmpty else { return nil }
        return Double(Stats.median(v.map { Float($0) }))
    }

    /// One number to rank skies by: lower is better, and a bright *and* lumpy sky scores worse than a
    /// bright but flat one.
    public var skyQuality: Double {
        let n = max(1, skyLevel.count)
        return Double((skyLevel.reduce(0, +) + skySpread.reduce(0, +)) / Float(n))
    }

    /// Sky level and scatter per channel, sampled from a downsampled copy so a 24 MP master costs the
    /// same to measure as a thumbnail.
    public static func measureSky(_ img: Image) -> (level: [Float], spread: [Float]) {
        let small = img.width > 900 || img.height > 900 ? img.downsampled(maxEdge: 900) : img
        let ch = max(1, small.channels)
        var level = [Float](repeating: 0, count: ch), spread = [Float](repeating: 0, count: ch)
        for c in 0..<ch {
            let s = Stats.clippedMedianSigma(Stats.sample(small, channel: c, maxSamples: 200_000))
            level[c] = s.median; spread[c] = s.sigma
        }
        return (level, spread)
    }
}

/// How one night scored when the base night was chosen, and the numbers behind it — recorded on the
/// finished stack so the choice can be read back afterwards, the way the IR-cut + LP combine records
/// the alignment it used.
public struct NightScore: Sendable {
    public var label: String
    public var integration: Double
    public var frames: Int
    public var skyQuality: Double
    public var fwhm: Double?
    public var isBase: Bool
    public var reason: String
}

public struct NightChoice: Sendable {
    public var base: String
    /// Why this night is the base, in words.
    public var reason: String
    /// Every night, best first.
    public var ranking: [NightScore]
}

/// One night's part in the finished master.
public struct NightContribution: Sendable {
    public var label: String
    public var integration: Double
    /// The degree the night's sky surface was actually fitted with.
    public var degree: Int
    /// This night's accepted integration as a fraction of the deepest night's.
    public var ratio: Double
    public var alignment: String
    public var included: Bool
}

public struct NightOutcome: Sendable {
    public var image: Image
    public var base: String
    public var choice: NightChoice
    public var nights: [NightContribution]
    /// A one-line summary for the stack's notes and FITS header.
    public var note: String
}

/// Stacks each night of a filter group separately, flattens each night's sky on its own, normalises the
/// nights to one sky level and colour, and combines them into a single master.
///
/// Nothing here changes how frames are registered, weighted or rejected: each night goes through the
/// ordinary `Stacker`, and this only decides which night's master is the base, how cautiously each night's
/// sky is fitted, and how the flattened nights are put back together.
public enum NightCombiner {
    /// Background options for one night, given its depth relative to the deepest night of the group
    /// (`ratio` 1 for the deepest).
    ///
    /// Flattening a shallow night is noisier than flattening the deep merged master, and a sloppy fit puts
    /// structure back into the image, so a night that is shallower than the deepest is fitted with fewer
    /// degrees of freedom, a tighter sky mask and a bigger sample floor:
    ///
    /// * the degree is never fixed — `autoDegree` cross-validates (the existing degree-selection logic),
    ///   and depth only sets the *ceiling* it is allowed to search up to;
    /// * the sky mask rejects more aggressively the shallower the night is;
    /// * `conservative` raises the samples-per-coefficient floor, so a night with few good samples is
    ///   fitted with less surface rather than interpolated through noise.
    ///
    /// Where the judgement is delicate this errs towards leaving a little gradient behind rather than
    /// cutting into signal: an under-fitted sky is a visible tilt the stretch and the eye live with, while
    /// an over-fitted one subtracts nebula and cannot be got back.
    public static func backgroundOptions(ratio: Double) -> BackgroundOptions {
        let r = min(1, max(0, ratio))
        var o = BackgroundOptions()
        o.autoDegree = true
        o.degree = r >= 0.66 ? 3 : (r >= 0.33 ? 2 : 1)
        o.tolerance = Float(0.7 + 0.3 * r)     // 1.0 for the deepest night, 0.7 for the shallowest
        o.conservative = Float(1 - r)
        return o
    }

    /// Pick the base night: accepted integration time first, then sky quality (a lower and flatter
    /// background wins), then sharpness (median FWHM of the accepted frames). Deterministic — the night
    /// label breaks any remaining tie, so the same set of nights always gives the same base.
    public static func choose(_ nights: [NightMaster]) -> NightChoice {
        precondition(!nights.isEmpty)
        let ranked = nights.sorted { a, b in
            if abs(a.integration - b.integration) > 1e-6 { return a.integration > b.integration }
            if abs(a.skyQuality - b.skyQuality) > 1e-9 { return a.skyQuality < b.skyQuality }
            let fa = a.fwhm ?? .infinity, fb = b.fwhm ?? .infinity
            if fa != fb { return fa < fb }
            return a.label < b.label
        }
        let base = ranked[0]
        let decided: String
        if ranked.count > 1, ranked[1].integration < base.integration - 1e-6 {
            decided = "deepest integration: \(Self.hours(base.integration)) over \(base.frameCount) accepted frames"
        } else if ranked.count > 1, ranked[1].skyQuality < base.skyQuality - 1e-9 {
            decided = String(format: "cleanest sky at equal depth (sky quality %.5f)", base.skyQuality)
        } else if let f = base.fwhm, ranked.count > 1 {
            decided = String(format: "sharpest stars (median FWHM %.2f px) at equal depth and sky", f)
        } else {
            decided = "only night available"
        }
        let scores = ranked.enumerated().map { (i, n) in
            NightScore(label: n.label, integration: n.integration, frames: n.frameCount, skyQuality: n.skyQuality,
                       fwhm: n.fwhm, isBase: i == 0,
                       reason: i == 0 ? decided
                             : "lost on \(ranked[0].integration - n.integration > 1e-6 ? "integration" : (ranked[0].skyQuality != n.skyQuality ? "sky quality" : "sharpness"))")
        }
        return NightChoice(base: base.label, reason: "Base night \(base.label): \(decided)", ranking: scores)
    }

    /// The photometric normalisation the integration path applies to every frame
    /// (`NormalizedInput`: `v' = (v − offset) · scale + target`), applied here to a whole night master so
    /// the nights do not step against each other. `offset` and `target` are per channel — matching each
    /// channel's sky level is what keeps one night's sky from sitting a different colour under another's —
    /// and `scale` is the star-flux ratio between the two masters. NaN (a pixel this night never covered)
    /// stays NaN, so the combine can leave it out.
    public static func normalise(_ img: Image, offset: [Float], scale: [Float], target: [Float]) -> Image {
        var out = img
        let ch = img.channels, n = img.planeSize
        for c in 0..<ch {
            let off = offset[min(c, offset.count - 1)], sc = scale[min(c, scale.count - 1)], tg = target[min(c, target.count - 1)]
            for i in 0..<n where img.data[c * n + i].isFinite { out.data[c * n + i] = (img.data[c * n + i] - off) * sc + tg }
        }
        return out
    }

    /// Flatten every night, line them up on the base night's grid, and average them (weighted by accepted
    /// integration, which is how a night's noise scales). A night that cannot be aligned to the base is
    /// left out and reported rather than guessed at.
    public static func combine(_ nights: [NightMaster], cancel: CancelToken? = nil,
                               progress: ((_ message: String, _ fraction: Double, _ step: Int, _ steps: Int) -> Void)? = nil) throws -> NightOutcome {
        precondition(!nights.isEmpty)
        let choice = choose(nights)
        let base = nights.first { $0.label == choice.base } ?? nights[0]
        let deepest = nights.map { $0.integration }.max() ?? 0

        // 1. Each night's sky, on its own, at the caution its depth justifies. Each master is replaced by
        // its flattened version in place, so only one copy of a night is ever held.
        var flats = nights
        var degrees = [Int](repeating: 0, count: nights.count)
        for k in nights.indices {
            try cancel?.check()
            let ratio = deepest > 0 ? nights[k].integration / deepest : 1
            let res = BackgroundExtraction.run(flats[k].image, options: backgroundOptions(ratio: ratio))
            flats[k].image = res.corrected
            degrees[k] = res.degree
            progress?("Flattened \(flats[k].label) (\(k + 1) of \(nights.count) nights, surface degree \(res.degree))",
                      Double(k + 1) / Double(nights.count), k, nights.count)
        }
        let baseIdx = flats.firstIndex { $0.label == base.label } ?? 0
        let baseFlat = flats[baseIdx].image
        let baseSky = NightMaster.measureSky(baseFlat)

        // 2. Every other night onto the base's grid, at the base's sky level and colour.
        var contributions = [NightContribution]()
        var stacked = [(image: Image, weight: Double)]()
        for k in flats.indices {
            let n = flats[k]
            let isBase = k == baseIdx
            var alignment = isBase ? "base night" : ""
            if !isBase {
                guard let a = StackAlignment.ontoBase(base: baseFlat, baseHeader: base.header,
                                                      overlay: n.image, overlayHeader: n.header) else {
                    contributions.append(NightContribution(label: n.label, integration: n.integration, degree: degrees[k],
                                                           ratio: ratio(of: n, deepest: deepest),
                                                           alignment: "not aligned to the base night — left out",
                                                           included: false))
                    progress?("Couldn't align \(n.label) — left out of the combine", Double(k + 1) / Double(flats.count), k, flats.count)
                    continue
                }
                let warped = GPU.shared.warpLanczos(n.image, inverse: a.map, outWidth: baseFlat.width, outHeight: baseFlat.height)
                // Photometric scaling only ever corrects a transparency difference between two nights of
                // the same target, so it is kept inside a sensible band rather than trusted blindly.
                let scale = min(2, max(0.5, a.scale))
                let sky = NightMaster.measureSky(warped)
                flats[k].image = normalise(warped, offset: sky.level,
                                           scale: [Float](repeating: scale, count: warped.channels),
                                           target: baseSky.level)
                alignment = a.how + String(format: " · ×%.2f photometric", scale)
            }
            contributions.append(NightContribution(label: n.label, integration: n.integration, degree: degrees[k],
                                                   ratio: ratio(of: n, deepest: deepest), alignment: alignment, included: true))
            stacked.append((flats[k].image, max(n.integration, 1)))
            progress?("Combined \(n.label) (\(k + 1) of \(flats.count) nights)", Double(k + 1) / Double(flats.count), k, flats.count)
        }

        // 3. One master: the nights averaged on the base night's grid.
        let image = average(stacked, grid: baseFlat)
        let note = Self.summarise(choice: choice, contributions: contributions)
        return NightOutcome(image: image, base: base.label, choice: choice, nights: contributions, note: note)
    }

    static func ratio(of night: NightMaster, deepest: Double) -> Double {
        deepest > 0 ? night.integration / deepest : 1
    }

    /// Weighted, NaN-aware mean: a pixel every night covered is the weighted average, a pixel only one
    /// night reached is that night's value, and a pixel no night reached stays empty. No feathering and
    /// no seam machinery — the transition at a night's footprint edge is a step, and that is acceptable.
    static func average(_ nights: [(image: Image, weight: Double)], grid: Image) -> Image {
        let w = grid.width, h = grid.height, ch = max(1, grid.channels), n = w * h
        var out = [Float](repeating: 0, count: n * ch)
        let usable = nights.filter { $0.image.width == w && $0.image.height == h && $0.image.channels == ch }
        let list = usable.isEmpty ? nights : usable
        parallelRows(h) { y in
            for i in 0..<w {
                let gi = y * w + i
                for c in 0..<ch {
                    let idx = c * n + gi
                    var sum: Double = 0, ws: Double = 0
                    for entry in list {
                        let v = entry.image.data[idx]
                        guard v.isFinite else { continue }
                        sum += Double(v) * entry.weight; ws += entry.weight
                    }
                    out[idx] = ws > 0 ? Float(sum / ws) : 0
                }
            }
        }
        return Image(width: w, height: h, channels: ch, data: out)
    }

    static func summarise(choice: NightChoice, contributions: [NightContribution]) -> String {
        let kept = contributions.filter { $0.included }
        let detail = kept.map { c in
            let deg = c.label == choice.base ? "base" : "deg \(c.degree)"
            return "\(c.label) \(Self.hours(c.integration)) (\(deg))"
        }.joined(separator: " + ")
        let dropped = contributions.filter { !$0.included }.map { $0.label }
        return "Nights stacked and flattened separately, combined on \(choice.base). \(choice.reason) "
            + "· \(detail)"
            + (dropped.isEmpty ? "" : " · not combined: \(dropped.joined(separator: ", "))")
    }

    /// `9000` → `"2h 30m"`.
    static func hours(_ seconds: Double) -> String {
        let s = Int(seconds.rounded())
        let hh = s / 3600, mm = (s % 3600) / 60
        return hh > 0 ? "\(hh)h \(String(format: "%02d", mm))m" : "\(mm)m"
    }
}
