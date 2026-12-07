import Foundation

// ASCOM Alpaca client: just enough of the protocol to drive a Seestar in "Seestar Alpaca" mode.
// Spec: https://ascom-standards.org/api/  (management + device APIs, ImageBytes transfer).

public enum AlpacaError: Error, LocalizedError, Sendable {
    case http(Int, String)
    case device(Int, String)          // ASCOM error number + message
    case badResponse(String)
    /// The camera kept handing back the previous exposure's image.
    case staleImage

    public var errorDescription: String? {
        switch self {
        case .staleImage: return "The camera kept returning the previous image"
        case .http(let code, let body): return "Telescope returned HTTP \(code): \(body.prefix(200))"
        case .device(let n, let msg): return msg.isEmpty ? "Telescope error \(n)" : msg
        case .badResponse(let s): return "Unexpected reply from telescope: \(s)"
        }
    }
}

public struct AlpacaServer: Hashable, Sendable, Codable {
    public var host: String
    public var port: Int
    public init(host: String, port: Int) { self.host = host; self.port = port }
    public var baseURL: URL { URL(string: "http://\(host):\(port)")! }
}

public struct AlpacaDeviceInfo: Hashable, Sendable, Codable {
    public var name: String
    public var type: String           // "Telescope", "Camera", ...
    public var number: Int
    public var uniqueID: String
}

// MARK: Discovery

public enum AlpacaDiscovery {
    /// Broadcast the Alpaca discovery datagram (UDP 32227) and collect replies.
    public static func discover(timeout: TimeInterval = 2.0) async -> [AlpacaServer] {
        await Task.detached(priority: .userInitiated) { discoverBlocking(timeout: timeout) }.value
    }

    static func discoverBlocking(timeout: TimeInterval) -> [AlpacaServer] {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return [] }
        defer { close(fd) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 0, tv_usec: 250_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        let msg = Array("alpacadiscovery1".utf8)
        func broadcast() {
          for target in broadcastAddresses() + ["255.255.255.255"] {
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = in_port_t(32227).bigEndian
            inet_pton(AF_INET, target, &addr.sin_addr)
            _ = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, msg, msg.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
          }
        }
        broadcast()

        var found = Set<AlpacaServer>()
        let end = Date().addingTimeInterval(timeout)
        var buf = [UInt8](repeating: 0, count: 2048)
        var resent = false
        while Date() < end {
            // UDP is lossy and the scope sometimes misses the first datagram: ask again halfway through.
            if !resent && found.isEmpty && Date() > end.addingTimeInterval(-timeout / 2) { broadcast(); resent = true }
            var from = sockaddr_in(); var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buf, buf.count, 0, $0, &len) }
            }
            guard n > 0 else { continue }
            var ip = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            inet_ntop(AF_INET, &from.sin_addr, &ip, socklen_t(INET_ADDRSTRLEN))
            if let obj = try? JSONSerialization.jsonObject(with: Data(buf[0..<n])) as? [String: Any],
               let port = obj["AlpacaPort"] as? Int {
                found.insert(AlpacaServer(host: String(cString: ip), port: port))
            }
        }
        return found.sorted { $0.host < $1.host }
    }

    /// Directed broadcast addresses of the active IPv4 interfaces (macOS often ignores 255.255.255.255).
    static func broadcastAddresses() -> [String] {
        var out = [String]()
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0, let first = ifap else { return out }
        defer { freeifaddrs(ifap) }
        var p: UnsafeMutablePointer<ifaddrs>? = first
        while let i = p {
            let flags = Int32(i.pointee.ifa_flags)
            if let a = i.pointee.ifa_addr, a.pointee.sa_family == UInt8(AF_INET),
               flags & IFF_BROADCAST != 0, flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0,
               let b = i.pointee.ifa_dstaddr {
                var ip = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                b.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { s in
                    var addr = s.pointee.sin_addr
                    inet_ntop(AF_INET, &addr, &ip, socklen_t(INET_ADDRSTRLEN))
                }
                out.append(String(cString: ip))
            }
            p = i.pointee.ifa_next
        }
        return out
    }
}

// MARK: Client

