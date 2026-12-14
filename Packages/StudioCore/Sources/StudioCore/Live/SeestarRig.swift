import Foundation

public enum RigCamera: Int, CaseIterable, Sendable, Codable, Identifiable {
    case telephoto = 0, wide = 1
    public var id: Int { rawValue }
    public var device: String { "camera/\(rawValue)" }
    public var label: String { self == .telephoto ? "Telephoto" : "Wide angle" }
}

/// One poll of everything the UI shows. Fields are optional: a single failing property shouldn't blank the panel.
public struct RigStatus: Sendable, Equatable {
    public var atPark: Bool?
    public var atHome: Bool?
    public var slewing: Bool?
    public var tracking: Bool?
    public var altitude: Double?
    public var azimuth: Double?
    public var ra: Double?               // degrees
    public var dec: Double?
    public var site: Site?
    public var filterIndex: Int?
    public var focuser: Int?
    public var sensorTemperature: Double?
    public var dewHeater: Bool?
    public var cameraState: Int?         // ASCOM CameraStates: 0 idle, 1 waiting, 2 exposing, 3 reading, 4 download, 5 error
    public var updated = Date()
    public init() {}

    /// Folded. In alt-az mode the arm points ~−90° up when parked; in equatorial mode the parked pose is
    /// the pole (altitude ≈ −latitude), so AtHome is the reliable signal there — the driver keeps it true
    /// only while folded, even though AtPark stays false.
    public var armClosed: Bool { atHome == true || (altitude ?? 0) < -80 }
}

public struct RigExposure: Sendable {
    public var cfa: Image                // raw Bayer mosaic, 0…1
    public var header: FITSHeader
    public init(cfa: Image, header: FITSHeader) { self.cfa = cfa; self.header = header }
}

/// A Seestar driven over ASCOM Alpaca. Every method that moves hardware is explicit and named for what it does.
public final class SeestarRig: @unchecked Sendable {
    public let client: AlpacaClient
    public private(set) var filterNames: [String] = []
    public private(set) var devices: [AlpacaDeviceInfo] = []
    /// The mount's coordinate frame (ASCOM EquatorialSystem: 1 = JNow, 2 = J2000). Everything outside this
    /// class is J2000; we convert at the boundary.
    public private(set) var mountUsesJNow = true
    /// ASCOM AlignmentMode 1/2: on an equatorial wedge. The cameras then stay aligned to RA/Dec, so their
    /// images roll against the horizon by the parallactic angle.
    public private(set) var polarAligned = false
    private var lastGain: [Int: Int] = [:]
    /// Signature of each camera's last downloaded image. The driver sometimes reports the previous image as
    /// ready right after a new exposure starts and hands back that old buffer — seen twice on 2026-12-06,
    /// byte-identical frames 36° apart — so a repeat signature means "not the new image yet".
    private var lastImageSignature: [Int: UInt64] = [:]

    /// Cheap fingerprint of an image: a few thousand pixels spread over the frame, bit patterns mixed.
    public static func signature(_ img: Image) -> UInt64 {
        var h: UInt64 = 1469598103934665603
        let d = img.data, step = max(1, d.count / 4093)
        for i in stride(from: 0, to: d.count, by: step) { h = (h ^ UInt64(d[i].bitPattern)) &* 1099511628211 }
        return h
    }
    public var name: String { devices.first { $0.type == "Telescope" }?.name.replacingOccurrences(of: " Telescope", with: "") ?? "Seestar" }

    static let telescope = "telescope/0", wheel = "filterwheel/0", focuser = "focuser/0", dew = "switch/0"
    /// The Seestar's own FITS files say GRBG for this sensor in this orientation.
    public static let bayerPattern = "GRBG"

    public init(server: AlpacaServer) { client = AlpacaClient(server: server) }

    // MARK: Connection (never moves anything)

    public func connect() async throws {
        devices = try await client.configuredDevices()
        guard devices.contains(where: { $0.type == "Telescope" }) else {
            throw AlpacaError.badResponse("no telescope device on this Alpaca server")
        }
        try await client.put(Self.telescope, "connected", ["Connected": "true"])
        for d in [RigCamera.telephoto.device, RigCamera.wide.device, Self.wheel, Self.focuser, Self.dew] {
            _ = try? await client.put(d, "connected", ["Connected": "true"])
        }
        filterNames = (try? await client.strings(Self.wheel, "names")) ?? []
        if let sys = try? await client.int(Self.telescope, "equatorialsystem") { mountUsesJNow = sys != 2 }
        if let mode = try? await client.int(Self.telescope, "alignmentmode") { polarAligned = mode != 0 }
    }

