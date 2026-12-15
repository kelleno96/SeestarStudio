import Foundation

public struct StackSettings: Codable, Hashable, Sendable {
    public var calibration = CalibrationOptions()
    public var integration = IntegrationOptions()
    public var autoRejectFrames = true
    public var fwhmSigma: Double = 2.5          // reject frames with FWHM > median + k·σ
    public var minStarFraction: Double = 0.5    // reject frames with fewer stars than this × median
    public var maxEccentricity: Double = 0.75   // trailing / wind: only frames worse than this AND clearly worse than the night's typical
    public var hardMaxEccentricity: Double = 0.9    // …always rejected above this
    public var centreReferenceOnRotation = true // align to a frame from the middle of the field-rotation range (alt-az)
    public var backgroundSigma: Double = 5      // clouds / dawn
    public var weighting = true
    public var drizzle: Int = 1                 // 1 = off, 2 = 2× Bayer drizzle
    public var drizzlePixfrac: Double = 0.8
    public var autoCrop = true
    public var excluded: Set<String> = []       // file names the user rejected manually
    public var fillGaps = true                  // replace uncovered (NaN) pixels with the background
    public var combine = CombineOptions()       // used when sessions with different filters are stacked together
    /// Take the vignetting (and the camera-fixed part of the light-pollution gradient) out of every frame
    /// before stacking, measured from the lights themselves — see `SkyFlattening`. nil = off (an optional, so
    /// settings saved before it existed still load).
    public var flattenVignetting: Bool? = nil
    /// Cap on frames combined per batch (nil = as many as the disk has room for). For testing batching.
    public var maxFramesPerBatch: Int? = nil
    public var flattensVignetting: Bool { flattenVignetting ?? false }
    public init() {}
}

public struct StackFrame: Codable, Hashable, Sendable {
    public var url: URL
    public var darks: [DarkInfo]                // candidate darks (per night / session)
    public var flats: [FlatInfo] = []           // candidate master flats (any filter; matched per frame)
    public init(url: URL, darks: [DarkInfo], flats: [FlatInfo] = []) { self.url = url; self.darks = darks; self.flats = flats }
}

public struct FrameReport: Codable, Hashable, Sendable, Identifiable {
    public var name: String
    public var url: URL
    public var date: Date?
    public var exposure: Double
    public var temperature: Double
    public var metrics: FrameMetrics?
    public var dark: String?
    public var darkScale: Float?
    public var transform: Affine?
    public var rotation: Double?
    public var registrationRMS: Double?
    public var photometricScale: Float?
    public var weight: Float?
    public var accepted: Bool
    public var reason: String?
    /// Satellite, aeroplane and meteor streaks masked out of this frame (nil = not looked for).
    public var streaks: Int? = nil
    /// The master flat this frame was divided by (nil = none).
    public var flat: String? = nil
    public var id: String { name }
}

public enum StackPhase: String, Sendable {
    case analyzing = "Measuring frames", selecting = "Scoring frames", registering = "Aligning frames",
         warping = "Calibrating & registering", integrating = "Integrating", drizzling = "Drizzling",
         finishing = "Finishing", done = "Done"
}

public struct StackProgress: Sendable {
    public var phase: StackPhase
    public var fraction: Double
    public var message: String
    public var preview: Image?           // low-res running stack (linear)
    public var reports: [FrameReport]?
    public var stepIndex = 0             // multi-filter jobs: which sub-stack is running
    public var stepCount = 1
}

public struct StackResult: Sendable {
    public var image: Image              // linear RGB, cropped
    public var header: FITSHeader
    public var rejectionMap: Image       // high-rejection fraction (cropped)
    public var coverage: Image
    public var reports: [FrameReport]
    public var crop: PixelRect?
    public var referenceName: String
    public var totalExposure: Double
    public var elapsed: Double
    /// How the vignetting was taken out (nil = it wasn't: off, or too few frames).
    public var vignetting: String? = nil
}

