import Foundation

/// An ordered FITS header.
public struct FITSHeader: Sendable, Codable, Hashable {
    public struct Card: Sendable, Codable, Hashable {
        public var key: String
        public var value: String      // raw value text ('' stripped for strings)
        public var comment: String
        public var isString: Bool
    }
    public var cards: [Card] = []

    public init() {}

    public subscript(key: String) -> String? {
        get { cards.first(where: { $0.key == key })?.value }
    }
    public func double(_ k: String) -> Double? {
        guard let v = self[k] else { return nil }
        return Double(v.replacingOccurrences(of: "D", with: "E"))
    }
    public func int(_ k: String) -> Int? { double(k).map { Int($0) } }
    public func string(_ k: String) -> String? { self[k]?.trimmingCharacters(in: .whitespaces) }
    public func has(_ k: String) -> Bool { cards.contains { $0.key == k } }

    public mutating func set(_ key: String, _ value: String, comment: String = "", isString: Bool = false) {
        let card = Card(key: key, value: value, comment: comment, isString: isString)
        if let i = cards.firstIndex(where: { $0.key == key }) { cards[i] = card } else { cards.append(card) }
    }
    public mutating func set(_ key: String, _ value: Double, comment: String = "") {
        set(key, formatDouble(value), comment: comment)
    }
    public mutating func set(_ key: String, _ value: Int, comment: String = "") {
        set(key, String(value), comment: comment)
    }
    public mutating func setString(_ key: String, _ value: String, comment: String = "") {
        set(key, value, comment: comment, isString: true)
    }
    public mutating func remove(_ key: String) { cards.removeAll { $0.key == key } }

    private func formatDouble(_ v: Double) -> String {
        if v == v.rounded() && abs(v) < 1e15 { return String(format: "%.1f", v) }
        return String(format: "%.12G", v)
    }

    // Convenience accessors for Seestar keywords.
    public var exposure: Double? { double("EXPTIME") ?? double("EXPOSURE") }
    public var temperature: Double? { double("CCD-TEMP") }
    public var filter: String? { string("FILTER") }
    public var object: String? { string("OBJECT") }
    public var bayerPattern: String? { string("BAYERPAT") }
    public var ra: Double? { double("RA") }
    public var dec: Double? { double("DEC") }
    public var gain: Double? { double("GAIN") }
    public var imageType: String? { string("IMAGETYP") }
    public var dateObs: Date? { string("DATE-OBS").flatMap(FITSHeader.parseDate) }

    public static func parseDate(_ s: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        for fmt in ["yyyy-MM-dd'T'HH:mm:ss.SSSSSS", "yyyy-MM-dd'T'HH:mm:ss.SSS", "yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd"] {
            f.dateFormat = fmt
            if let d = f.date(from: s) { return d }
        }
        // Fractional seconds with arbitrary precision.
        if let dot = s.firstIndex(of: ".") {
            f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
            if let d = f.date(from: String(s[..<dot])), let frac = Double("0" + s[dot...]) { return d.addingTimeInterval(frac) }
        }
        return nil
    }
}

public enum FITSError: Error, LocalizedError {
    case notFITS(String), unsupported(String), truncated(String)
    public var errorDescription: String? {
        switch self {
        case .notFITS(let p): return "Not a FITS file: \(p)"
        case .unsupported(let m): return "Unsupported FITS: \(m)"
        case .truncated(let p): return "FITS file is truncated: \(p)"
        }
    }
}

public enum FITS {
    static let block = 2880

