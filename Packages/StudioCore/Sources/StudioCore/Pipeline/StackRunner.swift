import Foundation

/// Runs a stack (or mosaic) for library sessions and saves everything into a new stack folder.
public enum StackRunner {
    public static func run(library: Library, target: String, sessions: [SessionRecord], settings: StackSettings,
                           mosaic: Bool, title: String, cancel: CancelToken,
                           progress: @escaping (StackProgress) -> Void) throws -> StackRecord {
        let darks = library.darks()
        var frames = [StackFrame]()
        var settings = settings
        var bySession = [String: [StackFrame]]()
        for s in sessions {
            var nightFrames = [StackFrame]()
            for f in library.frames(session: s.id) {
                if f.excluded { settings.excluded.insert(f.name) }
                let sf = StackFrame(url: f.path, darks: darks)
                frames.append(sf); nightFrames.append(sf)
            }
            if !nightFrames.isEmpty { bySession[s.id] = nightFrames }
        }
        let byNight = StackRunner.nights(in: sessions) { bySession[$0.id] ?? [] }
        let (id, folder) = library.newStackFolder(target: target)
        let cache = library.cacheDir.appendingPathComponent(id)
        defer { try? FileManager.default.removeItem(at: cache) }

        let image: Image, header: FITSHeader, reports: [FrameReport], rejection: Image?, total: Double
        var nightNote: String? = nil
        if mosaic {
            let m = try MosaicBuilder(settings: settings, cacheDir: cache, cancel: cancel, progress: progress).run(frames)
            image = m.image; header = m.header; reports = m.reports; rejection = nil; total = m.totalExposure
        } else if usesNightWiseBackground(byNight, settings: settings) {
            // Several nights in this filter group: stack each night on its own, flatten each night's sky
            // separately, then combine — one polynomial over the blend of different nights' gradients fits
            // none of them.
            let (r, note) = try runNights(nights: byNight, settings: settings, cacheDir: cache, cancel: cancel, progress: progress)
            image = r.image; header = r.header; reports = r.reports; rejection = r.rejectionMap; total = r.totalExposure
            nightNote = note
        } else {
            let r = try Stacker(settings: settings, cacheDir: cache, cancel: cancel, progress: progress).run(frames)
            image = r.image; header = r.header; reports = r.reports; rejection = r.rejectionMap; total = r.totalExposure
        }

        // Try to plate-solve so annotations, colour calibration and the atlas work.
        var hdr = header
        progress(StackProgress(phase: .finishing, fraction: 0.6, message: "Plate solving", preview: nil, reports: nil))
        if !WCS.hasSolution(hdr), let sol = try? PlateSolver.solve(image, hint: hdr) {
            sol.write(into: &hdr)
        }

        progress(StackProgress(phase: .finishing, fraction: 0.8, message: "Saving master", preview: nil, reports: nil))
        let fitsURL = folder.appendingPathComponent("master.fits")
        try FITS.write(image, header: hdr, to: fitsURL)
        let previewURL = folder.appendingPathComponent("preview.jpg")
        let prev = Stretch.auto(BackgroundExtraction.quick(image))
        if let cg = ImageExport.cgImage(prev) { try? ImageExport.write(cg, to: previewURL, type: .jpeg, quality: 0.88) }
        if let rej = rejection {
            var r = rej.downsampled(maxEdge: 1600)
            r.mapInPlace { min(1, $0 * 6) }
            try? FITS.write(rej, to: folder.appendingPathComponent("rejection.fits"))
            if let cg = ImageExport.cgImage(r) { try? ImageExport.write(cg, to: folder.appendingPathComponent("rejection.jpg"), type: .jpeg) }
        }
        if nightNote != nil {
            // Every night's sky was already removed before the nights were combined, so the edit must not
            // flatten the combined master a second time (the IR-cut + LP combine does the same).
            var recipe = EditRecipe()
            recipe.backgroundEnabled = false
            try? JSONEncoder().encode(recipe).write(to: folder.appendingPathComponent("edit.json"))
        }
        let enc = JSONEncoder(); enc.outputFormatting = .prettyPrinted; enc.dateEncodingStrategy = .iso8601
        try? enc.encode(reports).write(to: folder.appendingPathComponent("frames.json"))
        try? enc.encode(settings).write(to: folder.appendingPathComponent("settings.json"))

        // Remember per-frame measurements in the library.
        for r in reports { if let m = r.metrics { library.setMetrics(m, for: r.url) } }

        let accepted = reports.filter { $0.accepted }
        let fwhms = accepted.compactMap { $0.metrics?.fwhm }.map { Float($0) }
        let wcs = WCS(header: hdr)
        let center = wcs?.pixelToSky(Double(image.width) / 2, Double(image.height) / 2)
        let rec = StackRecord(id: id, target: target, title: title, kind: mosaic ? .mosaic : .stack, created: Date(),
                              frameCount: accepted.count, totalExposure: total, folder: folder, fits: fitsURL,
                              preview: previewURL, fwhm: fwhms.isEmpty ? nil : Double(Stats.median(fwhms)),
                              sessions: sessions.map { $0.id }, notes: nightNote,
                              ra: center?.ra ?? hdr.ra, dec: center?.dec ?? hdr.dec, drizzle: settings.drizzle)
        try library.saveStack(rec)
        progress(StackProgress(phase: .done, fraction: 1, message: "Saved", preview: nil, reports: reports))
        return rec
    }