public enum StackError: Error, LocalizedError {
    case noFrames, tooFewAccepted(Int), referenceFailed, diskFull(needed: Int64, free: Int64)
    public var errorDescription: String? {
        switch self {
        case .diskFull(let need, let free):
            let f = ByteCountFormatter()
            return "Not enough disk space to stack: even a small batch of registered frames needs \(f.string(fromByteCount: need)), and only \(f.string(fromByteCount: free)) is free (5 GB is kept spare)." 
        case .noFrames: return "No light frames to stack."
        case .tooFewAccepted(let n): return "Only \(n) frame(s) passed quality checks and alignment — at least 2 are needed."
        case .referenceFailed: return "Couldn't find enough stars in the reference frame."
        }
    }
}

/// The full calibration → analysis → registration → integration pipeline.
public final class Stacker: @unchecked Sendable {
    public let settings: StackSettings
    public let cacheDir: URL
    let cancel: CancelToken
    let progress: (StackProgress) -> Void

    private var darkCache: [URL: MasterDark] = [:]
    private var flatCache: [URL: MasterFlat] = [:]
    private let darkLock = NSLock()
    private var darkModels: [Set<URL>: DarkModel?] = [:]

    /// The fitted dark model for a set of master darks (fitted once, shared by all frames).
    func darkModel(_ darks: [DarkInfo]) -> DarkModel? {
        let key = Set(darks.map { $0.url })
        darkLock.lock(); defer { darkLock.unlock() }
        if let m = darkModels[key] { return m }
        let m = DarkModel.canFit(darks) ? try? DarkModel.fit(darks) : nil
        darkModels[key] = m
        return m
    }

    public init(settings: StackSettings, cacheDir: URL, cancel: CancelToken, progress: @escaping (StackProgress) -> Void) {
        self.settings = settings; self.cacheDir = cacheDir; self.cancel = cancel; self.progress = progress
    }

    struct Analysis {
        var stars: [Star]
        var background: [Float]   // per channel (after calibration+debayer)
        var metrics: FrameMetrics
        var pattern: String
        var width: Int, height: Int
    }

    /// The master flat for a frame — none for frames the Seestar saved itself, which it has already
    /// flat-fielded (only the raw frames it hands out over Alpaca need it).
    func flat(for h: FITSHeader, _ f: StackFrame) -> FlatInfo? {
        guard settings.calibration.appliesFlats, !f.flats.isEmpty, !(h.string("CREATOR") ?? "").contains("ZWO") else { return nil }
        return FlatLibrary.best(filter: h.string("FILTER"), date: h.dateObs, in: f.flats)
    }

    func masterFlat(_ info: FlatInfo) -> MasterFlat? {
        darkLock.lock(); defer { darkLock.unlock() }
        if let f = flatCache[info.url] { return f }
        guard let f = try? MasterFlat(info: info) else { return nil }
        flatCache[info.url] = f
        return f
    }

    func masterDark(_ info: DarkInfo) -> MasterDark? {
        darkLock.lock(); defer { darkLock.unlock() }
        if let d = darkCache[info.url] { return d }
        guard let d = try? MasterDark(info: info, bias: 2065 / 65535) else { return nil }
        darkCache[info.url] = d
        return d
    }

