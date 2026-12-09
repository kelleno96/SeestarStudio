import SwiftUI
import StudioCore
import Observation
import ImageIO

/// Live connection to the Seestar over ASCOM Alpaca. Owns polling, the command queue and the activity log.
/// Nothing here moves the telescope unless one of the explicitly named motion methods is called from the UI.
@MainActor @Observable
final class LiveModel {
    enum Phase: Equatable { case disconnected, connecting, connected, failed(String) }

    struct LogEntry: Identifiable {
        let id = UUID()
        let date = Date()
        let text: String
        var isError = false
    }

    struct Frame {
        var exposure: RigExposure
        var preview: CGImage?
        var camera: RigCamera
        var mean: Float
        var max: Float
        var looksBlank: Bool       // every pixel identical: the driver handed back a placeholder
    }

    var phase: Phase = .disconnected
    var status: RigStatus?
    var rigName = "Seestar"
    var filterNames: [String] = []
    var host: String?
    var busy: String?              // label of the command in flight
    var log: [LogEntry] = []
    var exposing = false
    var exposureStarted: Date?
    var exposureSeconds: Double = 0
    var lastFrame: Frame?

    // Horizon map (what this spot in the yard can see) and the survey that builds it.
    var horizon: HorizonMap?
    var horizonURL: URL? {
        didSet {
            horizon = horizonURL.flatMap(HorizonMap.load)
            panorama = panoramaURL.flatMap { u in
                CGImageSourceCreateWithURL(u as CFURL, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
            }
        }
    }
    /// The last sweep stitched into one alt/az picture (`SkyPanorama` geometry), shown for painting fixes.
    var panorama: CGImage?
    var panoramaURL: URL? { horizonURL?.deletingLastPathComponent().appendingPathComponent("horizon-pano.jpg") }
    /// Sky-recognition model download in progress (0…1).
    var modelDownload: Double?
    var modelInstalled = SkyModel.isInstalled
    var surveying = false
    var surveyProgress: HorizonSurvey.Progress?
    private var surveyTask: Task<Void, Never>?

    /// Emergency stop also halts a running plan (leaving the arm where it is).
    @ObservationIgnored var onStop: (() -> Void)?
    private(set) var rig: SeestarRig?
    private var pollTask: Task<Void, Never>?
    private var exposeTask: Task<Void, Never>?
    private var failedPolls = 0

    var isConnected: Bool { phase == .connected }

    // MARK: Connection

    /// Is the scope on an equatorial wedge? Remembered from the last connection, for framing offline.
    var equatorialMount: Bool { rig?.polarAligned ?? UserDefaults.standard.bool(forKey: "mountEquatorial") }

    func connect() {
        guard phase != .connecting, phase != .connected else { return }
        phase = .connecting
        Task {
            var candidates = [AlpacaServer]()
            if let h = UserDefaults.standard.string(forKey: "alpacaHost") {
                let p = UserDefaults.standard.integer(forKey: "alpacaPort")
                candidates.append(AlpacaServer(host: h, port: p == 0 ? 32323 : p))
            }
            for s in await AlpacaDiscovery.discover() where !candidates.contains(s) { candidates.append(s) }
            var lastError = "No Seestar found on the network. Make sure it's on, in “Seestar Alpaca” mode, and on the same Wi-Fi as this Mac."
            for server in candidates {
                let r = SeestarRig(server: server)
                do {
                    try await r.connect()
                    rig = r; rigName = r.name; filterNames = r.filterNames; host = server.host
                    UserDefaults.standard.set(r.polarAligned, forKey: "mountEquatorial")   // plan mode frames targets offline too
                    UserDefaults.standard.set(server.host, forKey: "alpacaHost")
                    UserDefaults.standard.set(server.port, forKey: "alpacaPort")
                    phase = .connected
                    note("Connected to \(r.name) at \(server.host)")
                    startPolling()
                    return
                } catch let e as URLError where e.code == .notConnectedToInternet {
                    // This is how macOS reports a Local Network privacy denial for LAN addresses.
                    lastError = "macOS is blocking local network access. Open System Settings → Privacy & Security → Local Network, switch on Seestar Studio, then press Connect again."
                } catch { lastError = "\(server.host): \(error.localizedDescription)" }
            }
            phase = .failed(lastError)
        }
    }

    func disconnect() {
        pollTask?.cancel(); pollTask = nil
        exposeTask?.cancel()
        let r = rig
        rig = nil; status = nil; phase = .disconnected
        note("Disconnected")
        Task { await r?.disconnect() }
    }

    private func startPolling() {
        pollTask?.cancel()
        failedPolls = 0
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, let rig = self.rig else { return }
                let s = await rig.status()
                if s.altitude == nil && s.atPark == nil {
                    self.failedPolls += 1
                    if self.failedPolls >= 5 {
                        self.note("Lost contact with the telescope", error: true)
                        self.pollTask = nil
                        self.rig = nil; self.status = nil
                        self.phase = .failed("Lost contact with the telescope.")
                        return
                    }
                } else {
                    self.failedPolls = 0
                    self.status = s
                }
                // Poll faster while something is moving.
                try? await Task.sleep(for: .seconds(s.slewing == true || self.busy != nil ? 1 : 2.5))
            }
        }
    }

    func note(_ s: String, error: Bool = false) {
        log.insert(LogEntry(text: s, isError: error), at: 0)
        if log.count > 300 { log.removeLast() }
    }

    /// Run one telescope command, with logging and a busy indicator.
    private func run(_ label: String, done: String? = nil, _ op: @escaping (SeestarRig) async throws -> Void) {
        guard let rig else { return }
        busy = label
        note(label + "…")
        Task {
            do {
                try await op(rig)
                if let done { note(done) }
            } catch {
                note("\(label) failed: \(error.localizedDescription)", error: true)
            }
            if busy == label { busy = nil }
            if let s = await self.rig?.status() { status = s }
        }
    }

    // MARK: Motion (each of these moves the arm)

    func openArm() { run("Opening arm (to 60° south)", done: "Arm open") { try await $0.openArm(); try await $0.waitWhileSlewing() } }
    func closeArm() { run("Closing arm", done: "Close command finished") { try await $0.closeArm(); try await $0.waitWhileSlewing() } }

    func stop() {
        exposeTask?.cancel()
        surveyTask?.cancel()
        onStop?()
        guard let rig else { return }
        note("STOP")
        Task {
            do { try await rig.stop() } catch { note("Stop failed: \(error.localizedDescription)", error: true) }
            busy = nil
        }
    }

    func setTracking(_ on: Bool) { run(on ? "Starting tracking" : "Stopping tracking") { try await $0.setTracking(on) } }

    func goTo(_ c: SkyCoord, name: String) {
        run("Slewing to \(name)", done: "Arrived at \(name)") { rig in
            try await rig.slew(to: c)
            try await rig.waitWhileSlewing()
            try await rig.ensureTracking()
            let r = try await Centering.center(rig: rig, on: c, waitForSlew: { try await $0.waitWhileSlewing() },
                                               log: { msg in Task { @MainActor in self.note(msg) } })
            self.note(String(format: r.centred ? "Centred to %.2f°" : "Couldn't centre (%.2f° off)", r.offsetDegrees), error: !r.centred)
        }
    }

    func setFilter(_ i: Int) { run("Switching to \(filterNames.indices.contains(i) ? filterNames[i] : "filter \(i)")") { try await $0.setFilter(i) } }
    func setDewHeater(_ on: Bool) { run(on ? "Dew heater on" : "Dew heater off") { try await $0.setDewHeater(on) } }

    // MARK: Horizon survey (moves the arm all around the sky)

    func startSurvey() {
        guard let rig, !surveying else { return }
        surveying = true
        busy = "Mapping the sky"
        note("Sky survey started: \(HorizonSurvey.plan().count) wide-angle frames")
        let previous = horizon
        let framesDir = surveyFolder?.appendingPathComponent(Self.stamp())
        surveyTask = Task {
            defer { surveying = false; if busy == "Mapping the sky" { busy = nil } }
            do {
                let segmenter = modelInstalled ? try? SkySegmenter(weightsURL: SkyModel.localURL) : nil
                let r = try await HorizonSurvey.run(rig: rig, previous: previous, saveFramesTo: framesDir, segmenter: segmenter) { p in
                    Task { @MainActor in
                        self.surveyProgress = p
                        if let m = p.map { self.horizon = m }
                    }
                }
                horizon = r.map
                saveHorizon()
                await savePanorama(r.panorama)
                note(String(format: "Sky map finished — %.0f%% of the sky covered%@", r.map.coverage * 100,
                            r.segmented ? "" : " (brightness only: download the sky model for better night maps)"))
            } catch is CancellationError {
                note("Sky survey stopped")
            } catch {
                note("Sky survey failed: \(error.localizedDescription)", error: true)
            }
            surveyProgress = nil
        }
    }

    func stopSurvey() { surveyTask?.cancel(); stop() }

    var surveyFolder: URL? { horizonURL?.deletingLastPathComponent().appendingPathComponent("Horizon survey") }

    /// The most recent sweep's frames on disk.
    var lastSurveyFrames: URL? {
        guard let dir = surveyFolder,
              let subs = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return nil }
        return subs.filter { $0.hasDirectoryPath }.sorted { $0.lastPathComponent < $1.lastPathComponent }.last
    }

    /// Re-map from the last sweep's saved frames — no arm movement. Hand edits are kept.
    func rebuildFromLastSurvey() {
        guard let folder = lastSurveyFrames, modelInstalled, !surveying else { return }
        surveying = true
        busy = "Re-mapping from saved frames"
        let previous = horizon, site = status?.site ?? horizon?.site
        let equatorial = rig?.polarAligned ?? false
        note("Re-mapping the sky from \(folder.lastPathComponent)")
        Task {
            defer { surveying = false; if busy == "Re-mapping from saved frames" { busy = nil } }
            do {
                let (map, pano) = try await Task.detached(priority: .userInitiated) {
                    let pano = try SkyPanorama.build(fromSurveyFolder: folder, equatorial: equatorial)
                    let r = try pano.classify(segmenter: try SkySegmenter(weightsURL: SkyModel.localURL), site: site, previous: previous)
                    return (r.map, pano)
                }.value
                horizon = map
                saveHorizon()
                await savePanorama(pano)
                note(String(format: "Sky map rebuilt from %d frames — %.0f%% covered", pano.frameCount, map.coverage * 100))
            } catch {
                note("Re-mapping failed: \(error.localizedDescription)", error: true)
            }
        }
    }

    func savePanorama(_ pano: SkyPanorama) async {
        guard !pano.isEmpty else { return }
        let img = await Task.detached(priority: .userInitiated) { pano.displayImage() }.value
        panorama = img
        guard let img, let url = panoramaURL else { return }
        do { try SkyPanorama.writeJPEG(img, to: url) } catch { note("Couldn't save the sky panorama: \(error.localizedDescription)", error: true) }
    }

    func downloadSkyModel() {
        guard modelDownload == nil, !modelInstalled else { return }
        modelDownload = 0
        note("Downloading the sky recognition model (NVIDIA SegFormer-B2, ≈110 MB)")
        Task {
            do {
                try await SkyModel.download { f in Task { @MainActor in self.modelDownload = f } }
                modelInstalled = true
                note("Sky recognition model installed")
            } catch {
                note("Model download failed: \(error.localizedDescription)", error: true)
            }
            modelDownload = nil
        }
    }

    func saveHorizon() {
        guard let horizon, let url = horizonURL else { return }
        do { try horizon.save(url) } catch { note("Couldn't save the sky map: \(error.localizedDescription)", error: true) }
    }

    static func stamp() -> String { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HHmm"; return f.string(from: Date()) }

    // MARK: Imaging

    func expose(_ cam: RigCamera, seconds: Double, gain: Int) {
        guard let rig, !exposing else { return }
        exposing = true; exposureStarted = Date(); exposureSeconds = seconds
        note("\(cam.label): \(seconds.formatted())s exposure at gain \(gain)")
        exposeTask = Task {
            defer { exposing = false; exposureStarted = nil }
            do {
                let e = try await rig.expose(cam, seconds: seconds, gain: gain)
                let frame = await Task.detached(priority: .userInitiated) { Self.makeFrame(e, cam) }.value
                lastFrame = frame
                note(frame.looksBlank
                     ? "Frame came back blank (every pixel \(Int(frame.max * 65535))) — the camera may not be streaming yet"
                     : String(format: "Frame received · mean %.0f · max %.0f ADU", frame.mean * 65535, frame.max * 65535),
                     error: frame.looksBlank)
            } catch is CancellationError {
                note("Exposure cancelled")
            } catch {
                note("Exposure failed: \(error.localizedDescription)", error: true)
            }
        }
    }

    func cancelExposure() { exposeTask?.cancel() }

    nonisolated static func makeFrame(_ e: RigExposure, _ cam: RigCamera) -> Frame {
        let d = e.cfa.data
        var mn: Float = .greatestFiniteMagnitude, mx: Float = 0, sum: Double = 0
        for i in stride(from: 0, to: d.count, by: 7) { let v = d[i]; mn = min(mn, v); mx = max(mx, v); sum += Double(v) }
        let mean = Float(sum / Double((d.count + 6) / 7))
        let rgb = GPU.shared.debayer(e.cfa, pattern: e.header.bayerPattern ?? SeestarRig.bayerPattern).downsampled(maxEdge: 1400)
        let cg = ImageExport.cgImage(mx > mn ? Stretch.auto(rgb) : rgb)
        return Frame(exposure: e, preview: cg, camera: cam, mean: mean, max: mx, looksBlank: mx == mn)
    }

    func saveLastFrame() {
        guard let f = lastFrame else { return }
        let p = NSSavePanel()
        p.allowedContentTypes = [.init(filenameExtension: "fits")!]
        let df = DateFormatter(); df.dateFormat = "yyyyMMdd-HHmmss"
        p.nameFieldStringValue = "\(f.camera == .wide ? "Wide" : "Light")_\(df.string(from: Date())).fits"
        guard p.runModal() == .OK, let url = p.url else { return }
        do { try FITS.write(f.exposure.cfa, header: f.exposure.header, to: url, depth: .uint16); note("Saved \(url.lastPathComponent)") }
        catch { note("Save failed: \(error.localizedDescription)", error: true) }
    }
}
