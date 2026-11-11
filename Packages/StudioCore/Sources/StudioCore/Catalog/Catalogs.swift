import Foundation

public struct CatalogStar: Hashable, Sendable {
    public var ra: Double, dec: Double
    public var vt: Double, bt: Double
    public var hip: Int
    /// Johnson B−V from Tycho BT−VT (ESA 1997 approximation).
    public var bv: Double { 0.85 * (bt - vt) }
    public var v: Double { vt - 0.09 * (bt - vt) }
}

public struct DeepSkyObject: Codable, Hashable, Sendable, Identifiable {
    public var n: String          // NGC 1976
    public var t: String          // type code (G, Neb, OCl, GCl, PN, HII, SNR, ...)
    public var ra: Double
    public var de: Double
    public var a: Double?         // major axis, arcmin
    public var b: Double?
    public var pa: Double?
    public var m: Double?         // magnitude
    public var M: Int?            // Messier number
    public var c: String?         // common name
    public var id: String { n }

    public var displayName: String {
        if let M { return "M\(M)" }
        return n
    }
    public var label: String {
        var s = displayName
        if let M, !n.isEmpty { s = "M\(M)" + (n.hasPrefix("M") ? "" : " · \(n)") }
        if let c { s += " — \(c)" }
        return s
    }
    public var typeName: String {
        switch t {
        case "G", "GPair", "GTrpl", "GGroup": return "Galaxy"
        case "OCl": return "Open cluster"
        case "GCl": return "Globular cluster"
        case "PN": return "Planetary nebula"
        case "HII": return "Emission nebula"
        case "EmN": return "Emission nebula"
        case "RfN": return "Reflection nebula"
        case "Neb": return "Nebula"
        case "SNR": return "Supernova remnant"
        case "DrkN": return "Dark nebula"
        case "Cl+N": return "Cluster + nebula"
        case "*Ass": return "Stellar association"
        default: return t
        }
    }
    public var coord: SkyCoord { SkyCoord(ra: ra, dec: de) }
}

public struct ConstellationLines: Codable, Sendable { public var id: String; public var l: [[[Double]]] }
public struct ConstellationName: Codable, Sendable { public var id: String; public var name: String; public var c: [Double] }

/// Bundled catalogues (Tycho-2, OpenNGC, constellations).
public final class Catalogs: @unchecked Sendable {
    public static let shared = Catalogs()

    private var tycho: Data?
    private var tychoCount = 0
    private lazy var tychoDecs: [Float] = loadTychoDecs()
    public private(set) lazy var deepSky: [DeepSkyObject] = load("deepsky", [DeepSkyObject].self) ?? []
    public private(set) lazy var constellationLines: [ConstellationLines] = load("constellations.lines.min", [ConstellationLines].self) ?? []
    public private(set) lazy var constellationNames: [ConstellationName] = load("constellations.min", [ConstellationName].self) ?? []
    public private(set) lazy var starNames: [Int: String] = {
        let d = load("starnames.min", [String: String].self) ?? [:]
        return Dictionary(uniqueKeysWithValues: d.compactMap { k, v in Int(k).map { ($0, v) } })
    }()
    public private(set) lazy var brightStars: [CatalogStar] = stars(maxMagnitude: 6.5)

    private init() {
        if let u = Bundle.module.url(forResource: "tycho2", withExtension: "bin", subdirectory: "Resources"),
           let d = try? Data(contentsOf: u, options: .alwaysMapped), d.count > 8 {
            tycho = d
            tychoCount = Int(d.withUnsafeBytes { $0.load(fromByteOffset: 4, as: UInt32.self) })
        }
    }

    public var hasStarCatalog: Bool { tychoCount > 0 }

    private func load<T: Decodable>(_ name: String, _ t: T.Type) -> T? {
        guard let u = Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Resources"), let d = try? Data(contentsOf: u) else { return nil }
        return try? JSONDecoder().decode(T.self, from: d)
    }

    // Record layout: ra f32, dec f32, vt i16, bt i16, hip i32 = 16 bytes
    private static let rec = 16

    private func loadTychoDecs() -> [Float] {
        guard let d = tycho else { return [] }
        return d.withUnsafeBytes { raw in
            (0..<tychoCount).map { raw.load(fromByteOffset: 8 + $0 * Catalogs.rec + 4, as: Float.self) }
        }
    }

    private func star(_ raw: UnsafeRawBufferPointer, _ i: Int) -> CatalogStar {
        let o = 8 + i * Catalogs.rec
        return CatalogStar(ra: Double(raw.load(fromByteOffset: o, as: Float.self)),
                           dec: Double(raw.load(fromByteOffset: o + 4, as: Float.self)),
                           vt: Double(raw.load(fromByteOffset: o + 8, as: Int16.self)) / 1000,
                           bt: Double(raw.load(fromByteOffset: o + 10, as: Int16.self)) / 1000,
                           hip: Int(raw.load(fromByteOffset: o + 12, as: Int32.self)))
    }

    /// Stars within `radius` degrees of `center`, brightest first.
    public func stars(near center: SkyCoord, radius: Double, maxMagnitude: Double = 20, limit: Int = .max) -> [CatalogStar] {
        guard let d = tycho else { return [] }
        let decs = tychoDecs
        let lo = Float(center.dec - radius), hi = Float(center.dec + radius)
        var a = 0, b = decs.count
        while a < b { let m = (a + b) / 2; if decs[m] < lo { a = m + 1 } else { b = m } }
        var out = [CatalogStar]()
        d.withUnsafeBytes { raw in
            var i = a
            while i < decs.count && decs[i] <= hi {
                let s = star(raw, i)
                if s.vt <= maxMagnitude && center.separation(SkyCoord(ra: s.ra, dec: s.dec)) <= radius { out.append(s) }
                i += 1
            }
        }
        out.sort { $0.vt < $1.vt }
        return out.count > limit ? Array(out.prefix(limit)) : out
    }

    /// All stars brighter than a magnitude (used for the atlas).
    public func stars(maxMagnitude: Double) -> [CatalogStar] {
        guard let d = tycho else { return [] }
        var out = [CatalogStar]()
        d.withUnsafeBytes { raw in
            for i in 0..<tychoCount {
                let o = 8 + i * Catalogs.rec
                if Double(raw.load(fromByteOffset: o + 8, as: Int16.self)) / 1000 <= maxMagnitude { out.append(star(raw, i)) }
            }
        }
        return out.sorted { $0.vt < $1.vt }
    }

    public func deepSky(near c: SkyCoord, radius: Double) -> [DeepSkyObject] {
        deepSky.filter { abs($0.de - c.dec) <= radius && c.separation($0.coord) <= radius }
    }

    /// Resolve a target name like "M 42", "NGC 7000", "IC 434" to a catalogue entry.
    public func resolve(_ name: String) -> DeepSkyObject? {
        let s = name.uppercased().replacingOccurrences(of: " ", with: "")
        if s.hasPrefix("M"), let n = Int(s.dropFirst()) { return deepSky.first { $0.M == n } }
        let norm = { (x: String) in x.uppercased().replacingOccurrences(of: " ", with: "") }
        if let o = deepSky.first(where: { norm($0.n) == s }) { return o }
        // "NGC 281W" → NGC 281
        let digits = s.prefix { !$0.isNumber } + s.drop { !$0.isNumber }.prefix { $0.isNumber }
        if let o = deepSky.first(where: { norm($0.n) == String(digits) }) { return o }
        return deepSky.first { ($0.c ?? "").uppercased().replacingOccurrences(of: " ", with: "").contains(s) && s.count > 3 }
    }
}