    /// Load + calibrate + debayer one frame. `clip` is the saturation mask derived from the raw sensor
    /// data (nil unless saturation-aware combine is on): FITS.read puts a clipped uint16 at exactly
    /// 1.0, and calibration shifts clipped values down by the dark level, so it is measured before
    /// calibration rather than from the calibrated frame or a header keyword.
    func prepare(_ f: StackFrame) throws -> (rgb: Image, header: FITSHeader, cfa: Image, dark: DarkInfo?, darkScale: Float, clip: ClipMask?) {
        let (raw, h) = try FITS.read(f.url)
        let clip = settings.integration.excludeClipped ? ClipMask.derive(from: raw) : nil
        let pattern = BayerPattern(h.bayerPattern ?? "GRBG")
        var darkInfo: DarkInfo? = nil
        var md: MasterDark? = nil
        let exp = h.exposure ?? 10, temp = h.temperature ?? 20
        let darks = DarkLibrary.matching(gain: h.gain.map { Int($0.rounded()) }, in: f.darks)   // never mix gains
        if settings.calibration.useDarks && settings.calibration.darkMode == .modeled,
           let model = darkModel(darks), model.covers(exposure: exp) {
            md = model.master(exposure: exp, temperature: temp)
            darkInfo = md?.info
        } else if settings.calibration.useDarks, let d = DarkLibrary.best(for: exp, temperature: temp, in: darks) {
            darkInfo = d; md = masterDark(d)
        }
        if raw.channels == 3 {   // already colour (rare: Seestar stacks)
            return (raw, h, raw, nil, 0, clip)
        }
        var (cal, k) = Calibrator.calibrate(raw, lightTemperature: h.temperature ?? 20, dark: md, pattern: pattern,
                                            options: settings.calibration)
        if let fi = flat(for: h, f), let mf = masterFlat(fi) { _ = mf.apply(to: &cal) }
        let rgb = GPU.shared.debayer(cal, pattern: h.bayerPattern ?? "GRBG")
        return (rgb, h, cal, darkInfo, k, clip)
    }

    public func run(_ frames: [StackFrame]) throws -> StackResult {
        let t0 = Date()
        guard !frames.isEmpty else { throw StackError.noFrames }
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)

        // ---------------------------------------------------------------- 1. analyse
        var reports = [FrameReport?](repeating: nil, count: frames.count)
        var analyses = [Analysis?](repeating: nil, count: frames.count)
        let measureFlat = settings.flattensVignetting
        var skyGrids = [Int: (nx: Int, ny: Int, levels: [[Float]])]()
        let lock = NSLock()
        var done = 0
        let workers = 6
        DispatchQueue.concurrentPerform(iterations: workers) { wk in
            var i = wk
            while i < frames.count {
                if cancel.isCancelled { return }
                let f = frames[i]
                var rep = FrameReport(name: f.url.lastPathComponent, url: f.url, date: nil, exposure: 0, temperature: 0,
                                      metrics: nil, dark: nil, darkScale: nil, transform: nil, rotation: nil,
                                      registrationRMS: nil, photometricScale: nil, weight: nil, accepted: true, reason: nil)
                if settings.excluded.contains(rep.name) { rep.accepted = false; rep.reason = "Excluded by you" }
                do {
                    let (rgb, h, _, dk, k, _) = try prepare(f)
                    rep.date = h.dateObs; rep.exposure = h.exposure ?? 0; rep.temperature = h.temperature ?? 0
                    rep.dark = dk?.url.lastPathComponent; rep.darkScale = dk == nil ? nil : k
                    rep.flat = flat(for: h, f)?.url.lastPathComponent
                    let lum = rgb.luminance()
                    let (stars, bg) = StarDetector.detect(lum, maxStars: 1500)
                    let m = StarDetector.metrics(stars: stars, background: bg)
                    rep.metrics = m
                    let bgs = (0..<rgb.channels).map { Stats.clippedMedianSigma(Stats.sample(rgb, channel: $0, maxSamples: 100_000)).median }
                    if measureFlat { let g = SkyFlattening.sensorGrid(rgb); lock.lock(); skyGrids[i] = g; lock.unlock() }
                    lock.lock(); analyses[i] = Analysis(stars: stars, background: bgs, metrics: m, pattern: h.bayerPattern ?? "GRBG",
                                                         width: rgb.width, height: rgb.height); lock.unlock()
                } catch {
                    rep.accepted = false; rep.reason = "Unreadable: \(error.localizedDescription)"
                }
                lock.lock()
                reports[i] = rep; done += 1
                let fr = Double(done) / Double(frames.count)
                lock.unlock()
                progress(StackProgress(phase: .analyzing, fraction: fr, message: "Measured \(done) of \(frames.count) frames", preview: nil, reports: nil))
                i += workers
            }
        }
        try cancel.check()
        var reps = reports.map { $0! }

