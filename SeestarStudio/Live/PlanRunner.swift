import SwiftUI
import StudioCore
import Observation

/// Runs a night plan unattended: slews to each scheduled target, captures telephoto frames into the library,
/// and folds the arm away at the end. Closing the arm is the one thing this must never skip — it runs when the
/// plan finishes, when it fails, and when it's stopped with "Stop & close arm", and it retries (reconnecting
/// if needed) until the scope reports the arm folded.
@MainActor @Observable
final class PlanRunner {
    enum State: Equatable { case idle, running, closing, finished(String) }

    enum FilterMode: String, CaseIterable, Codable, Identifiable {
        case byTarget, current, ircut, lp, lpThenIR
        var id: String { rawValue }
        var label: String {
            switch self {
            case .byTarget: "By target (each target's own filter)"
            case .current: "Leave as is"
            case .ircut: "IR-cut"
            case .lp: "LP (light pollution)"
            case .lpThenIR: "LP, then IR-cut"
            }
        }
    }

    struct Settings: Equatable, Codable {
        var exposure: Double = 15
        var gain: Int = 200                  // what the Seestar itself uses, and what your dark library is shot at
        var filterMode: FilterMode = .byTarget
        var lpHours: Double = 3              // with .lpThenIR: hours of LP from the start of the run
        var autoDarks = true                 // shoot darks when the sensor leaves the temperature range of your darks
        var darkFrames = 10
    }

    var state: State = .idle
    var plan: NightPlan?
    var activity = ""                 // what it's doing right now, for the UI
    var currentTarget: String?
    var framesSaved = 0
    var framesByTarget: [String: Int] = [:]
    var lastSaved: URL?
    var lastOffset: Double?
    // Quick-look running stack per target, so you can watch each one build up.
    var stackPreview: CGImage?
    var stackTarget: String?
    var stackFrames = 0
    var stackRejected = 0
    var stackSeconds = 0.0
    private var stacks: [String: LiveStacker] = [:]
    var started: Date?
    var settings = PlanRunner.loadSettings() { didSet { UserDefaults.standard.set(try? JSONEncoder().encode(settings), forKey: "planRunSettings") } }
    var filterName: String?           // filter in use right now
    var takingDarks: (done: Int, total: Int)?
    /// Darks the library has at the run's gain, for the auto-dark check.
    var knownDarks: [DarkInfo] = []
    private var darksWanted: Double?  // sensor temperature that triggered a dark set
    private var filterIndex: Int?
    private var runTargets: [String: PlanTarget] = [:]
    /// Mosaic targets: their panel centres (fixed at the first visit), the panel being shot and since when.
    private var mosaicPanels: [String: [SkyCoord]] = [:]
    private var panelIndex: [String: Int] = [:]
    private var panelSince: Date?
    private var currentPanel: Int?
    /// The sub length each target has been shot at, so a change mid-night is worth saying out loud.
    private var subLengths: [String: Double] = [:]
    /// Minutes each target has been imaged through LP this run, for targets that split LP then IR-cut.
    private(set) var lpMinutesShot: [String: Double] = [:]
    /// Noon of the night being run: a target's sub-length stretches are counted from it, like its set times.
    private var runNoon: Date?
    /// How long each mosaic panel is shot before moving to the next; panels take turns all night.
    static let panelDwell: TimeInterval = 10 * 60
    /// "M31 · panel 2 of 4" while shooting a mosaic.
    var panelLabel: String?

    static func loadSettings() -> Settings {
        UserDefaults.standard.data(forKey: "planRunSettings").flatMap { try? JSONDecoder().decode(Settings.self, from: $0) } ?? Settings()
    }

    /// The filter the run wants at a given moment (nil = leave whatever is in).
    func wantedFilter(at d: Date, target: PlanTarget? = nil) -> String? {
        switch settings.filterMode {
        case .byTarget: target.map { $0.filter(minutesShotLP: lpMinutesShot[$0.name] ?? 0) ?? "IR" } ?? "IR"
        case .current: nil
        case .ircut: "IR"
        case .lp: "LP"
        case .lpThenIR: d.timeIntervalSince(started ?? d) < settings.lpHours * 3600 ? "LP" : "IR"
        }
    }

    /// The sub length for a target right now: the stretch of its own schedule covering this moment ("10 s for
    /// the first hour, then 60 s"), or the run's sub length when it has none.
    func exposureSeconds(for target: String?, at d: Date = Date()) -> Double {
        let noon = runNoon ?? TimeSlot.noon(of: d)
        return SubLength.pick(target.flatMap { runTargets[$0]?.exposureSegments }, at: d, noon: noon, fallback: settings.exposure)
    }

