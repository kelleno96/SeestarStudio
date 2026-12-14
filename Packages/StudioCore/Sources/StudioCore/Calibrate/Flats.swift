import Foundation

/// A master flat in the library: the scope's own light falloff, dust shadows and sensor response for one
/// filter, as a raw Bayer mosaic normalised to 1 per colour site. Lights are divided by it after the dark
/// is subtracted and before debayering — the correction the Seestar applies to the frames its own app saves,
/// but not to the raw frames it hands out over Alpaca.
public struct FlatInfo: Codable, Hashable, Sendable, Identifiable {
    public var url: URL
    public var filter: String          // "LP", "IRCUT"
    public var date: Date
    public var exposure: Double
    public var frames: Int
    public var focus: Int?
    public var id: URL { url }

    public init(url: URL, filter: String, date: Date, exposure: Double, frames: Int, focus: Int?) {
        self.url = url; self.filter = filter; self.date = date; self.exposure = exposure; self.frames = frames; self.focus = focus
    }
}

public enum FlatLibrary {
    /// "IR" (the wheel's name) and "IRCUT" (the frame header's) are the same filter.
    public static func normalise(_ filter: String?) -> String {
        let f = (filter ?? "").trimmingCharacters(in: .whitespaces).uppercased()
        return f == "IR" ? "IRCUT" : f
    }

    public static func scan(_ dir: URL) -> [FlatInfo] {
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return [] }
        return files.filter { $0.lastPathComponent.hasPrefix("MasterFlat_") && ["fit", "fits"].contains($0.pathExtension.lowercased()) }
            .compactMap { u -> FlatInfo? in
                guard let h = try? FITS.readHeader(u) else { return nil }
                let date = h.dateObs ?? (try? u.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                return FlatInfo(url: u, filter: normalise(h.string("FILTER")), date: date, exposure: h.exposure ?? 0,
                                frames: h.int("STACKCNT") ?? 0, focus: h.int("FOCUSPOS"))
            }
            .sorted { $0.date > $1.date }
    }

    /// The flat for a light: same filter; the newest one taken before the light if there is one (the optics
    /// and dust as they were that night), else the oldest one after it.
    public static func best(filter: String?, date: Date?, in flats: [FlatInfo]) -> FlatInfo? {
        let f = normalise(filter)
        let same = flats.filter { $0.filter == f }
        guard let d = date else { return same.max { $0.date < $1.date } }
        return same.filter { $0.date <= d }.max { $0.date < $1.date } ?? same.min { $0.date < $1.date }
    }
}

public struct MasterFlat: Sendable {
    public let info: FlatInfo
    public let image: Image            // CFA, 1.0 = typical response for its colour site

    public init(info: FlatInfo, image: Image) { self.info = info; self.image = image }

    public init(info: FlatInfo) throws {
        let (img, _) = try FITS.read(info.url)
        self.info = info
        self.image = img
    }

    /// Divide a dark-subtracted CFA frame by the flat. Frames of another size are left alone.
    public func apply(to cfa: inout Image) -> Bool {
        guard cfa.width == image.width, cfa.height == image.height, cfa.channels == 1 else { return false }
        let w = cfa.width
        cfa.data.withUnsafeMutableBufferPointer { o in
            image.data.withUnsafeBufferPointer { f in
                parallelRows(cfa.height) { y in
                    for i in (y * w)..<(y * w + w) { o[i] /= max(f[i], 0.05) }
                }
            }
        }
        return true
    }

    /// Build a master flat from the mean flat and mean dark flat (both raw CFA, 0…1): subtract, then
    /// normalise each of the four Bayer sites to a median of 1, so the flat corrects shape without
    /// changing colour balance.
    public static func make(flat: [Float], dark: [Float], width w: Int, height h: Int) -> Image {
        var out = [Float](repeating: 1, count: w * h)
        for i in 0..<(w * h) { out[i] = flat[i] - dark[i] }
        for sy in 0..<2 { for sx in 0..<2 {
            var v = [Float](); v.reserveCapacity(w * h / 16)
            for y in stride(from: sy + h / 8 * 2, to: h - h / 8 * 2, by: 4) {
                for x in stride(from: sx + w / 8 * 2, to: w - w / 8 * 2, by: 4) { v.append(out[y * w + x]) }
            }
            let m = max(1e-6, Stats.median(v))
            for y in stride(from: sy, to: h, by: 2) { for x in stride(from: sx, to: w, by: 2) { out[y * w + x] /= m } }
        } }
        for i in out.indices where !out[i].isFinite || out[i] < 0.05 { out[i] = 1 }
        return Image(width: w, height: h, channels: 1, data: out)
    }
}