        // ---------------------------------------------------------------- 2. select
        progress(StackProgress(phase: .selecting, fraction: 0, message: "Scoring frame quality", preview: nil, reports: reps))
        let measuredAll = reps.indices.filter { reps[$0].metrics != nil && reps[$0].accepted }
        // Judge frames against others with the same exposure on the same night (sky level & star counts depend on both).
        let groups = Dictionary(grouping: measuredAll) { i -> String in
            let night = reps[i].date.map { Int(($0.timeIntervalSince1970 - 12 * 3600) / 86400) } ?? 0
            return "\(Int((reps[i].exposure * 10).rounded()))-\(night)"
        }
        for (_, measured) in groups {
            if settings.autoRejectFrames && measured.count >= 5 {
                func ms(_ f: (FrameMetrics) -> Double) -> (Double, Double) {
                    let v = measured.map { Float(f(reps[$0].metrics!)) }
                    let (m, s) = Stats.medianSigma(v)
                    return (Double(m), Double(max(s, 1e-9)))
                }
                let (fm, fs) = ms { $0.fwhm }
                let (sm, _) = ms { Double($0.starCount) }
                let (bm, bs) = ms { $0.background }
                let (em, es) = ms { $0.eccentricity }
                // Alt-az field rotation smears stars a little in every sub, so judge shape against the night's
                // typical shape rather than a fixed number; only clear outliers (wind, a bump) go.
                // The hard limit is for nights when stars are normally round: when every frame is that elongated
                // (long subs near the pole, where the field turns fastest), it would throw out the rounder half
                // of perfectly ordinary frames, so it never sits closer than 0.05 above the typical frame.
                let relative = em + max(0.05, 2.5 * es)
                let eLimit = max(settings.maxEccentricity, min(max(settings.hardMaxEccentricity, em + 0.05), relative))
                for i in measured {
                    let m = reps[i].metrics!
                    if m.starCount < 12 { reps[i].accepted = false; reps[i].reason = "Too few stars (\(m.starCount))" }
                    else if m.fwhm > fm + settings.fwhmSigma * fs && m.fwhm > fm * 1.15 { reps[i].accepted = false; reps[i].reason = String(format: "Blurry: FWHM %.2f px vs median %.2f", m.fwhm, fm) }
                    else if Double(m.starCount) < settings.minStarFraction * sm { reps[i].accepted = false; reps[i].reason = "Few stars (\(m.starCount) vs median \(Int(sm))) — clouds or haze?" }
                    else if m.eccentricity > eLimit { reps[i].accepted = false; reps[i].reason = String(format: "Elongated stars (e = %.2f vs typical %.2f) — wind or tracking", m.eccentricity, em) }
                    else if m.background > bm + settings.backgroundSigma * bs && m.background > bm * 1.3 { reps[i].accepted = false; reps[i].reason = "Bright sky — clouds, moon or dawn" }
                }
            } else {
                for i in measured where (reps[i].metrics?.starCount ?? 0) < 12 { reps[i].accepted = false; reps[i].reason = "Too few stars" }
            }
        }

        // Reference: highest quality score.
        let candidates = reps.indices.filter { reps[$0].accepted && analyses[$0] != nil }
        guard candidates.count >= 1 else { throw StackError.tooFewAccepted(0) }
        func score(_ m: FrameMetrics) -> Double { Double(m.starCount) * m.snr / max(1, m.fwhm * m.fwhm) / max(0.2, 1 - m.eccentricity) }
        var refIdx = candidates.max { score(reps[$0].metrics!) < score(reps[$1].metrics!) }!
        var ref = analyses[refIdx]!
        guard ref.stars.count >= 8 else { throw StackError.referenceFailed }
        let refPts = ref.stars.map { ($0.x, $0.y) }