public final class AlpacaClient: @unchecked Sendable {
    public let server: AlpacaServer
    let clientID = Int.random(in: 1000...60000)
    private var transaction = 0
    private let lock = NSLock()
    private let session: URLSession

    public init(server: AlpacaServer) {
        self.server = server
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 30
        cfg.httpMaximumConnectionsPerHost = 4
        session = URLSession(configuration: cfg)
    }

    func nextTransaction() -> Int { lock.lock(); defer { lock.unlock() }; transaction += 1; return transaction }

    func url(_ device: String, _ member: String) -> URL {
        server.baseURL.appendingPathComponent("api/v1/\(device)/\(member.lowercased())")
    }

    /// GET a property. `device` is e.g. "telescope/0".
    public func get(_ device: String, _ member: String, _ params: [String: String] = [:]) async throws -> Any? {
        var c = URLComponents(url: url(device, member), resolvingAgainstBaseURL: false)!
        var q = [URLQueryItem(name: "ClientID", value: "\(clientID)"),
                 URLQueryItem(name: "ClientTransactionID", value: "\(nextTransaction())")]
        for (k, v) in params { q.append(URLQueryItem(name: k, value: v)) }
        c.queryItems = q
        let (data, resp) = try await session.data(from: c.url!)
        return try decode(data, resp)
    }

