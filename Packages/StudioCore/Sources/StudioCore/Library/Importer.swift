import Foundation

public struct PendingSession: Identifiable, Hashable, Sendable {
    public var id: String
    public var target: String
    public var night: String
    public var exposure: Double
    public var filter: String
    public var isMosaic: Bool
    public var files: [URL]
    public var newFiles: [URL]
    public var bytes: Int64
    public var thumbnail: URL?
}

public struct DeviceScan: Sendable {
    public var root: URL
    public var deviceName: String
    public var sessions: [PendingSession]
    public var seestarStacks: [URL]        // Stacked_*.fit the library doesn't have yet
    public var darks: [URL]                // master darks the library doesn't have yet
    public var newBytes: Int64 { sessions.reduce(0) { $0 + $1.bytes } }
    public var newFrameCount: Int { sessions.reduce(0) { $0 + $1.newFiles.count } }
}

public struct ImportProgress: Sendable {
    public var fraction: Double
    public var message: String
    public var bytesPerSecond: Double
    public init(fraction: Double, message: String, bytesPerSecond: Double) {
        self.fraction = fraction; self.message = message; self.bytesPerSecond = bytesPerSecond
    }
}

public enum SeestarDevice {
    /// Mounted volumes that look like a Seestar (contain MyWorks/).
    public static func mountedRoots() -> [URL] {
        let vols = (try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: "/Volumes"), includingPropertiesForKeys: nil)) ?? []
        return vols.filter { FileManager.default.fileExists(atPath: $0.appendingPathComponent("MyWorks").path) }
    }

    /// Scan a Seestar volume (or any folder of Seestar captures) for things not yet in the library.
    public static func scan(root: URL, library: Library) -> DeviceScan {
        let fm = FileManager.default
        let known = library.allFrameNames()
        let myWorks = fm.fileExists(atPath: root.appendingPathComponent("MyWorks").path) ? root.appendingPathComponent("MyWorks") : root
        var groups = [String: PendingSession]()
        var stacks = [URL]()
        let knownStacks = Set(library.allStacks().map { $0.fits.lastPathComponent })

        func consider(_ file: URL) {
            let name = file.lastPathComponent
            guard ["fit", "fits"].contains(file.pathExtension.lowercased()) else { return }
            if name.hasPrefix("Stacked_") {
                if !knownStacks.contains(name) { stacks.append(file) }
                return
            }
            guard let ln = SeestarNames.parseLight(name), let date = ln.date else { return }
            let night = Library.night(for: date)
            let exp = ln.exposure ?? 0, filter = ln.filter ?? "?"
            let id = Library.sessionID(target: ln.target, night: night, exposure: exp, filter: filter, mosaic: ln.isMosaic)
            var g = groups[id] ?? PendingSession(id: id, target: ln.target, night: night, exposure: exp, filter: filter,
                                                  isMosaic: ln.isMosaic, files: [], newFiles: [], bytes: 0, thumbnail: nil)
            g.files.append(file)
            if !known.contains(name) {
                g.newFiles.append(file)
                g.bytes += Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 16_600_000)
                if g.thumbnail == nil {
                    let t = file.deletingPathExtension().path + "_thn.jpg"
                    if fm.fileExists(atPath: t) { g.thumbnail = URL(fileURLWithPath: t) }
                }
            }
            groups[id] = g
        }

        let folders = (try? fm.contentsOfDirectory(at: myWorks, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        var looseFiles = [URL]()
        for f in folders {
            if (try? f.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                for file in (try? fm.contentsOfDirectory(at: f, includingPropertiesForKeys: nil)) ?? [] { consider(file) }
            } else { looseFiles.append(f) }
        }
        for f in looseFiles { consider(f) }

        // Dark library sits next to MyWorks on the device.
        var darks = [URL]()
        let haveDarks = Set(library.darks().map { $0.url.lastPathComponent })
        for d in [root.appendingPathComponent("darklibrary"), myWorks.deletingLastPathComponent().appendingPathComponent("darklibrary")] {
            if let e = fm.enumerator(at: d, includingPropertiesForKeys: nil) {
                for case let u as URL in e where u.pathExtension.lowercased() == "fit" && u.lastPathComponent.hasPrefix("MasterDark") {
                    if !haveDarks.contains(u.lastPathComponent) && !darks.contains(where: { $0.lastPathComponent == u.lastPathComponent }) { darks.append(u) }
                }
            }
        }
        let sessions = groups.values.filter { !$0.newFiles.isEmpty }
            .sorted { ($0.night, $0.target) > ($1.night, $1.target) }
        return DeviceScan(root: root, deviceName: root.lastPathComponent, sessions: sessions, seestarStacks: stacks, darks: darks)
    }

    /// Copy selected sessions (plus all new darks and Seestar stacks) into the library.
    public static func importScan(_ scan: DeviceScan, sessions selected: Set<String>, library: Library,
                                  cancel: CancelToken, progress: @escaping (ImportProgress) -> Void) throws -> Int {
        let fm = FileManager.default
        let chosen = scan.sessions.filter { selected.contains($0.id) }
        var jobs = [(URL, URL)]()     // (src, dst)
        for d in scan.darks {
            let exp = DarkInfo.from(d).map { "\(Int($0.exposure))s" } ?? "other"
            let dir = library.darksDir.appendingPathComponent(exp)
            jobs.append((d, dir.appendingPathComponent(d.lastPathComponent)))
        }
        var sessionFolders = [String: URL]()
        for s in chosen {
            let dir = library.targetsDir.appendingPathComponent(library.safeName(s.target))
                .appendingPathComponent(s.night + (s.isMosaic ? " mosaic" : ""))
            sessionFolders[s.id] = dir
            for f in s.newFiles {
                jobs.append((f, dir.appendingPathComponent(f.lastPathComponent)))
                let thn = URL(fileURLWithPath: f.deletingPathExtension().path + "_thn.jpg")
                if fm.fileExists(atPath: thn.path) { jobs.append((thn, dir.appendingPathComponent(thn.lastPathComponent))) }
            }
        }
        let stackTargets = scan.seestarStacks.map { u -> (URL, String) in
            var n = u.deletingPathExtension().lastPathComponent
            // Stacked_29_M 42_10.0s_IRCUT_20261107-233602  /  Stacked_107_mosaic_M 31_...
            let parts = n.components(separatedBy: "_")
            if parts.count >= 6 {
                var t = Array(parts[2..<(parts.count - 3)])
                if t.first == "mosaic" { t.removeFirst() }
                n = t.joined(separator: "_")
            }
            return (u, n)
        }
        for (u, t) in stackTargets {
            let dir = library.targetsDir.appendingPathComponent(library.safeName(t)).appendingPathComponent("Seestar stacks")
            jobs.append((u, dir.appendingPathComponent(u.lastPathComponent)))
            for ext in ["jpg", "_thn.jpg"] {
                let side = URL(fileURLWithPath: u.deletingPathExtension().path + (ext == "jpg" ? ".jpg" : ext))
                if fm.fileExists(atPath: side.path) { jobs.append((side, dir.appendingPathComponent(side.lastPathComponent))) }
            }
        }

        let total = jobs.reduce(Int64(0)) { $0 + Int64((try? $1.0.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        var copied: Int64 = 0
        let start = Date()
        var count = 0
        for (src, dst) in jobs {
            try cancel.check()
            try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !fm.fileExists(atPath: dst.path) {
                let tmp = dst.appendingPathExtension("part")
                try? fm.removeItem(at: tmp)
                try fm.copyItem(at: src, to: tmp)
                try fm.moveItem(at: tmp, to: dst)
            }
            copied += Int64((try? src.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            count += 1
            let el = max(0.001, Date().timeIntervalSince(start))
            progress(ImportProgress(fraction: total > 0 ? Double(copied) / Double(total) : 1,
                                    message: "Copying \(src.lastPathComponent)", bytesPerSecond: Double(copied) / el))
        }

        // Catalogue: read headers locally (fast) and register sessions and frames.
        progress(ImportProgress(fraction: 1, message: "Cataloguing…", bytesPerSecond: 0))
        var frameCount = 0
        for s in chosen {
            guard let dir = sessionFolders[s.id] else { continue }
            var ras = [Double](), decs = [Double]()
            var records = [FrameRecord]()
            for f in s.newFiles {
                let local = dir.appendingPathComponent(f.lastPathComponent)
                let h = try? FITS.readHeader(local)
                if let r = h?.ra, let d = h?.dec { ras.append(r); decs.append(d) }
                records.append(FrameRecord(path: local, name: f.lastPathComponent, session: s.id,
                                           date: h?.dateObs ?? SeestarNames.date(fromName: f.lastPathComponent),
                                           exposure: h?.exposure ?? s.exposure, temperature: h?.temperature,
                                           ra: h?.ra, dec: h?.dec, metrics: nil, excluded: false))
            }
            let ra = ras.isEmpty ? nil : circularMeanDegrees(ras)
            let dec = decs.isEmpty ? nil : decs.reduce(0, +) / Double(decs.count)
            try library.db.transaction {
                try library.upsertSession(SessionRecord(id: s.id, target: s.target, night: s.night, exposure: s.exposure, filter: s.filter,
                                                        isMosaic: s.isMosaic, frameCount: 0, totalExposure: 0, start: nil, end: nil,
                                                        folder: dir, ra: ra, dec: dec))
                for r in records { try library.upsertFrame(r) }
            }
            frameCount += records.count
        }
        for (u, t) in stackTargets {
            let dir = library.targetsDir.appendingPathComponent(library.safeName(t)).appendingPathComponent("Seestar stacks")
            let local = dir.appendingPathComponent(u.lastPathComponent)
            try? library.registerSeestarStack(local, target: t)
        }
        return frameCount
    }

    static func circularMeanDegrees(_ v: [Double]) -> Double {
        let s = v.reduce(0) { $0 + sin($1 * .pi / 180) }, c = v.reduce(0) { $0 + cos($1 * .pi / 180) }
        var m = atan2(s, c) * 180 / .pi
        if m < 0 { m += 360 }
        return m
    }
}

extension Library {
    /// Register a Seestar-produced stack (with its JPEG preview) in the library.
    public func registerSeestarStack(_ fits: URL, target: String) throws {
        let h = try FITS.readHeader(fits)
        let jpg = URL(fileURLWithPath: fits.deletingPathExtension().path + ".jpg")
        let id = "seestar:" + fits.lastPathComponent
        let rec = StackRecord(id: id, target: target, title: "Seestar stack · \(h.int("STACKCNT") ?? 0) frames",
                              kind: .seestar, created: h.dateObs ?? Date(), frameCount: h.int("STACKCNT") ?? 0,
                              totalExposure: h.double("TOTALEXP") ?? 0, folder: fits.deletingLastPathComponent(), fits: fits,
                              preview: FileManager.default.fileExists(atPath: jpg.path) ? jpg : nil, fwhm: nil, sessions: [],
                              notes: nil, ra: h.double("CRVAL1") ?? h.ra, dec: h.double("CRVAL2") ?? h.dec, drizzle: 1)
        try saveStack(rec)
    }
}