    /// Most time a set of darks may take, in minutes of exposure: with long subs it shoots fewer frames
    /// (300 s subs → 2 darks) rather than parking the night for most of an hour.
    static let darkMinutesMax: Double = 10

    /// How many darks a set takes: `darkFrames`, or fewer when that would run past `darkMinutesMax`.
    var darkCount: Int {
        min(settings.darkFrames, max(1, Int(Self.darkMinutesMax * 60 / max(1, settings.exposure) + 1e-9)))
    }

    /// Temperature range your darks cover at the run's gain.
    var darkRange: ClosedRange<Double>? {
        let t = DarkLibrary.matching(gain: settings.gain, in: knownDarks).map(\.temperature)
        guard let lo = t.min(), let hi = t.max() else { return nil }
        return lo...hi
    }

    func refreshDarks() {
        let lib = library()
        Task { knownDarks = await Task.detached(priority: .utility) { lib.darks() }.value }
    }

    var isActive: Bool { state == .running || state == .closing }

    private let live: LiveModel
    private let library: () -> Library
    private let onFrame: () -> Void
    private var task: Task<Void, Never>?
    private var closeWhenStopped = true
    private var sleepActivity: NSObjectProtocol?

    init(live: LiveModel, library: @escaping () -> Library, onFrame: @escaping () -> Void) {
        self.live = live; self.library = library; self.onFrame = onFrame
        refreshDarks()
    }

    // MARK: Control

