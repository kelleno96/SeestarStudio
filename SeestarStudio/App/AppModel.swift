import SwiftUI
import StudioCore
import Observation

enum SidebarItem: Hashable {
    case targets, stacks, atlas, survey, device, live, skyplan, activity, target(String)
}

@MainActor @Observable
final class AppModel {
    var library: Library
    var targets: [TargetSummary] = []
    var stacks: [StackRecord] = []
    var selection: SidebarItem? = .targets
    var mountedDevice: URL? = nil
    var deviceScan: DeviceScan? = nil
    var scanning = false
    var importer = ImportState()
    var jobs: [StackJob] = []
    let live = LiveModel()
    var runner: PlanRunner!
    let planner: PlanModel
    var agentServer: AgentServer?
    var showImportSheet = false
    var errorMessage: String? = nil
    var revision = 0          // bump to refresh views that read the library directly

    private var volumeObservers: [NSObjectProtocol] = []

    init() {
        let root = UserDefaults.standard.string(forKey: "libraryRoot").map { URL(fileURLWithPath: $0) } ?? Library.defaultRoot
        do { library = try Library(root: root) }
        catch { library = try! Library(root: Library.defaultRoot) }
        planner = PlanModel(live: live)
        refresh()
        live.horizonURL = library.root.appendingPathComponent("horizon.json")
        runner = PlanRunner(live: live, library: { [unowned self] in self.library }, onFrame: { [weak self] in self?.refresh() })
        live.onStop = { [weak self] in self?.runner.stopLeaveOpen() }
        // Testing hook: `-screen atlas|stacks|device|activity|target:<name>`
        if let sc = UserDefaults.standard.string(forKey: "screen") {
            switch sc {
            case "atlas": selection = .atlas
            case "survey": selection = .survey
            case "stacks": selection = .stacks
            case "device": selection = .device
            case "live": selection = .live
            case "skyplan": selection = .skyplan
            case "activity": selection = .activity
            default: if sc.hasPrefix("target:") { selection = .target(String(sc.dropFirst(7))) }
            }
        }
        agentServer = AgentServer(model: self)
        if UserDefaults.standard.object(forKey: "agentEnabled") as? Bool ?? true { agentServer?.start() }
        if UserDefaults.standard.bool(forKey: "liveConnect") { live.connect() }   // testing hook
        if let only = UserDefaults.standard.string(forKey: "testPlan") {          // testing hook: `-testPlan "M 31"`
            Task { @MainActor in
                while live.status?.site == nil { try? await Task.sleep(for: .seconds(1)) }
                let t = PlanStore.load().filter { only.isEmpty || $0.name == only }
                runner.startTest(targets: t)
            }
        }
        if UserDefaults.standard.bool(forKey: "noDevice") { return }
        detectDevice()
        let nc = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            volumeObservers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.detectDevice() }
            })
        }
    }

    func refresh() {
        targets = library.targets()
        stacks = library.allStacks()
        revision += 1
    }

    func changeLibrary(to url: URL) {
        do {
            library = try Library(root: url)
            live.horizonURL = url.appendingPathComponent("horizon.json")
            UserDefaults.standard.set(url.path, forKey: "libraryRoot")
            refresh()
        } catch { errorMessage = error.localizedDescription }
    }

    // MARK: Device

    func detectDevice() {
        let roots = SeestarDevice.mountedRoots()
        let newRoot = roots.first
        let changed = newRoot != mountedDevice
        mountedDevice = newRoot
        if newRoot == nil { deviceScan = nil }
        if changed, let r = newRoot { scan(r, autoShow: true) }
    }

    func scan(_ root: URL, autoShow: Bool = false) {
        scanning = true
        let lib = library
        Task.detached(priority: .userInitiated) {
            let s = SeestarDevice.scan(root: root, library: lib)
            await MainActor.run {
                self.deviceScan = s
                self.scanning = false
                if autoShow && (s.newFrameCount > 0 || !s.seestarStacks.isEmpty) && !self.importer.running {
                    self.showImportSheet = true
                }
            }
        }
    }

    func startImport(_ ids: Set<String>) {
        guard let scan = deviceScan, !importer.running else { return }
        importer = ImportState()
        importer.running = true
        let token = importer.cancel
        let lib = library
        Task.detached(priority: .userInitiated) {
            do {
                var last = Date.distantPast
                let n = try SeestarDevice.importScan(scan, sessions: ids, library: lib, cancel: token) { p in
                    if Date().timeIntervalSince(last) > 0.15 || p.fraction >= 1 {
                        last = Date()
                        Task { @MainActor in self.importer.progress = p }
                    }
                }
                await MainActor.run {
                    self.importer.running = false
                    self.importer.finishedMessage = "Imported \(n) frames"
                    self.refresh()
                    if let r = self.mountedDevice { self.scan(r) }
                }
            } catch {
                await MainActor.run {
                    self.importer.running = false
                    self.importer.finishedMessage = error is CancellationError ? "Import cancelled" : "Import failed: \(error.localizedDescription)"
                    self.refresh()
                }
            }
        }
    }

    func importFolder(_ url: URL) {
        mountedDevice = mountedDevice ?? url
        scan(url, autoShow: true)
        showImportSheet = true
    }

    // MARK: Stacking

    @discardableResult
    func startStack(target: String, sessions: [SessionRecord], settings: StackSettings, title: String) -> StackJob {
        let job = StackJob(target: target, title: title, sessions: sessions, settings: settings, library: library)
        jobs.insert(job, at: 0)
        job.onFinish = { [weak self] in self?.refresh() }
        job.start()
        return job
    }

    @discardableResult
    func startMosaic(target: String, sessions: [SessionRecord], settings: StackSettings) -> StackJob {
        let job = StackJob(target: target, title: "\(target) mosaic", sessions: sessions, settings: settings, library: library, mosaic: true)
        jobs.insert(job, at: 0)
        job.onFinish = { [weak self] in self?.refresh() }
        job.start()
        return job
    }

    var runningJobs: Int { jobs.filter { $0.state == .running }.count }
}

@Observable
final class ImportState {
    var running = false
    var progress = ImportProgress(fraction: 0, message: "", bytesPerSecond: 0)
    var finishedMessage: String? = nil
    let cancel = CancelToken()
}