    /// PUT a method or property setter. Long operations (slews) use the async variants, so a generous timeout is fine.
    @discardableResult
    public func put(_ device: String, _ member: String, _ params: [String: String] = [:], timeout: TimeInterval = 30) async throws -> Any? {
        var req = URLRequest(url: url(device, member), timeoutInterval: timeout)
        req.httpMethod = "PUT"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var all = params
        all["ClientID"] = "\(clientID)"
        all["ClientTransactionID"] = "\(nextTransaction())"
        var c = URLComponents(); c.queryItems = all.map { URLQueryItem(name: $0.key, value: $0.value) }
        req.httpBody = (c.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B").data(using: .utf8)
        let (data, resp) = try await session.data(for: req)
        return try decode(data, resp)
    }

    func decode(_ data: Data, _ resp: URLResponse) throws -> Any? {
        if let h = resp as? HTTPURLResponse, h.statusCode != 200 {
            throw AlpacaError.http(h.statusCode, String(decoding: data, as: UTF8.self))
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AlpacaError.badResponse(String(decoding: data.prefix(200), as: UTF8.self))
        }
        let err = obj["ErrorNumber"] as? Int ?? 0
        if err != 0 { throw AlpacaError.device(err, obj["ErrorMessage"] as? String ?? "") }
        return obj["Value"]
    }

    public func bool(_ d: String, _ m: String, _ p: [String: String] = [:]) async throws -> Bool {
        guard let v = try await get(d, m, p) as? Bool else { throw AlpacaError.badResponse("\(d)/\(m) is not a boolean") }
        return v
    }
    public func double(_ d: String, _ m: String, _ p: [String: String] = [:]) async throws -> Double {
        guard let v = try await get(d, m, p) as? NSNumber else { throw AlpacaError.badResponse("\(d)/\(m) is not a number") }
        return v.doubleValue
    }
    public func int(_ d: String, _ m: String, _ p: [String: String] = [:]) async throws -> Int {
        Int(try await double(d, m, p))
    }
    public func string(_ d: String, _ m: String, _ p: [String: String] = [:]) async throws -> String {
        (try await get(d, m, p) as? String) ?? ""
    }
    public func strings(_ d: String, _ m: String) async throws -> [String] {
        (try await get(d, m) as? [Any])?.map { "\($0)" } ?? []
    }

    public func configuredDevices() async throws -> [AlpacaDeviceInfo] {
        let u = server.baseURL.appendingPathComponent("management/v1/configureddevices")
        let (data, resp) = try await session.data(from: u)
        guard let arr = try decode(data, resp) as? [[String: Any]] else { return [] }
        return arr.compactMap { d in
            guard let n = d["DeviceName"] as? String, let t = d["DeviceType"] as? String, let num = d["DeviceNumber"] as? Int else { return nil }
            return AlpacaDeviceInfo(name: n, type: t, number: num, uniqueID: d["UniqueID"] as? String ?? "")
        }
    }

    /// Download the last exposure via the binary ImageBytes protocol. Returns a single-channel image in the
    /// usual row-major layout, scaled to 0…1 (16-bit full scale).
    public func imageBytes(_ camera: String) async throws -> Image {
        var c = URLComponents(url: url(camera, "imagearray"), resolvingAgainstBaseURL: false)!
        c.queryItems = [URLQueryItem(name: "ClientID", value: "\(clientID)"),
                        URLQueryItem(name: "ClientTransactionID", value: "\(nextTransaction())")]
        var req = URLRequest(url: c.url!, timeoutInterval: 120)
        req.setValue("application/imagebytes", forHTTPHeaderField: "Accept")
        let (data, resp) = try await session.data(for: req)
        if let h = resp as? HTTPURLResponse, h.statusCode != 200 {
            throw AlpacaError.http(h.statusCode, String(decoding: data.prefix(300), as: UTF8.self))
        }
        if let h = resp as? HTTPURLResponse, !(h.value(forHTTPHeaderField: "Content-Type") ?? "").contains("imagebytes") {
            _ = try decode(data, resp)   // surfaces a JSON error, if that's what came back
            throw AlpacaError.badResponse("camera did not return binary image data")
        }
        return try Self.parseImageBytes(data)
    }

    /// ImageBytes: 44-byte little-endian header, then elements with the first array index (x) varying slowest.
    public static func parseImageBytes(_ data: Data) throws -> Image {
        guard data.count >= 44 else { throw AlpacaError.badResponse("short image") }
        let h: [Int32] = data.withUnsafeBytes { raw in (0..<11).map { raw.loadUnaligned(fromByteOffset: $0 * 4, as: Int32.self).littleEndian } }
        let errorNumber = Int(h[1]), dataStart = Int(h[4]), txType = Int(h[6]), rank = Int(h[7])
        let W = Int(h[8]), H = Int(h[9]), planes = rank == 3 ? Int(h[10]) : 1
        if errorNumber != 0 {
            throw AlpacaError.device(errorNumber, String(decoding: data[min(data.count, dataStart)...], as: UTF8.self))
        }
        guard rank == 2 || rank == 3, W > 0, H > 0 else { throw AlpacaError.badResponse("image rank \(rank) \(W)×\(H)") }
        let elemSize: Int
        switch txType {
        case 1, 8: elemSize = 2       // Int16 / UInt16
        case 2, 9: elemSize = 4       // Int32 / UInt32
        case 6: elemSize = 1          // Byte
        default: throw AlpacaError.badResponse("unsupported pixel type \(txType)")
        }
        let n = W * H * planes
        guard data.count >= dataStart + n * elemSize else { throw AlpacaError.badResponse("truncated image") }
        var out = [Float](repeating: 0, count: n)
        data.withUnsafeBytes { raw in
            let base = raw.baseAddress!.advanced(by: dataStart)
            out.withUnsafeMutableBufferPointer { o in
                // source index: (x * H + y) * planes + c ; destination: c * W*H + y * W + x
                parallelRows(W) { x in
                    for y in 0..<H {
                        for c in 0..<planes {
                            let si = (x * H + y) * planes + c
                            let v: Float
                            switch txType {
                            case 8: v = Float(UInt16(littleEndian: base.loadUnaligned(fromByteOffset: si * 2, as: UInt16.self))) / 65535
                            case 1: v = Float(Int16(littleEndian: base.loadUnaligned(fromByteOffset: si * 2, as: Int16.self))) / 32767
                            case 2: v = Float(Int32(littleEndian: base.loadUnaligned(fromByteOffset: si * 4, as: Int32.self))) / 65535
                            case 9: v = Float(UInt32(littleEndian: base.loadUnaligned(fromByteOffset: si * 4, as: UInt32.self))) / 65535
                            default: v = Float(base.load(fromByteOffset: si, as: UInt8.self)) / 255
                            }
                            o[c * W * H + y * W + x] = v
                        }
                    }
                }
            }
        }
        return Image(width: W, height: H, channels: planes, data: out)
    }
}