    func start(_ plan: NightPlan, targets: [PlanTarget]) {
        guard !isActive, let rig = live.rig else { return }
        self.plan = plan
        state = .running; started = Date(); framesSaved = 0; framesByTarget = [:]; currentTarget = nil
        stacks = [:]; stackPreview = nil; stackTarget = nil; stackFrames = 0; stackRejected = 0; stackSeconds = 0
        darksWanted = nil; takingDarks = nil; filterIndex = nil; filterName = nil
        runNoon = TimeSlot.noon(of: plan.start); subLengths = [:]; lpMinutesShot = [:]
        refreshDarks()
        closeWhenStopped = true
        // Keep the Mac awake all night; a sleeping Mac can't close the arm.
        sleepActivity = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled, .userInitiated],
                                                               reason: "Running the night plan on the telescope")
        live.note("Plan started: \(plan.blocks.count) block\(plan.blocks.count == 1 ? "" : "s"), arm closes at \(Fmt.time(plan.end))")
        let coords = Dictionary(targets.map { ($0.name, $0.aim) }, uniquingKeysWith: { a, _ in a })
        mosaicPanels = [:]; panelIndex = [:]; panelSince = nil; currentPanel = nil; panelLabel = nil
        runTargets = Dictionary(targets.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        task = Task {
            var outcome = "Plan finished"
            do {
                try await execute(plan, coords: coords, rig: rig)
            } catch is CancellationError {
                outcome = "Plan stopped"
            } catch {
                outcome = "Plan failed: \(error.localizedDescription)"
                live.note(outcome, error: true)
            }
            live.cancelExposure()
            if closeWhenStopped {
                state = .closing
                // A fresh Task: the close must not inherit this task's cancellation.
                let closed = await Task { await self.closeArmReliably(rig) }.value
                outcome += closed ? " · arm closed" : " · COULD NOT CONFIRM THE ARM CLOSED"
            } else {
                outcome += " · arm left open"
                live.note("Arm left open at your request", error: true)
            }
            live.note(outcome, error: outcome.contains("COULD NOT"))
            activity = ""
            currentTarget = nil
            state = .finished(outcome)
            if let a = sleepActivity { ProcessInfo.processInfo.endActivity(a); sleepActivity = nil }
        }
    }

    /// A short run on whatever's clear right now, then close the arm. Proves the whole chain end to end.
    func startTest(targets: [PlanTarget], minutes: Double = 5) {
        let minutes = UserDefaults.standard.double(forKey: "testMinutes") > 0 ? UserDefaults.standard.double(forKey: "testMinutes") : minutes
        guard let site = live.status?.site ?? live.horizon?.site else { live.note("No site location yet", error: true); return }
        var o = NightPlanner.Options()
        o.endAt = Date().addingTimeInterval(minutes * 60)
        o.step = 60; o.minBlockMinutes = 1
        let p = NightPlanner.plan(targets: targets, site: site, horizon: live.horizon, options: o)
        guard !p.blocks.isEmpty else { live.note("Nothing on the list is in clear sky right now", error: true); return }
        start(p, targets: targets)
    }

    /// Stop imaging and fold the arm (the normal way to end early).
    func stopAndClose() { closeWhenStopped = true; task?.cancel() }
    /// Stop imaging but leave the arm where it is.
    func stopLeaveOpen() { closeWhenStopped = false; task?.cancel() }

    // MARK: The loop

    private var needsRecentre = false

    /// Plate-solve, sync and re-slew until the target is centred. A failure isn't fatal (clouds, a branch):
    /// we image anyway and the per-frame check tries again later.
    private func centre(_ rig: SeestarRig, on coord: SkyCoord, name: String) async throws {
        activity = "Centring \(name) (plate solving)"
        let live = self.live
        do {
            // The LP filter passes far less light, so give the plate solver a longer look.
            let r = try await Centering.center(rig: rig, on: coord, exposure: filterName == "LP" ? 10 : 4, gain: settings.gain,
                                               waitForSlew: { try await $0.waitWhileSlewing() },
                                               log: { msg in Task { @MainActor in live.note(msg) } })
            lastOffset = r.offsetDegrees
            live.note(r.centred ? String(format: "%@ centred to %.2f°", name, r.offsetDegrees)
                                : String(format: "Couldn't centre %@ (still %.2f° off) — imaging anyway", name, r.offsetDegrees),
                      error: !r.centred)
        } catch is CancellationError { throw CancellationError() }
        catch { live.note("Centring \(name) failed: \(error.localizedDescription) — imaging anyway", error: true) }
    }

    private func execute(_ plan: NightPlan, coords: [String: SkyCoord], rig: SeestarRig) async throws {
        var consecutiveFailures = 0
        while Date() < plan.end {
            try Task.checkCancellation()
            let now = Date()
            guard let block = plan.blocks.first(where: { $0.start <= now && now < $0.end }) else {
                guard let next = plan.blocks.first(where: { $0.start > now }) else { return }   // nothing left tonight
                activity = "Waiting for \(next.target) at \(Fmt.time(next.start))"
                try await Task.sleep(for: .seconds(min(30, max(1, next.start.timeIntervalSinceNow))))
                continue
            }
            guard var coord = coords[block.target] else { throw AlpacaError.badResponse("no coordinates for \(block.target)") }
            // A mosaic moves round its panels, a few minutes on each.
            var panel: Int? = nil
            if let panels = panels(for: block.target, rig: rig), panels.count > 1 {
                var k = panelIndex[block.target] ?? 0
                if currentTarget == block.target, let since = panelSince, Date().timeIntervalSince(since) >= Self.panelDwell {
                    k = (k + 1) % panels.count
                }
                panelIndex[block.target] = k
                panel = k; coord = panels[k]
                panelLabel = "\(block.target) · panel \(k + 1) of \(panels.count)"
            } else { panelLabel = nil }
            try await applyFilter(rig, target: runTargets[block.target])
            if let t = darksWanted {
                try await takeDarks(rig, temperature: t)
                needsRecentre = currentTarget != nil       // a few minutes passed; check we're still on target
            }
            if currentTarget != block.target || currentPanel != panel {
                let what = panelLabel ?? block.target
                activity = "Slewing to \(what)"
                live.note("Slewing to \(what)")
                try await rig.slew(to: coord)
                try await rig.waitWhileSlewing()
                try await rig.ensureTracking()
                try await Task.sleep(for: .seconds(3))      // let the mount settle before the first sub
                try await centre(rig, on: coord, name: what)
                currentTarget = block.target; currentPanel = panel; panelSince = Date()
                needsRecentre = false
                live.note(panel == nil ? "On \(block.target) until \(Fmt.time(block.end))"
                                       : "On \(what) for \(Int(Self.panelDwell / 60)) min")
            } else if needsRecentre {
                try await centre(rig, on: coord, name: block.target)
                needsRecentre = false
            }
            let remaining = block.end.timeIntervalSinceNow
            // This target's sub length for this moment (not the moment the loop started: a slew or a set of
            // darks may have carried past the end of a stretch): its own stretch, else the run's setting.
            let sub = exposureSeconds(for: block.target)
            if subLengths[block.target] != sub {
                if let prev = subLengths[block.target] {
                    live.note("\(block.target): subs now \(sub.formatted()) s (was \(prev.formatted()) s)")
                }
                subLengths[block.target] = sub
            }
            if remaining < sub + 2 {          // not enough time for another full sub
                try await Task.sleep(for: .seconds(max(0.5, remaining)))
                continue
            }
            activity = "\(block.target)\(filterName.map { " (\($0))" } ?? ""): exposing \(sub.formatted()) s (frame \(framesByTarget[block.target, default: 0] + 1))"
            let shotStart = Date(), throughLP = filterName == "LP"
            // Time on a target through LP counts towards its LP length (exposure and download, not slews).
            defer {
                if throughLP, runTargets[block.target]?.splitsFilters == true {
                    lpMinutesShot[block.target, default: 0] += Date().timeIntervalSince(shotStart) / 60
                }
            }
            do {
                let e = try await rig.expose(.telephoto, seconds: sub, gain: settings.gain, object: block.target)
                consecutiveFailures = 0
                // The camera can't expose while we're downloading, so start the next sub right away and do
                // the saving, preview and plate-solve check in parallel with it.
                let target = block.target, c = coord
                Task { await self.process(e, target: target, coord: c, panel: panel) }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                consecutiveFailures += 1
                live.note("Frame failed (\(consecutiveFailures)): \(error.localizedDescription)", error: true)
                if consecutiveFailures >= 5 { throw error }
                try await Task.sleep(for: .seconds(5))
            }
        }
    }

    /// Put in the filter the plan wants now.
    private func applyFilter(_ rig: SeestarRig, target: PlanTarget?) async throws {
        if filterIndex == nil { filterIndex = await rig.currentFilter(); filterName = filterIndex.flatMap(rig.filterName) }
        guard let want = wantedFilter(at: Date(), target: target), let idx = rig.filterIndex(want), idx != filterIndex else { return }
        activity = "Switching to the \(want) filter"
        live.note("Switching to the \(want == "IR" ? "IR-cut" : want) filter")
        try await rig.setFilter(idx)
        filterIndex = idx; filterName = want
    }

    /// Shoot a master dark at the run's exposure and gain through the built-in dark filter (the arm stays put).
    private func takeDarks(_ rig: SeestarRig, temperature t: Double) async throws {
        let range = darkRange.map { String(format: "%.1f–%.1f °C", $0.lowerBound, $0.upperBound) } ?? "none yet"
        live.note(String(format: "Sensor at %.1f °C; your gain-%d darks cover %@ — taking %d darks", t, settings.gain, range, darkCount))
        let n = darkCount
        takingDarks = (0, n)
        activity = "Taking darks (0 of \(n))"
        defer { takingDarks = nil; darksWanted = nil }
        do {
            let info = try await DarkCapture.capture(rig: rig, exposure: settings.exposure, gain: settings.gain, frames: n,
                                                     darksDir: library().darksDir) { p in
                Task { @MainActor in self.takingDarks = (p.done, p.total); self.activity = "Taking darks (\(p.done) of \(p.total))" }
            }
            knownDarks.append(info)
            live.note(String(format: "Master dark saved (%d × %.0f s at %.1f °C)", n, settings.exposure, info.temperature))
        } catch is CancellationError { throw CancellationError() }
        catch {
            live.note("Taking darks failed: \(error.localizedDescription) — carrying on", error: true)
            // Don't retry every frame: pretend this temperature is covered for now.
            knownDarks.append(DarkInfo(url: URL(fileURLWithPath: "/dev/null"), exposure: settings.exposure, temperature: t, date: nil, gain: settings.gain))
        }
        filterIndex = await rig.currentFilter()
    }

    /// Save one frame to the library, show it, and check it's still on target. Runs alongside the next exposure.
    private func process(_ e: RigExposure, target: String, coord: SkyCoord, panel: Int?) async {
        let frame = await Task.detached(priority: .userInitiated) { LiveModel.makeFrame(e, .telephoto) }.value
        live.lastFrame = frame
        if frame.looksBlank { live.note("Blank frame from the camera — skipped", error: true); return }
        let thumb = frame.preview.flatMap { ImageExport.jpegData($0, quality: 0.7) }
        let lib = library()
        do {
            let url = try await Task.detached(priority: .userInitiated) { try lib.addLiveFrame(e, target: target, mosaic: panel != nil, thumbnail: thumb) }.value
            framesSaved += 1; framesByTarget[target, default: 0] += 1; lastSaved = url
            onFrame()
            addToLiveStack(e, target: target, panel: panel)
            if settings.autoDarks, darksWanted == nil, let t = e.header.temperature,
               DarkLibrary.needsDarks(temperature: t, gain: settings.gain, in: knownDarks) {
                darksWanted = t
            }
        } catch {
            live.note("Couldn't save a frame: \(error.localizedDescription)", error: true)
            return
        }
        // If tracking has walked the target off-centre, re-centre before a later sub.
        if let actual = try? await Task.detached(priority: .utility, operation: { try Centering.solve(e, searchRadius: 3) }).value {
            let off = actual.separation(coord)
            lastOffset = off
            if off > 0.15, currentTarget == target, currentPanel == panel {
                needsRecentre = true
                live.note(String(format: "Drifted %.2f° off %@ — re-centring", off, target))
            }
        }
    }

    private func addToLiveStack(_ e: RigExposure, target: String, panel: Int?) {
        let filter = e.header.string("FILTER") ?? ""
        let key = target + "|" + filter + "|" + (panel.map(String.init) ?? "")
        let st = stacks[key] ?? LiveStacker(target: target)
        stacks[key] = st
        Task {
            let snap = await Task.detached(priority: .utility) { () -> (CGImage?, LiveStacker.Snapshot?, String?) in
                var why: String? = nil
                if case .rejected(let w) = st.add(e) { why = w }
                guard let s = st.snapshot() else { return (nil, nil, why) }
                return (ImageExport.cgImage(s.image.downsampled(maxEdge: 1400)), s, why)
            }.value
            // Trailed frames are worth a line in the log (wind, a bump, tracking); the rest are routine.
            if let why = snap.2, why.hasPrefix("trailed") { live.note("\(target): frame left out of the live stack — \(why)") }
            // Only show the target we're on (an older frame finishing late mustn't flip the view back).
            guard let s = snap.1, (target == currentTarget && panel == currentPanel) || currentTarget == nil else { return }
            let name = panel.map { "\(target) · panel \($0 + 1)" } ?? target
            stackPreview = snap.0; stackTarget = filter.isEmpty ? name : "\(name) · \(filter == "IRCUT" ? "IR-cut" : filter)"
            stackFrames = s.frames; stackRejected = s.rejected; stackSeconds = s.seconds
        }
    }

    /// Panel centres for a framed target, worked out once per run with the frame turned the way the scope
    /// holds it now (alt-az: towards the zenith; wedge: along declination).
    private func panels(for name: String, rig: SeestarRig) -> [SkyCoord]? {
        if let p = mosaicPanels[name] { return p }
        guard let t = runTargets[name], let f = t.framing, let site = live.status?.site ?? live.horizon?.site else { return nil }
        let fa = Framing.frameAngle(t.aim, site: site, date: Date(), equatorial: rig.polarAligned)
        let p = f.panels(t.coord, frameAngle: fa)
        mosaicPanels[name] = p
        if p.count > 1 { live.note("\(name): \(p.count)-panel mosaic, \(Int(Self.panelDwell / 60)) min per panel in turn") }
        return p
    }

    // MARK: Closing the arm

    /// Park until the scope reports the arm folded. Retries for up to ~15 minutes, reconnecting if the
    /// connection dropped. Returns whether the fold was confirmed.
    private func closeArmReliably(_ original: SeestarRig) async -> Bool {
        var rig = original
        let deadline = Date().addingTimeInterval(15 * 60)
        var attempt = 0
        while Date() < deadline {
            attempt += 1
            activity = attempt == 1 ? "Closing the arm" : "Closing the arm (attempt \(attempt))"
            live.note(activity + "…")
            do {
                _ = try? await rig.client.put("camera/0", "abortexposure", timeout: 5)
                try await rig.closeArm()
                try await rig.waitWhileSlewing(limit: 180)
                // Park returns before the fold is fully done on some firmware; give it a moment, then verify.
                for _ in 0..<20 {
                    let s = await rig.status()
                    if s.armClosed { live.note("Arm closed ✓ (altitude \(String(format: "%.1f", s.altitude ?? 0))°)"); return true }
                    try await Task.sleep(for: .seconds(3))
                }
                live.note("Park finished but the arm doesn't read as folded yet", error: true)
            } catch {
                live.note("Close attempt \(attempt) failed: \(error.localizedDescription)", error: true)
                // Connection trouble: reconnect to the same server before retrying.
                let fresh = SeestarRig(server: rig.client.server)
                if (try? await fresh.connect()) != nil { rig = fresh; live.note("Reconnected to the telescope") }
            }
            try? await Task.sleep(for: .seconds(20))
        }
        return false
    }
}