        // ---------------------------------------------------------------- 3. register
        done = 0
        DispatchQueue.concurrentPerform(iterations: candidates.count) { k in
            let i = candidates[k]
            guard let a = analyses[i] else { return }
            var rep: FrameReport
            lock.lock(); rep = reps[i]; lock.unlock()
            if i == refIdx {
                rep.transform = .identity; rep.rotation = 0; rep.registrationRMS = 0; rep.photometricScale = 1
            } else if let r = StarMatcher.match(from: a.stars.map { ($0.x, $0.y) }, to: refPts) {
                rep.transform = r.transform; rep.rotation = r.transform.rotationDegrees; rep.registrationRMS = r.rms
                // Photometric scale from matched unsaturated star fluxes.
                var ratios = [Float]()
                for (fi, ti) in r.pairs where !a.stars[fi].saturated && !ref.stars[ti].saturated && a.stars[fi].flux > 0 {
                    ratios.append(Float(ref.stars[ti].flux / a.stars[fi].flux))
                }
                rep.photometricScale = ratios.count >= 5 ? Stats.median(ratios) : 1
            } else {
                rep.accepted = false; rep.reason = "Couldn't align (star pattern not found)"
            }
            lock.lock(); reps[i] = rep; done += 1; let fr = Double(done) / Double(candidates.count); lock.unlock()
            progress(StackProgress(phase: .registering, fraction: fr, message: "Aligned \(done) of \(candidates.count)", preview: nil, reports: nil))
        }
        try cancel.check()
        let accepted = reps.indices.filter { reps[$0].accepted && reps[$0].transform != nil }
        guard accepted.count >= 2 else { throw StackError.tooFewAccepted(accepted.count) }

        // Alt-az field rotation: re-reference to a frame from the middle of the rotation range, so the frames
        // turn at most half the range either way and the area they all share (the final crop) is as big as it gets.
        if settings.centreReferenceOnRotation {
            let rots = accepted.map { reps[$0].transform!.rotationDegrees }.sorted()
            let spread = rots.last! - rots.first!
            if spread > 4 {
                let mid = (rots.first! + rots.last!) / 2
                let tol = max(1.5, spread * 0.06)
                let near = accepted.filter { abs(reps[$0].transform!.rotationDegrees - mid) <= tol && analyses[$0] != nil }
                let pool = near.isEmpty ? [accepted.min { abs(reps[$0].transform!.rotationDegrees - mid) < abs(reps[$1].transform!.rotationDegrees - mid) }!] : near
                let k = pool.max { score(reps[$0].metrics!) < score(reps[$1].metrics!) }!
                if k != refIdx, let newRef = analyses[k], newRef.stars.count >= 8 {
                    let back = reps[k].transform!.inverse          // old reference → frame k
                    let sk = reps[k].photometricScale ?? 1
                    for i in accepted {
                        let t = back.compose(reps[i].transform!)
                        reps[i].transform = t; reps[i].rotation = t.rotationDegrees
                        reps[i].photometricScale = (reps[i].photometricScale ?? 1) / sk
                    }
                    reps[k].transform = .identity; reps[k].rotation = 0; reps[k].photometricScale = 1
                    refIdx = k; ref = newRef
                }
            }
        }

        // Normalisation & weights.
        let refBg = ref.background
        let refNoise = ref.metrics.noise
        for i in accepted {
            let s = reps[i].photometricScale ?? 1
            let noise = (analyses[i]!.metrics.noise) * Double(s)
            reps[i].weight = settings.weighting ? Float(pow(refNoise / max(noise, 1e-9), 2)) : 1
        }
        progress(StackProgress(phase: .registering, fraction: 1, message: "\(accepted.count) of \(frames.count) frames accepted", preview: nil, reports: reps))