    func toMount(_ c: SkyCoord) -> SkyCoord { mountUsesJNow ? Astro.toJNow(c) : c }
    func fromMount(_ c: SkyCoord) -> SkyCoord { mountUsesJNow ? Astro.toJ2000(c) : c }

    public func disconnect() async {
        for d in [Self.telescope, RigCamera.telephoto.device, RigCamera.wide.device, Self.wheel, Self.focuser, Self.dew] {
            _ = try? await client.put(d, "connected", ["Connected": "false"], timeout: 8)
        }
    }

    public func status() async -> RigStatus {
        let c = client, t = Self.telescope
        async let atPark = try? c.bool(t, "atpark")
        async let atHome = try? c.bool(t, "athome")
        async let slewing = try? c.bool(t, "slewing")
        async let tracking = try? c.bool(t, "tracking")
        async let alt = try? c.double(t, "altitude")
        async let az = try? c.double(t, "azimuth")
        async let ra = try? c.double(t, "rightascension")
        async let dec = try? c.double(t, "declination")
        async let lat = try? c.double(t, "sitelatitude")
        async let lon = try? c.double(t, "sitelongitude")
        async let filt = try? c.int(Self.wheel, "position")
        async let foc = try? c.int(Self.focuser, "position")
        async let temp = try? c.double(Self.focuser, "temperature")
        async let dew = try? c.bool(Self.dew, "getswitch", ["Id": "0"])
        async let cam = try? c.int(RigCamera.telephoto.device, "camerastate")
        var s = RigStatus()
        s.atPark = await atPark; s.atHome = await atHome; s.slewing = await slewing; s.tracking = await tracking
        s.altitude = await alt; s.azimuth = await az
        if let r = await ra, let d = await dec {
            let j = fromMount(SkyCoord(ra: r * 15, dec: d))
            s.ra = j.ra; s.dec = j.dec
        }
        if let la = await lat, let lo = await lon { s.site = Site(latitude: la, longitude: lo) }
        s.filterIndex = await filt; s.focuser = await foc; s.sensorTemperature = await temp
        s.dewHeater = await dew; s.cameraState = await cam
        s.updated = Date()
        return s
    }

    public func filterName(_ i: Int?) -> String? {
        guard let i, filterNames.indices.contains(i) else { return nil }
        return filterNames[i]
    }

    // MARK: Motion — each of these physically moves the arm

    /// Unfold the arm. The Seestar driver reports AtPark = false even while folded, so Unpark is a no-op;
    /// a GoTo is what unfolds it. We aim at a safe spot: 60° up, due south.
    public func openArm() async throws {
        if (try? await client.bool(Self.telescope, "atpark")) == true {
            try await client.put(Self.telescope, "unpark", timeout: 120)
        }
        let lat = try await client.double(Self.telescope, "sitelatitude")
        let lon = try await client.double(Self.telescope, "sitelongitude")
        let target = Astro.equatorial(AltAz(alt: 60, az: 180), site: Site(latitude: lat, longitude: lon), date: Date())
        try await slew(to: target)
    }

    /// Fold the arm (ASCOM Park). Returns once the driver accepts the command; poll status for completion.
    public func closeArm() async throws {
        _ = try? await client.put(Self.telescope, "abortslew", timeout: 10)
        try await client.put(Self.telescope, "park", timeout: 180)
    }

    public func stop() async throws { try await client.put(Self.telescope, "abortslew", timeout: 10) }

    /// Wait until the mount reports it has finished moving, plus a beat for vibrations to settle.
    /// `startDelay` covers the moment after a GoTo before the driver reports it as slewing; pass 0 when the
    /// slew was started long enough ago.
    public func waitWhileSlewing(limit: TimeInterval = 240, startDelay: Double = 1) async throws {
        if startDelay > 0 { try await Task.sleep(for: .seconds(startDelay)) }
        let start = Date()
        while try await client.bool(Self.telescope, "slewing") {
            if Date().timeIntervalSince(start) > limit { throw AlpacaError.badResponse("still moving after \(Int(limit)) s") }
            try await Task.sleep(for: .milliseconds(400))
        }
        try await Task.sleep(for: .seconds(1))
    }