    static func filterLabel(_ f: String) -> String { f == "IRCUT" ? "IR-cut" : (f == "LP" ? "LP" : f) }

    /// The nights a group of sessions contributes frames to, in session order, with the frames of each
    /// night together. Two sessions from the same night are one night here.
    static func nights(in sessions: [SessionRecord], framesOf: (SessionRecord) -> [StackFrame]) -> [(label: String, frames: [StackFrame])] {
        var out = [(label: String, frames: [StackFrame])]()
        for s in sessions {
            let f = framesOf(s)
            guard !f.isEmpty else { continue }
            let label = s.night.isEmpty ? (s.start.map { Library.night(for: $0) } ?? s.id) : s.night
            if let i = out.firstIndex(where: { $0.label == label }) { out[i].frames += f }
            else { out.append((label, f)) }
        }
        return out
    }

    /// Night-wise background removal runs only when more than one night contributes to this filter group
    /// and the setting is on; a single night keeps today's single-pass behaviour exactly.
    static func usesNightWiseBackground(_ nights: [(label: String, frames: [StackFrame])], settings: StackSettings) -> Bool {
        settings.nightWiseBackground && nights.count > 1
    }

    /// Stack one filter group night by night: every night goes through the ordinary `Stacker` on its own
    /// frames, each night's master has its own sky surface fitted and subtracted, and the flattened nights
    /// are then combined onto the automatically chosen base night (see `NightCombiner`). Returns the
    /// combined result and the note recording which night was the base and why.
    static func runNights(nights: [(label: String, frames: [StackFrame])], settings: StackSettings, cacheDir: URL,
                          cancel: CancelToken, progress: @escaping (StackProgress) -> Void) throws -> (StackResult, String) {
        var results = [(master: NightMaster, stack: StackResult)]()
        for (k, n) in nights.enumerated() {
            try cancel.check()
            let label = n.label
            let res = try Stacker(settings: settings, cacheDir: cacheDir.appendingPathComponent("n\(k)"),
                                  cancel: cancel, progress: { p in
                var q = p
                q.message = "Night \(label) (\(k + 1) of \(nights.count)): \(p.message)"
                progress(q)
            }).run(n.frames)
            results.append((NightMaster(label: label, image: res.image, header: res.header, reports: res.reports), res))
        }
        let out = try NightCombiner.combine(results.map { $0.master }, cancel: cancel) { message, fraction, step, steps in
            progress(StackProgress(phase: .finishing, fraction: fraction, message: message, preview: nil, reports: nil,
                                    stepIndex: step, stepCount: steps))
        }
        // A night that could not be lined up with the base is not in the master, so its frames are not
        // counted in the record either; the note says which nights were left out.
        let kept = Set(out.nights.filter { $0.included }.map { $0.label })
        var reports = [FrameReport]()
        for r in results where kept.contains(r.master.label) { reports += r.master.reports }
        let base = results.first { $0.master.label == out.base } ?? results[0]
        let accepted = reports.filter { $0.accepted }
        let totalExp = accepted.reduce(0.0) { $0 + $1.exposure }
        var hdr = base.master.header
        for k in ["STACKCNT", "TOTALEXP", "REFFRAME", "NIGHTS", "NIGHTBASE", "NIGHTSTACK", "NIGHTSCORE"] { hdr.remove(k) }
        hdr.set("STACKCNT", accepted.count, comment: "Frames integrated")
        hdr.set("TOTALEXP", totalExp, comment: "Total exposure, seconds")
        hdr.setString("REFFRAME", "night \(out.base)", comment: "Base night of the combined master")
        hdr.set("NIGHTS", results.count, comment: "Nights stacked and flattened separately")
        hdr.setString("NIGHTBASE", out.base, comment: "Night the combined master is built on")
        hdr.setString("NIGHTSTACK", "night-wise: each night's sky removed before the nights were combined",
                      comment: "Background removal")
        hdr.setString("NIGHTSCORE", out.note, comment: "How the base night was chosen")
        hdr.setString("CREATOR", "SeestarStudio", comment: "Stacking software")
        let r = StackResult(image: out.image, header: hdr, rejectionMap: base.stack.rejectionMap,
                            coverage: base.stack.coverage, reports: reports, crop: base.stack.crop,
                            referenceName: "night \(out.base)", totalExposure: totalExp, elapsed: 0)
        return (r, out.note)
    }