        // Vignetting (no flats): measured across the accepted frames, in camera coordinates, and divided out of
        // each frame before it's warped. Frames of another size than the reference are left as they are.
        var frameFlat: FrameFlat? = nil
        var flatNote: String? = nil
        if measureFlat, let (ff, note) = SkyFlattening.flat(from: accepted.filter { analyses[$0]?.width == ref.width && analyses[$0]?.height == ref.height }
                                                                          .compactMap { skyGrids[$0] }, width: ref.width, height: ref.height) {
            frameFlat = ff
            flatNote = note
            progress(StackProgress(phase: .registering, fraction: 1, message: note, preview: nil, reports: nil))
        }

        // ---------------------------------------------------------------- 4. calibrate + warp to cache
        let W = ref.width, H = ref.height
        var norms = [Int: NormalizedInput]()
        let pw = max(1, W / 4), ph = max(1, H / 4)
        var previewSum = [Float](repeating: 0, count: pw * ph * 3), previewW = [Float](repeating: 0, count: pw * ph * 3)
        done = 0
        let warpWorkers = 4

        // Every registered frame waits on disk (Float16, ~46 MB for a Seestar frame) until they're combined.
        // A big stack can need more room than the disk has, so it's combined in batches that fit, each with
        // its own outlier rejection, and the batches averaged by how many frames each one had at each pixel.
        // Batches take every k-th frame, so each spans all the nights.
        let perFrame = Int64(W * H * 3 * 2)
        let free = (try? cacheDir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage ?? Int64.max
        let room = max(0, free - max(5_000_000_000, free / 10))           // leave 5 GB or a tenth free
        let fit = min(settings.maxFramesPerBatch ?? .max, Int(min(Int64(accepted.count), room / perFrame)))
        guard fit >= min(accepted.count, 10) else {
            throw StackError.diskFull(needed: perFrame * Int64(min(accepted.count, 10)), free: free)
        }
        let nBatches = Int((Double(accepted.count) / Double(max(1, fit))).rounded(.up))
        let batches = (0..<nBatches).map { b in stride(from: b, to: accepted.count, by: nBatches).map { accepted[$0] } }
        if nBatches > 1 {
            progress(StackProgress(phase: .warping, fraction: 0, message: String(format: "All %d registered frames at once would need %.0f GB of disk — combining them in %d batches instead", accepted.count, Double(perFrame * Int64(accepted.count)) / 1e9, nBatches), preview: nil, reports: nil))
        }

        var parts = [IntegrationResult]()
        for (bi, subset) in batches.enumerated() {
        var cached = [Int: CachedFrame]()
        var streaks = [Int: [Streak]]()
        var thrown: Error?
                DispatchQueue.concurrentPerform(iterations: warpWorkers) { wk in
                    var k = wk
                    while k < subset.count {
                        if cancel.isCancelled || thrown != nil { return }
                        let i = subset[k]
                        do {
                            var (rgb, _, _, _, _, clip) = try prepare(frames[i])
                            frameFlat?.apply(to: &rgb)
                            let inv = reps[i].transform!.inverse
                            let warped = GPU.shared.warpLanczos(rgb, inverse: inv, outWidth: W, outHeight: H)
                            // Carry the saturation mask through the same registration transform, one plane at a
                            // time to keep the transient buffers small: a warped sample ≥ 0.5 means the pixel
                            // landed on clipped sensor data.
                            var mask: ClipMask? = nil
                            if let clip {
                                var m = ClipMask(width: W, height: H, channels: clip.channels)
                                for c in 0..<clip.channels {
                                    let wm = GPU.shared.warpLanczos(clip.planeImage(c), inverse: inv, outWidth: W, outHeight: H)
                                    for i in 0..<(W * H) where wm.data[i] >= 0.5 { m.set(channel: c, pixel: i) }
                                }
                                mask = m
                            }
                            // Satellites, aeroplanes, meteors: found in the registered frame, so they line up across frames.
                            let found = StreakDetector.detect(warped.luminance())
                            let cf = try CachedFrame.write(warped, to: cacheDir.appendingPathComponent("f\(i).f16"))
                            let a = analyses[i]!
                            let s = reps[i].photometricScale ?? 1
                            let inp = NormalizedInput(frame: cf, offset: a.background, scale: s, target: refBg, weight: reps[i].weight ?? 1, clip: mask)
                            let small = warped.resized(width: pw, height: ph)
                            lock.lock()
                            cached[i] = cf; norms[i] = inp; streaks[i] = found
                            for c in 0..<3 { for j in 0..<(pw * ph) {
                                let v = small.data[c * pw * ph + j]
                                if v.isFinite { previewSum[c * pw * ph + j] += ((v - a.background[c]) * s + refBg[c]); previewW[c * pw * ph + j] += 1 }
                            } }
                            done += 1
                            let fr = Double(done) / Double(accepted.count)
                            let snap: Image? = (done % 4 == 0 || done == accepted.count) ?
                                Image(width: pw, height: ph, channels: 3, data: zip(previewSum, previewW).map { $1 > 0 ? $0 / $1 : 0 }) : nil
                            lock.unlock()
                            progress(StackProgress(phase: .warping, fraction: fr, message: batches.count > 1 ? "Registered \(done) of \(accepted.count) frames (batch \(bi + 1) of \(batches.count))" : "Registered \(done) of \(accepted.count) frames", preview: snap, reports: nil))
                        } catch { lock.lock(); thrown = error; lock.unlock() }
                        k += warpWorkers
                    }
                }
        defer { for c in cached.values { c.delete() } }
        if let t = thrown { throw t }
        try cancel.check()

        // Something found in the same place in many frames is in the sky, not passing through: keep it.
        let kept = subset.filter { norms[$0] != nil }
        let cleaned = StreakDetector.dropRecurring(kept.map { streaks[$0] ?? [] })
        for (k, i) in kept.enumerated() { norms[i]?.streaks = cleaned[k]; reps[i].streaks = cleaned[k].count }

        // ---------------------------------------------------------------- 5. integrate
        let inputs = subset.compactMap { norms[$0] }
        let label = batches.count > 1 ? " (batch \(bi + 1) of \(batches.count))" : ""
        parts.append(try Integrator.integrate(inputs, options: settings.integration, cancel: cancel) { f in
            self.progress(StackProgress(phase: .integrating, fraction: f, message: (self.settings.integration.excludeClipped ? "Combining \(inputs.count) frames, taking clipped pixels from unsaturated exposures" : "Combining \(inputs.count) frames with outlier rejection") + label, preview: nil, reports: nil))
        })
        for c in cached.values { c.delete() }
        cached.removeAll()
        }
        let integ = parts.count == 1 ? parts[0] : Integrator.merge(parts)
        var image = integ.image
        var rejection = integ.rejectedHigh
        var coverage = integ.coverage

        // ---------------------------------------------------------------- 6. drizzle (optional)
        if settings.drizzle > 1 {
            image = try Drizzle.bayerDrizzle(frames: accepted.map { frames[$0] }, transforms: accepted.map { reps[$0].transform! },
                                             normalization: accepted.map { norms[$0]! }, reference: image,
                                             scale: settings.drizzle, pixfrac: settings.drizzlePixfrac,
                                             prepare: { try self.prepare($0) }, cancel: cancel) { f in
                self.progress(StackProgress(phase: .drizzling, fraction: f, message: "Bayer drizzle \(self.settings.drizzle)×", preview: nil, reports: nil))
            }
            rejection = rejection.resized(width: image.width, height: image.height)
            coverage = coverage.resized(width: image.width, height: image.height)
        }

        // ---------------------------------------------------------------- 7. crop + header
        progress(StackProgress(phase: .finishing, fraction: 0.5, message: "Cropping and writing", preview: nil, reports: nil))
        var crop: PixelRect? = nil
        if settings.autoCrop {
            crop = AutoCrop.rect(coverage: coverage, minFraction: 0.6)
            if let c = crop {
                image = image.cropped(c); rejection = rejection.cropped(c); coverage = coverage.cropped(c)
            }
        }
        // Fill any remaining NaNs (uncovered corners) with the background.
        if settings.fillGaps { for c in 0..<image.channels {
            let bgc = refBg[min(c, refBg.count - 1)]
            for i in (c * image.planeSize)..<((c + 1) * image.planeSize) where !image.data[i].isFinite { image.data[i] = bgc }
        } }

        var header = (try? FITS.readHeader(frames[refIdx].url)) ?? FITSHeader()
        for k in ["BZERO", "BSCALE", "BAYERPAT", "XORGSUBF", "YORGSUBF"] { header.remove(k) }
        let totalExp = accepted.reduce(0.0) { $0 + reps[$1].exposure }
        header.set("STACKCNT", accepted.count, comment: "Frames integrated")
        header.set("TOTALEXP", totalExp, comment: "Total exposure, seconds")
        header.setString("CREATOR", "SeestarStudio", comment: "Stacking software")
        header.setString("REFFRAME", reps[refIdx].name, comment: "Registration reference")
        if settings.drizzle > 1 { header.set("DRIZZLE", settings.drizzle, comment: "Bayer drizzle scale") }
        if settings.integration.excludeClipped {
            header.set("SATFIX", integ.rescuedPixels, comment: "Pixels combined from unsaturated exposures")
        }
        if let c = crop { header.set("CROPX", c.x); header.set("CROPY", c.y) }
        header.setString("IMAGETYP", "Master Light")

        progress(StackProgress(phase: .done, fraction: 1, message: "Stacked \(accepted.count) frames", preview: nil, reports: reps))
        if flatNote != nil { header.set("SYNFLAT", 1, comment: "vignetting measured from the lights, divided out") }
        return StackResult(image: image, header: header, rejectionMap: rejection, coverage: coverage, reports: reps, crop: crop,
                           referenceName: reps[refIdx].name, totalExposure: totalExp, elapsed: Date().timeIntervalSince(t0),
                           vignetting: flatNote)
    }
}