    public func setTracking(_ on: Bool) async throws {
        try await client.put(Self.telescope, "tracking", ["Tracking": on ? "true" : "false"])
    }

    /// Start a GoTo. This unfolds the arm if needed. Tracking can't be switched on while the arm is folded
    /// (the driver says "below horizon"), and the Seestar starts tracking by itself after a GoTo, so we don't
    /// touch it here; callers that wait for the slew can call `ensureTracking()` afterwards.
    public func slew(to c: SkyCoord) async throws {
        if (try? await client.bool(Self.telescope, "atpark")) == true {
            try await client.put(Self.telescope, "unpark", timeout: 120)
        }
        let m = toMount(c)
        try await client.put(Self.telescope, "slewtocoordinatesasync",
                             ["RightAscension": String(Astro.norm360(m.ra) / 15), "Declination": String(m.dec)])
    }

    /// Tell the mount it is actually pointing at `c` (J2000), e.g. from a plate solve. Fixes its pointing model.
    public func sync(to c: SkyCoord) async throws {
        let m = toMount(c)
        try await client.put(Self.telescope, "synctocoordinates",
                             ["RightAscension": String(Astro.norm360(m.ra) / 15), "Declination": String(m.dec)], timeout: 30)
    }

    public func ensureTracking() async throws {
        if (try? await client.bool(Self.telescope, "tracking")) != true { try await setTracking(true) }
    }

    /// Index of a filter by name ("Dark", "IR", "LP"), case-insensitive.
    public func filterIndex(_ name: String) -> Int? {
        filterNames.firstIndex { $0.caseInsensitiveCompare(name) == .orderedSame }
    }

    public func currentFilter() async -> Int? {
        guard let p = try? await client.int(Self.wheel, "position"), p >= 0 else { return nil }   // -1 = moving
        return p
    }

    public func setFilter(_ index: Int) async throws {
        try await client.put(Self.wheel, "position", ["Position": String(index)], timeout: 60)
        // The wheel reports -1 while it turns; wait until it's really there before exposing.
        let start = Date()
        while Date().timeIntervalSince(start) < 30 {
            if let p = try? await client.int(Self.wheel, "position"), p == index { return }
            try await Task.sleep(for: .milliseconds(300))
        }
        throw AlpacaError.badResponse("filter wheel didn't reach position \(index)")
    }

    public func setDewHeater(_ on: Bool) async throws {
        try await client.put(Self.dew, "setswitch", ["Id": "0", "State": on ? "true" : "false"])
    }

    // MARK: Imaging

    /// An exposure whose shutter has closed but whose pixels are still on the camera.
    public struct PendingExposure: Sendable {
        public var camera: RigCamera, seconds: Double, gain: Int, light: Bool, object: String?
        public var start: Date
        /// Mount, focuser etc. read while the shutter was open.
        public var status: RigStatus
    }

    /// Take one exposure and download it. Cancelling aborts the exposure on the camera.
    public func expose(_ cam: RigCamera, seconds: Double, gain: Int, object: String? = nil, light: Bool = true) async throws -> RigExposure {
        try await download(try await startExposure(cam, seconds: seconds, gain: gain, object: object, light: light))
    }