    /// Stack sessions that may use different filters: each filter is stacked on its own, then IR-cut and LP
    /// are combined automatically. Returns the final (combined, if possible) stack.
    public static func runAll(library: Library, target: String, sessions: [SessionRecord], settings: StackSettings,
                              mosaic: Bool, title: String, cancel: CancelToken,
                              progress: @escaping (StackProgress) -> Void) throws -> (final: StackRecord, all: [StackRecord], note: String?) {
        let groups = Dictionary(grouping: sessions, by: { $0.filter })
        if groups.count <= 1 {
            let r = try run(library: library, target: target, sessions: sessions, settings: settings, mosaic: mosaic,
                            title: title, cancel: cancel, progress: progress)
            return (r, [r], nil)
        }
        let order = groups.keys.sorted { a, b in
            let rank = ["IRCUT": 0, "LP": 1]
            return (rank[a] ?? 2, a) < (rank[b] ?? 2, b)
        }
        let canCombine = groups["IRCUT"] != nil && groups["LP"] != nil
        let steps = order.count + (canCombine ? 1 : 0)
        var recs = [String: StackRecord](), all = [StackRecord]()
        for (k, f) in order.enumerated() {
            try cancel.check()
            let label = filterLabel(f)
            let r = try run(library: library, target: target, sessions: groups[f]!, settings: settings, mosaic: mosaic,
                            title: "\(title) · \(label)", cancel: cancel) { p in
                var q = p
                q.stepIndex = k; q.stepCount = steps
                q.message = "\(label) stack (\(k + 1) of \(steps)): \(p.message)"
                if q.phase == .done && k < steps - 1 { q.phase = .finishing }
                progress(q)
            }
            recs[f] = r; all.append(r)
        }
        guard canCombine, let base = recs["IRCUT"], let ov = recs["LP"] else {
            return (all.last!, all, "Different filters were stacked separately (no IR-cut + LP pair to combine).")
        }
        progress(StackProgress(phase: .finishing, fraction: 0.2, message: "Combining IR-cut + LP (\(settings.combine.mode.rawValue))",
                               preview: nil, reports: nil, stepIndex: steps - 1, stepCount: steps))
        do {
            func load(_ s: StackRecord) throws -> (Image, FITSHeader) { try FITS.read(s.fits) }
            let c = try StackCombiner(base: try load(base), overlay: try load(ov))
            let img = c.combine(settings.combine)
            var combined = try library.saveCombined(img, combiner: c, options: settings.combine, base: base, overlay: ov)
            combined.title = "\(title) · \(settings.combine.mode.rawValue)"
            try library.saveStack(combined)
            all.append(combined)
            progress(StackProgress(phase: .done, fraction: 1, message: "Saved", preview: nil, reports: nil, stepIndex: steps - 1, stepCount: steps))
            return (combined, all, nil)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return (base, all, "Stacked IR-cut and LP separately, but couldn't combine them: \(error.localizedDescription)")
        }
    }

    /// Load the per-frame report saved next to a stack.
    public static func reports(for stack: StackRecord) -> [FrameReport] {
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        guard let d = try? Data(contentsOf: stack.folder.appendingPathComponent("frames.json")) else { return [] }
        return (try? dec.decode([FrameReport].self, from: d)) ?? []
    }
}
