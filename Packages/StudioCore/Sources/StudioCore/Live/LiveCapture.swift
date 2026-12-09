import Foundation

extension Library {
    /// File a frame captured live into the library exactly as if it had been imported from the Seestar:
    /// `Targets/<target>/<night>/Light_<target>_<exp>s_<filter>_<yyyyMMdd-HHmmss>.fit` plus a thumbnail, and
    /// register its session and frame so stacking picks it up.
    @discardableResult
    public func addLiveFrame(_ e: RigExposure, target: String, mosaic: Bool = false, thumbnail: Data? = nil) throws -> URL {
        let date = e.header.dateObs ?? Date()
        let exposure = e.header.exposure ?? 0
        let filter = e.header.string("FILTER") ?? "IRCUT"
        let night = Library.night(for: date)
        let dir = targetsDir.appendingPathComponent(safeName(target)).appendingPathComponent(night + (mosaic ? " mosaic" : ""))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let df = DateFormatter(); df.locale = Locale(identifier: "en_US_POSIX"); df.dateFormat = "yyyyMMdd-HHmmss"
        let name = "Light_\(target)_\(String(format: "%.1f", exposure))s_\(filter)_\(df.string(from: date)).fit"
        let url = dir.appendingPathComponent(name)
        try FITS.write(e.cfa, header: e.header, to: url, depth: .uint16)
        if let thumbnail { try? thumbnail.write(to: URL(fileURLWithPath: url.deletingPathExtension().path + "_thn.jpg")) }
        let id = Library.sessionID(target: target, night: night, exposure: exposure, filter: filter, mosaic: mosaic)
        let h = e.header
        try db.transaction {
            try upsertSession(SessionRecord(id: id, target: target, night: night, exposure: exposure, filter: filter, isMosaic: mosaic,
                                            frameCount: 0, totalExposure: 0, start: nil, end: nil, folder: dir, ra: h.ra, dec: h.dec))
            try upsertFrame(FrameRecord(path: url, name: name, session: id, date: date, exposure: exposure,
                                        temperature: h.temperature, ra: h.ra, dec: h.dec, metrics: nil, excluded: false))
        }
        return url
    }
}