    /// Expose and wait until the image is ready on the camera, but don't download it: the arm is free to
    /// move again, so a caller can slew to its next target while `download` runs (16 MB takes ~8 s).
    public func startExposure(_ cam: RigCamera, seconds: Double, gain: Int, object: String? = nil, light: Bool = true) async throws -> PendingExposure {
        let d = cam.device
        if lastGain[cam.rawValue] != gain {
            try await client.put(d, "gain", ["Gain": String(gain)])
            lastGain[cam.rawValue] = gain
        }
        var start = Date()
        // The scope refuses to start while it thinks an earlier capture is still going ("capture is active":
        // a long sub it never finished, say). Abort that and try again before giving up.
        for attempt in 1...4 {
            start = Date()
            do {
                try await client.put(d, "startexposure", ["Duration": String(seconds), "Light": light ? "true" : "false"])
                break
            } catch let AlpacaError.device(_, msg) where msg.localizedCaseInsensitiveContains("capture is active") {
                guard attempt < 4 else {
                    throw AlpacaError.badResponse("the Seestar is still busy with another capture and won't stop it — check the Seestar app isn't imaging, or restart the scope")
                }
                _ = try? await client.put(d, "abortexposure", timeout: 10)
                try await Task.sleep(for: .seconds(Double(attempt) * 3))
            }
        }
        // Read the header data (position, temperature, focus…) while the shutter is open instead of before.
        async let preStatus = status()
        do {
            // Long subs: look in on the camera every few seconds while the shutter is open, so a camera error
            // fails now rather than at the end, and an exposure the camera dropped says when it went idle.
            var state: Int?, idleSince: Double?
            while Date().timeIntervalSince(start) < seconds - 5 {
                try await Task.sleep(for: .seconds(min(5, max(0.1, seconds - 0.3 - Date().timeIntervalSince(start)))))
                state = try? await client.int(d, "camerastate")
                if state == 5 { throw AlpacaError.badResponse("the camera reported an error \(Int(Date().timeIntervalSince(start))) s into a \(Int(seconds)) s exposure") }
                if state == 0, idleSince == nil { idleSince = Date().timeIntervalSince(start) }
            }
            try await Task.sleep(for: .seconds(max(0, seconds - 0.3 - Date().timeIntervalSince(start))))
            while try await !client.bool(d, "imageready") {
                try await Task.sleep(for: .milliseconds(200))
                if Date().timeIntervalSince(start) > seconds + 120 {
                    state = try? await client.int(d, "camerastate")
                    let names = ["idle", "waiting", "exposing", "reading out", "downloading", "error"]
                    let st = state.flatMap { names.indices.contains($0) ? names[$0] : nil } ?? "unknown"
                    let idle = idleSince.map { "; it first read idle \(Int($0)) s in" } ?? ""
                    throw AlpacaError.badResponse("a \(Int(seconds)) s exposure never finished (camera state: \(st), 2 min after it should have\(idle))")
                }
            }
        } catch {
            _ = try? await client.put(d, "abortexposure", timeout: 5)
            throw error
        }
        return PendingExposure(camera: cam, seconds: seconds, gain: gain, light: light, object: object, start: start, status: await preStatus)
    }

    public func download(_ p: PendingExposure) async throws -> RigExposure {
        let cam = p.camera, seconds = p.seconds, pre = p.status
        var cfa = try await client.imageBytes(cam.device)
        var sig = Self.signature(cfa)
        let started = Date()
        while sig == lastImageSignature[cam.rawValue] {
            // Stale: the previous exposure's buffer. Wait for the real one.
            if Date().timeIntervalSince(started) > 20 { throw AlpacaError.staleImage }
            try await Task.sleep(for: .milliseconds(500))
            guard try await client.bool(cam.device, "imageready") else { continue }
            cfa = try await client.imageBytes(cam.device)
            sig = Self.signature(cfa)
        }
        lastImageSignature[cam.rawValue] = sig
        var h = FITSHeader()
        h.setString("CREATOR", "Seestar Studio (Alpaca)")
        h.setString("TELESCOP", name)
        h.setString("IMAGETYP", p.light ? "Light" : "Dark")
        h.set("EXPTIME", seconds, comment: "Exposure time in seconds")
        h.set("EXPOSURE", seconds)
        h.set("GAIN", p.gain)
        h.setString("BAYERPAT", Self.bayerPattern)
        h.set("WIDECAM", cam == .wide ? 1 : 0)
        h.set("XPIXSZ", cam == .wide ? 1.6 : 2.9)
        h.set("YPIXSZ", cam == .wide ? 1.6 : 2.9)
        if cam == .telephoto { h.set("FOCALLEN", 260.0) }
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSSSSS"
        h.setString("DATE-OBS", f.string(from: p.start))
        if let t = pre.sensorTemperature { h.set("CCD-TEMP", (t * 10).rounded() / 10) }
        if let r = pre.ra, let dd = pre.dec { h.set("RA", r); h.set("DEC", dd) }
        if let s = pre.site { h.set("SITELAT", s.latitude); h.set("SITELONG", s.longitude) }
        if let fp = pre.focuser { h.set("FOCUSPOS", fp) }
        if let fn = filterName(pre.filterIndex) { h.setString("FILTER", fn == "IR" ? "IRCUT" : fn) }
        if let object = p.object { h.setString("OBJECT", object) }
        return RigExposure(cfa: cfa, header: h)
    }
}
