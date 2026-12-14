import Foundation

/// Runs a stack (or mosaic) for library sessions and saves everything into a new stack folder.
public enum StackRunner {
    public static func run(library: Library, target: String, sessions: [SessionRecord], settings: StackSettings,
                           mosaic: Bool, title: String, cancel: CancelToken,
                           progress: @escaping (StackProgress) -> Void) throws -> StackRecord {
        let darks = library.darks(), flats = library.flats()
        var frames = [StackFrame]()
        var settings = settings
        for s in sessions {
            for f in library.frames(session: s.id) {
                if f.excluded { settings.excluded.insert(f.name) }
                frames.append(StackFrame(url: f.path, darks: darks, flats: flats))
            }
        }
        let (id, folder) = library.newStackFolder(target: target)
        let cache = library.cacheDir.appendingPathComponent(id)
        defer { try? FileManager.default.removeItem(at: cache) }

        let image: Image, header: FITSHeader, reports: [FrameReport], rejection: Image?, total: Double
        if mosaic {
            let m = try MosaicBuilder(settings: settings, cacheDir: cache, cancel: cancel, progress: progress).run(frames)
            image = m.image; header = m.header; reports = m.reports; rejection = nil; total = m.totalExposure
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
                              sessions: sessions.map { $0.id }, notes: nil,
                              ra: center?.ra ?? hdr.ra, dec: center?.dec ?? hdr.dec, drizzle: settings.drizzle)
        try library.saveStack(rec)
        progress(StackProgress(phase: .done, fraction: 1, message: "Saved", preview: nil, reports: reports))
        return rec
    }

    static func filterLabel(_ f: String) -> String { f == "IRCUT" ? "IR-cut" : (f == "LP" ? "LP" : f) }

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