    /// Parse a header from the start of `bytes`. Returns the header and the byte offset of the data.
    static func parseHeader(_ bytes: UnsafeRawBufferPointer, path: String) throws -> (FITSHeader, Int) {
        var h = FITSHeader()
        var off = 0
        guard bytes.count >= block, String(decoding: bytes[0..<6], as: UTF8.self) == "SIMPLE" else { throw FITSError.notFITS(path) }
        var done = false
        while !done {
            guard off + block <= bytes.count else { throw FITSError.truncated(path) }
            for i in 0..<36 {
                let s = off + i * 80
                let line = String(decoding: bytes[s..<(s + 80)], as: UTF8.self)
                let key = String(line.prefix(8)).trimmingCharacters(in: .whitespaces)
                if key == "END" { done = true; break }
                if key.isEmpty { continue }
                if key == "COMMENT" || key == "HISTORY" {
                    h.cards.append(.init(key: key, value: "", comment: String(line.dropFirst(8)).trimmingCharacters(in: .whitespaces), isString: false))
                    continue
                }
                guard line.dropFirst(8).hasPrefix("= ") else { continue }
                let rest = String(line.dropFirst(10))
                var value = "", comment = "", isString = false
                if let q = rest.firstIndex(of: "'") {
                    // String value with '' escapes.
                    isString = true
                    var i2 = rest.index(after: q)
                    var out = ""
                    while i2 < rest.endIndex {
                        let ch = rest[i2]
                        if ch == "'" {
                            let n = rest.index(after: i2)
                            if n < rest.endIndex && rest[n] == "'" { out.append("'"); i2 = rest.index(after: n); continue }
                            i2 = n; break
                        }
                        out.append(ch); i2 = rest.index(after: i2)
                    }
                    value = out.trimmingCharacters(in: .whitespaces)
                    if let slash = rest[i2...].firstIndex(of: "/") { comment = String(rest[rest.index(after: slash)...]).trimmingCharacters(in: .whitespaces) }
                } else if let slash = rest.firstIndex(of: "/") {
                    value = String(rest[..<slash]).trimmingCharacters(in: .whitespaces)
                    comment = String(rest[rest.index(after: slash)...]).trimmingCharacters(in: .whitespaces)
                } else {
                    value = rest.trimmingCharacters(in: .whitespaces)
                }
                h.cards.append(.init(key: key, value: value, comment: comment, isString: isString))
            }
            off += block
        }
        return (h, off)
    }

    /// Read only the header (fast; reads the first few blocks).
    public static func readHeader(_ url: URL) throws -> FITSHeader {
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        var buf = Data()
        while true {
            guard let chunk = try fh.read(upToCount: block * 4), !chunk.isEmpty else { break }
            buf.append(chunk)
            if let (h, _) = try? buf.withUnsafeBytes({ try parseHeader($0, path: url.path) }) { return h }
            if buf.count > block * 400 { break }
        }
        return try buf.withUnsafeBytes { try parseHeader($0, path: url.path).0 }
    }

    /// Read a FITS primary image. Integers are scaled to 0...1 (uint16 → /65535); floats are kept as-is.
    /// Mono → 1 channel, NAXIS3=3 → 3 channels. Rows are in file order (row 0 = FITS y=1).
    public static func read(_ url: URL) throws -> (Image, FITSHeader) {
        let data = try Data(contentsOf: url, options: .alwaysMapped)
        return try data.withUnsafeBytes { raw -> (Image, FITSHeader) in
            let (h, off) = try parseHeader(raw, path: url.path)
            guard let bitpix = h.int("BITPIX"), let naxis = h.int("NAXIS"), naxis >= 2,
                  let w = h.int("NAXIS1"), let hgt = h.int("NAXIS2") else { throw FITSError.unsupported("missing NAXIS") }
            let ch = naxis >= 3 ? (h.int("NAXIS3") ?? 1) : 1
            guard ch == 1 || ch == 3 else { throw FITSError.unsupported("\(ch) planes") }
            let n = w * hgt * ch
            let bpp = abs(bitpix) / 8
            guard off + n * bpp <= raw.count else { throw FITSError.truncated(url.path) }
            let bzero = h.double("BZERO") ?? 0, bscale = h.double("BSCALE") ?? 1
            var out = [Float](repeating: 0, count: n)
            let src = raw.baseAddress!.advanced(by: off)
            out.withUnsafeMutableBufferPointer { o in
                let chunks = 64
                DispatchQueue.concurrentPerform(iterations: chunks) { k in
                    let a = n * k / chunks, b = n * (k + 1) / chunks
                    switch bitpix {
                    case 16:
                        let isU16 = bzero == 32768 && bscale == 1
                        let p = src.assumingMemoryBound(to: UInt16.self)
                        if isU16 {
                            for i in a..<b { o[i] = Float(UInt16(bigEndian: p[i]) ^ 0x8000) * (1 / 65535) }
                        } else {
                            for i in a..<b {
                                let v = Double(Int16(bitPattern: UInt16(bigEndian: p[i]))) * bscale + bzero
                                o[i] = Float(v / 65535)
                            }
                        }
                    case 8:
                        let p = src.assumingMemoryBound(to: UInt8.self)
                        for i in a..<b { o[i] = Float(Double(p[i]) * bscale + bzero) / 255 }
                    case 32:
                        let p = src.assumingMemoryBound(to: UInt32.self)
                        for i in a..<b { o[i] = Float((Double(Int32(bitPattern: UInt32(bigEndian: p[i]))) * bscale + bzero) / 4294967295.0) }
                    case -32:
                        let p = src.assumingMemoryBound(to: UInt32.self)
                        for i in a..<b {
                            let v = Float(bitPattern: UInt32(bigEndian: p[i]))
                            o[i] = Float(Double(v) * bscale + bzero)
                        }
                    case -64:
                        let p = src.assumingMemoryBound(to: UInt64.self)
                        for i in a..<b { o[i] = Float(Double(bitPattern: UInt64(bigEndian: p[i])) * bscale + bzero) }
                    default: break
                    }
                }
            }
            if ![16, 8, 32, -32, -64].contains(bitpix) { throw FITSError.unsupported("BITPIX \(bitpix)") }
            return (Image(width: w, height: hgt, channels: ch, data: out), h)
        }
    }

