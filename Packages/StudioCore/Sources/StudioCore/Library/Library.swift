import Foundation

public struct TargetSummary: Identifiable, Hashable, Sendable {
    public var id: String { name }
    public var name: String
    public var ra: Double?
    public var dec: Double?
    public var sessionCount: Int
    public var frameCount: Int
    public var totalExposure: Double
    public var firstNight: String?
    public var lastNight: String?
    public var filters: [String]
    public var hasMosaic: Bool
    public var heroPreview: URL?
    public var stackCount: Int
}

public struct SessionRecord: Identifiable, Hashable, Sendable, Codable {
    public var id: String
    public var target: String
    public var night: String
    public var exposure: Double
    public var filter: String
    public var isMosaic: Bool
    public var frameCount: Int
    public var totalExposure: Double
    public var start: Date?
    public var end: Date?
    public var folder: URL
    public var ra: Double?
    public var dec: Double?
}

public struct FrameRecord: Identifiable, Hashable, Sendable, Codable {
    public var id: String { path.path }
    public var path: URL
    public var name: String
    public var session: String
    public var date: Date?
    public var exposure: Double
    public var temperature: Double?
    public var ra: Double?
    public var dec: Double?
    public var metrics: FrameMetrics?
    public var excluded: Bool
    public var thumbnail: URL? {
        let t = path.deletingPathExtension().path + "_thn.jpg"
        return FileManager.default.fileExists(atPath: t) ? URL(fileURLWithPath: t) : nil
    }
}

public enum StackKind: String, Codable, Sendable { case stack, mosaic, seestar }

public struct StackRecord: Identifiable, Hashable, Sendable, Codable {
    public var id: String
    public var target: String
    public var title: String
    public var kind: StackKind
    public var created: Date
    public var frameCount: Int
    public var totalExposure: Double
    public var folder: URL
    public var fits: URL
    public var preview: URL?
    public var fwhm: Double?
    public var sessions: [String]
    public var notes: String?
    public var ra: Double?
    public var dec: Double?
    public var drizzle: Int
}

/// The on-disk library: imported subs, darks, stacks, and a SQLite catalogue.
public final class Library: @unchecked Sendable {
    public let root: URL
    let db: SQLiteDB

    public var targetsDir: URL { root.appendingPathComponent("Targets") }
    public var darksDir: URL { root.appendingPathComponent("Darks") }
    public var flatsDir: URL { root.appendingPathComponent("Flats") }
    public var stacksDir: URL { root.appendingPathComponent("Stacks") }
    public var cacheDir: URL { root.appendingPathComponent(".cache") }

