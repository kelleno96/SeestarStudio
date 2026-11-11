import SwiftUI
import StudioCore
import Observation

@MainActor @Observable
final class StackJob: Identifiable {
    enum State: Equatable { case running, done, failed, cancelled }

    let id = UUID()
    let target: String
    let title: String
    let sessions: [SessionRecord]
    let settings: StackSettings
    let mosaic: Bool
    let started = Date()
    private let library: Library
    let cancelToken = CancelToken()

    var state: State = .running
    var phase: StackPhase = .analyzing
    var fraction: Double = 0
    var message = "Starting…"
    var preview: NSImage?
    var reports: [FrameReport] = []
    var result: StackRecord?
    var allResults: [StackRecord] = []
    var note: String?
    var stepIndex = 0
    var stepCount = 1
    var error: String?
    var finished: Date?
    var onFinish: (() -> Void)?

    init(target: String, title: String, sessions: [SessionRecord], settings: StackSettings, library: Library, mosaic: Bool = false) {
        self.target = target; self.title = title; self.sessions = sessions; self.settings = settings
        self.library = library; self.mosaic = mosaic
    }

    var frameCount: Int { sessions.reduce(0) { $0 + $1.frameCount } }

    var overallFraction: Double {
        // Weight phases roughly by how long they take.
        let w: [StackPhase: (Double, Double)] = [.analyzing: (0, 0.3), .selecting: (0.3, 0.32), .registering: (0.32, 0.36),
                                                 .warping: (0.36, 0.8), .integrating: (0.8, 0.95), .drizzling: (0.8, 0.95),
                                                 .finishing: (0.95, 1), .done: (1, 1)]
        let (a, b) = w[phase] ?? (0, 1)
        let within = mosaic ? fraction : a + (b - a) * fraction
        return (Double(stepIndex) + within) / Double(max(1, stepCount))
    }

    func start() {
        let lib = library, target = target, sessions = sessions, settings = settings, mosaic = mosaic, title = title, token = cancelToken
        Task.detached(priority: .userInitiated) { [weak self] in
            var lastUI = Date.distantPast
            do {
                let out = try StackRunner.runAll(library: lib, target: target, sessions: sessions, settings: settings, mosaic: mosaic,
                                                 title: title, cancel: token) { p in
                    let now = Date()
                    let important = p.preview != nil || p.reports != nil || p.phase == .done
                    guard important || now.timeIntervalSince(lastUI) > 0.1 else { return }
                    lastUI = now
                    let img: NSImage? = p.preview.flatMap { pv in
                        ImageExport.cgImage(Stretch.auto(pv)).map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
                    }
                    Task { @MainActor in
                        guard let self else { return }
                        self.phase = p.phase; self.fraction = p.fraction; self.message = p.message
                        self.stepIndex = p.stepIndex; self.stepCount = p.stepCount
                        if let img { self.preview = img }
                        if let r = p.reports { self.reports = r }
                    }
                }
                let rec = out.final
                await MainActor.run {
                    guard let self else { return }
                    self.result = rec
                    self.allResults = out.all
                    self.note = out.note
                    self.stepIndex = 0; self.stepCount = 1
                    self.state = .done
                    self.phase = .done
                    self.fraction = 1
                    self.finished = Date()
                    self.message = out.all.count > 1
                        ? "Made \(out.all.count) stacks · \(rec.title) · \(Fmt.duration(rec.totalExposure)) integration"
                        : "Stacked \(rec.frameCount) frames · \(Fmt.duration(rec.totalExposure)) integration"
                    if self.reports.isEmpty { self.reports = StackRunner.reports(for: rec) }
                    if let p = rec.preview, let img = NSImage(contentsOf: p) { self.preview = img }
                    self.onFinish?()
                    NSApp.requestUserAttention(.informationalRequest)
                }
            } catch {
                await MainActor.run {
                    guard let self else { return }
                    self.finished = Date()
                    if error is CancellationError || token.isCancelled { self.state = .cancelled; self.message = "Cancelled" }
                    else { self.state = .failed; self.error = error.localizedDescription; self.message = error.localizedDescription }
                    self.onFinish?()
                }
            }
        }
    }

    func cancel() { cancelToken.cancel() }
}