    public enum Depth { case float32, uint16 }

    /// Write an image as FITS. `header` keywords (other than structural ones) are copied.
    public static func write(_ img: Image, header: FITSHeader = FITSHeader(), to url: URL, depth: Depth = .float32) throws {
        var h = FITSHeader()
        h.set("SIMPLE", "T", comment: "conforms to FITS standard")
        h.set("BITPIX", depth == .float32 ? -32 : 16, comment: "bits per data value")
        h.set("NAXIS", img.channels == 1 ? 2 : 3)
        h.set("NAXIS1", img.width)
        h.set("NAXIS2", img.height)
        if img.channels > 1 { h.set("NAXIS3", img.channels) }
        if depth == .uint16 { h.set("BZERO", 32768); h.set("BSCALE", 1) }
        let structural: Set<String> = ["SIMPLE", "BITPIX", "NAXIS", "NAXIS1", "NAXIS2", "NAXIS3", "BZERO", "BSCALE", "END", "EXTEND"]
        for c in header.cards where !structural.contains(c.key) { h.cards.append(c) }

        var out = Data()
        for c in h.cards { out.append(formatCard(c)) }
        out.append(pad("END"))
        while out.count % block != 0 { out.append(contentsOf: [UInt8](repeating: 0x20, count: 80)) }

        let n = img.data.count
        var body = Data(count: n * (depth == .float32 ? 4 : 2))
        body.withUnsafeMutableBytes { b in
            img.data.withUnsafeBufferPointer { s in
                if depth == .float32 {
                    let p = b.baseAddress!.assumingMemoryBound(to: UInt32.self)
                    for i in 0..<n { p[i] = s[i].bitPattern.bigEndian }
                } else {
                    let p = b.baseAddress!.assumingMemoryBound(to: UInt16.self)
                    for i in 0..<n {
                        let v = UInt16(max(0, min(65535, (s[i] * 65535).rounded())))
                        p[i] = (v ^ 0x8000).bigEndian
                    }
                }
            }
        }
        out.append(body)
        let rem = out.count % block
        if rem != 0 { out.append(Data(count: block - rem)) }
        try out.write(to: url, options: .atomic)
    }

    static func pad(_ s: String) -> Data {
        var str = String(s.prefix(80))
        str += String(repeating: " ", count: 80 - str.count)
        return Data(str.utf8.map { $0 < 128 ? $0 : 0x3F })
    }

    static func formatCard(_ c: FITSHeader.Card) -> Data {
        if c.key == "COMMENT" || c.key == "HISTORY" {
            return pad(c.key.padding(toLength: 8, withPad: " ", startingAt: 0) + c.comment)
        }
        let key = c.key.padding(toLength: 8, withPad: " ", startingAt: 0)
        var v: String
        if c.isString {
            let esc = c.value.replacingOccurrences(of: "'", with: "''")
            v = "'" + esc.padding(toLength: max(8, esc.count), withPad: " ", startingAt: 0) + "'"
            v = v.padding(toLength: max(20, v.count), withPad: " ", startingAt: 0)
        } else {
            v = String(repeating: " ", count: max(0, 20 - c.value.count)) + c.value
        }
        var line = key + "= " + v
        if !c.comment.isEmpty { line += " / " + c.comment }
        return pad(line)
    }
}