    public static var defaultRoot: URL {
        FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask)[0].appendingPathComponent("SeestarStudio Library")
    }

    public init(root: URL = Library.defaultRoot) throws {
        self.root = root
        let fm = FileManager.default
        for d in [root, root.appendingPathComponent("Targets"), root.appendingPathComponent("Darks"),
                  root.appendingPathComponent("Stacks"), root.appendingPathComponent(".cache")] {
            try fm.createDirectory(at: d, withIntermediateDirectories: true)
        }
        db = try SQLiteDB(path: root.appendingPathComponent("library.sqlite").path)
        try db.exec("""
        CREATE TABLE IF NOT EXISTS sessions(id TEXT PRIMARY KEY, target TEXT, night TEXT, exposure REAL, filter TEXT,
            mosaic INTEGER, folder TEXT, ra REAL, dec REAL);
        CREATE TABLE IF NOT EXISTS frames(path TEXT PRIMARY KEY, name TEXT, session TEXT, date REAL, exposure REAL,
            temperature REAL, ra REAL, dec REAL, metrics TEXT, excluded INTEGER DEFAULT 0);
        CREATE INDEX IF NOT EXISTS frames_session ON frames(session);
        CREATE TABLE IF NOT EXISTS stacks(id TEXT PRIMARY KEY, target TEXT, json TEXT, created REAL);
        CREATE TABLE IF NOT EXISTS targets(name TEXT PRIMARY KEY, ra REAL, dec REAL, hero TEXT);
        """)
    }

    // MARK: Nights

    public static func night(for date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        f.timeZone = .current
        return f.string(from: date.addingTimeInterval(-12 * 3600))
    }

    public static func sessionID(target: String, night: String, exposure: Double, filter: String, mosaic: Bool) -> String {
        "\(target)|\(night)|\(String(format: "%.1f", exposure))|\(filter)|\(mosaic ? "M" : "S")"
    }

    // MARK: Queries

    public func targets() -> [TargetSummary] {
        let rows = (try? db.query("""
            SELECT s.target AS target, COUNT(DISTINCT s.id) AS sessions, COUNT(f.path) AS frames,
                   SUM(f.exposure) AS total, MIN(s.night) AS first, MAX(s.night) AS last,
                   GROUP_CONCAT(DISTINCT s.filter) AS filters, MAX(s.mosaic) AS mosaic, AVG(s.ra) AS ra, AVG(s.dec) AS dec
            FROM sessions s LEFT JOIN frames f ON f.session = s.id GROUP BY s.target
            """)) ?? []
        let stacks = allStacks()
        var out = rows.map { r -> TargetSummary in
            let name = r.string("target") ?? "?"
            let mine = stacks.filter { $0.target == name }
            let hero = (mine.first { $0.kind != .seestar } ?? mine.first)?.preview
            return TargetSummary(name: name, ra: r.double("ra"), dec: r.double("dec"), sessionCount: r.int("sessions") ?? 0,
                                 frameCount: r.int("frames") ?? 0, totalExposure: r.double("total") ?? 0,
                                 firstNight: r.string("first"), lastNight: r.string("last"),
                                 filters: (r.string("filters") ?? "").split(separator: ",").map(String.init),
                                 hasMosaic: r.bool("mosaic"), heroPreview: hero, stackCount: mine.count)
        }
        // Targets that only have Seestar stacks.
        for name in Set(stacks.map { $0.target }) where !out.contains(where: { $0.name == name }) {
            let mine = stacks.filter { $0.target == name }
            out.append(TargetSummary(name: name, ra: mine.first?.ra, dec: mine.first?.dec, sessionCount: 0, frameCount: 0,
                                     totalExposure: 0, firstNight: nil, lastNight: nil, filters: [], hasMosaic: mine.contains { $0.kind == .mosaic },
                                     heroPreview: mine.first?.preview, stackCount: mine.count))
        }
        return out.sorted { a, b in
            let la: String = a.lastNight ?? "", lb: String = b.lastNight ?? ""
            if la != lb { return la > lb }
            return a.name < b.name
        }
    }

    public func sessions(target: String? = nil) -> [SessionRecord] {
        let sql = """
            SELECT s.*, COUNT(f.path) AS n, SUM(f.exposure) AS total, MIN(f.date) AS start, MAX(f.date) AS end
            FROM sessions s LEFT JOIN frames f ON f.session = s.id
            \(target == nil ? "" : "WHERE s.target = ?") GROUP BY s.id ORDER BY s.night DESC, s.exposure
            """
        let rows = (target == nil ? try? db.query(sql) : try? db.query(sql, target!)) ?? []
        return rows.map { (r: SQLiteDB.Row) -> SessionRecord in
            SessionRecord(id: r.string("id")!, target: r.string("target") ?? "", night: r.string("night") ?? "",
                          exposure: r.double("exposure") ?? 0, filter: r.string("filter") ?? "", isMosaic: r.bool("mosaic"),
                          frameCount: r.int("n") ?? 0, totalExposure: r.double("total") ?? 0,
                          start: r.date("start"), end: r.date("end"), folder: URL(fileURLWithPath: r.string("folder") ?? "/"),
                          ra: r.double("ra"), dec: r.double("dec"))
        }
    }

    public func frames(session: String) -> [FrameRecord] {
        let rows = (try? db.query("SELECT * FROM frames WHERE session = ? ORDER BY date, name", session)) ?? []
        return rows.map(frame(from:))
    }

    func frame(from r: SQLiteDB.Row) -> FrameRecord {
        var m: FrameMetrics? = nil
        if let s = r.string("metrics"), let d = s.data(using: .utf8) { m = try? JSONDecoder().decode(FrameMetrics.self, from: d) }
        return FrameRecord(path: URL(fileURLWithPath: r.string("path")!), name: r.string("name") ?? "", session: r.string("session") ?? "",
                           date: r.date("date"), exposure: r.double("exposure") ?? 0, temperature: r.double("temperature"),
                           ra: r.double("ra"), dec: r.double("dec"), metrics: m, excluded: r.bool("excluded"))
    }

    public func hasFrame(named name: String) -> Bool {
        ((try? db.query("SELECT 1 FROM frames WHERE name = ? LIMIT 1", name))?.isEmpty == false)
    }

    public func allFrameNames() -> Set<String> {
        Set(((try? db.query("SELECT name FROM frames")) ?? []).compactMap { $0.string("name") })
    }

    // MARK: Mutations

    public func upsertSession(_ s: SessionRecord) throws {
        try db.run("""
            INSERT INTO sessions(id, target, night, exposure, filter, mosaic, folder, ra, dec) VALUES (?,?,?,?,?,?,?,?,?)
            ON CONFLICT(id) DO UPDATE SET folder = excluded.folder, ra = COALESCE(excluded.ra, sessions.ra), dec = COALESCE(excluded.dec, sessions.dec)
            """, s.id, s.target, s.night, s.exposure, s.filter, s.isMosaic, s.folder.path, s.ra, s.dec)
    }

    public func upsertFrame(_ f: FrameRecord) throws {
        let m = f.metrics.flatMap { try? JSONEncoder().encode($0) }.flatMap { String(data: $0, encoding: .utf8) }
        try db.run("""
            INSERT INTO frames(path, name, session, date, exposure, temperature, ra, dec, metrics, excluded) VALUES (?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT(path) DO UPDATE SET date = excluded.date, temperature = excluded.temperature, ra = excluded.ra,
                dec = excluded.dec, metrics = COALESCE(excluded.metrics, frames.metrics)
            """, f.path.path, f.name, f.session, f.date, f.exposure, f.temperature, f.ra, f.dec, m, f.excluded)
    }

    public func setMetrics(_ m: FrameMetrics, for path: URL) {
        let s = (try? JSONEncoder().encode(m)).flatMap { String(data: $0, encoding: .utf8) }
        _ = try? db.run("UPDATE frames SET metrics = ? WHERE path = ?", s, path.path)
    }

    public func setExcluded(_ excluded: Bool, path: URL) {
        _ = try? db.run("UPDATE frames SET excluded = ? WHERE path = ?", excluded, path.path)
    }

    public func deleteSession(_ id: String, deleteFiles: Bool) {
        if deleteFiles {
            for f in frames(session: id) {
                try? FileManager.default.removeItem(at: f.path)
                if let t = f.thumbnail { try? FileManager.default.removeItem(at: t) }
            }
        }
        _ = try? db.run("DELETE FROM frames WHERE session = ?", id)
        _ = try? db.run("DELETE FROM sessions WHERE id = ?", id)
    }

    // MARK: Stacks

    public func allStacks() -> [StackRecord] {
        let rows = (try? db.query("SELECT json FROM stacks ORDER BY created DESC")) ?? []
        let dec = JSONDecoder()
        return rows.compactMap { r in r.string("json").flatMap { $0.data(using: .utf8) }.flatMap { try? dec.decode(StackRecord.self, from: $0) } }
            .filter { FileManager.default.fileExists(atPath: $0.fits.path) }
    }

    public func stacks(target: String) -> [StackRecord] { allStacks().filter { $0.target == target } }

    public func saveStack(_ s: StackRecord) throws {
        let json = String(data: try JSONEncoder().encode(s), encoding: .utf8)!
        try db.run("INSERT INTO stacks(id, target, json, created) VALUES (?,?,?,?) ON CONFLICT(id) DO UPDATE SET json = excluded.json, target = excluded.target",
                   s.id, s.target, json, s.created)
    }

    /// Remove a stack from the library. A stack this app made goes to the Trash with its folder (master,
    /// edits, previews), and its target's stack folder goes too once it's empty. A Seestar stack is the
    /// scope's own file and stays where it is. Source frames are never touched.
    public func deleteStack(_ s: StackRecord) {
        let fm = FileManager.default
        if s.kind != .seestar, s.folder.path.hasPrefix(stacksDir.path) {
            if (try? fm.trashItem(at: s.folder, resultingItemURL: nil)) == nil { try? fm.removeItem(at: s.folder) }
            let parent = s.folder.deletingLastPathComponent()
            if parent != stacksDir, let rest = try? fm.contentsOfDirectory(atPath: parent.path),
               rest.allSatisfy({ $0.hasPrefix(".") }) { try? fm.removeItem(at: parent) }
        }
        _ = try? db.run("DELETE FROM stacks WHERE id = ?", s.id)
    }

    /// Bytes a stack's folder takes on disk (0 for Seestar stacks, which deleting leaves in place).
    public func diskSize(_ s: StackRecord) -> Int64 {
        guard s.kind != .seestar, let e = FileManager.default.enumerator(at: s.folder, includingPropertiesForKeys: [.totalFileAllocatedSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let u as URL in e { total += Int64((try? u.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?.totalFileAllocatedSize ?? 0) }
        return total
    }

    public func newStackFolder(target: String) -> (id: String, folder: URL) {
        let id = UUID().uuidString
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let folder = stacksDir.appendingPathComponent(safeName(target)).appendingPathComponent(f.string(from: Date()))
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return (id, folder)
    }

    public func darks() -> [DarkInfo] { DarkLibrary.scan(darksDir) }
    public func flats() -> [FlatInfo] { FlatLibrary.scan(flatsDir) }

    public func safeName(_ s: String) -> String {
        s.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
    }

    /// Storage used by the library (bytes).
    public func diskUsage() -> Int64 {
        var total: Int64 = 0
        if let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.fileSizeKey]) {
            for case let u as URL in e { total += Int64((try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        }
        return total
    }
}
