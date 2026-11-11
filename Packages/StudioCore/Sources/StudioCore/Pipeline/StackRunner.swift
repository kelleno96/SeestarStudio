import Foundation

/// Runs a stack (or mosaic) for library sessions and saves everything into a new stack folder.
public enum StackRunner {
    public static func run(library: Library, target: String, sessions: [SessionRecord], settings: StackSettings,
                           mosaic: Bool, title: String, cancel: CancelToken,
                           progress: @escaping (StackProgress) -> Void) throws -> StackRecord {
        let darks = library.darks()
        var frames = [StackFrame]()
        var settings = settings
        for s in sessions {
            for f in library.frames(session: s.id) {
                if f.excluded { settings.excluded.insert(f.name) }
                frames.append(StackFrame(url: f.path, darks: darks))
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
        let prev = Stretch.auto(BackgroundExtraction.quick(image.downsampled(maxEdge: 1600)))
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

    /// Load the per-frame report saved next to a stack.
    public static func reports(for stack: StackRecord) -> [FrameReport] {
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        guard let d = try? Data(contentsOf: stack.folder.appendingPathComponent("frames.json")) else { return [] }
        return (try? dec.decode([FrameReport].self, from: d)) ?? []
    }
}