public enum AutoCrop {
    /// Largest axis-aligned rectangle where coverage ≥ minFraction × max coverage.
    public static func rect(coverage: Image, minFraction: Float) -> PixelRect? {
        let f = 8
        let w = coverage.width / f, h = coverage.height / f
        guard w > 2, h > 2 else { return nil }
        let small = coverage.resized(width: w, height: h)
        let mx = small.data.max() ?? 0
        guard mx > 0 else { return nil }
        let thr = mx * minFraction
        // Maximal rectangle in a binary matrix (histogram method).
        var heights = [Int](repeating: 0, count: w)
        var best = (area: 0, x: 0, y: 0, w: 0, h: 0)
        for y in 0..<h {
            for x in 0..<w { heights[x] = small.data[y * w + x] >= thr ? heights[x] + 1 : 0 }
            var stack = [Int]()
            for x in 0...w {
                let hh = x < w ? heights[x] : 0
                while let top = stack.last, heights[top] >= hh {
                    stack.removeLast()
                    let height = heights[top]
                    let left = stack.last.map { $0 + 1 } ?? 0
                    let width = x - left
                    if height * width > best.area { best = (height * width, left, y - height + 1, width, height) }
                    if x == w && stack.isEmpty { break }
                }
                if x < w { stack.append(x) }
            }
        }
        guard best.area > 0 else { return nil }
        // Shrink by one cell to stay safely inside, then scale back.
        let r = PixelRect(x: (best.x + 1) * f, y: (best.y + 1) * f, width: max(1, best.w - 2) * f, height: max(1, best.h - 2) * f)
        let full = PixelRect(x: 0, y: 0, width: coverage.width, height: coverage.height)
        if r.width * r.height > full.width * full.height * 98 / 100 { return nil }
        return r.clamped(width: coverage.width, height: coverage.height)
    }
}
