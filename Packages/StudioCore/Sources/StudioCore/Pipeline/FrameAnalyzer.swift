import Foundation

/// Measure frame quality without stacking (for the session inspector).
public enum FrameAnalyzer {
    public static func measure(_ frames: [StackFrame], cancel: CancelToken, progress: @escaping (Double, FrameReport) -> Void) {
        var s = StackSettings()
        s.calibration.optimizeDarkScale = false
        let st = Stacker(settings: s, cacheDir: FileManager.default.temporaryDirectory, cancel: cancel) { _ in }
        let lock = NSLock()
        var done = 0
        DispatchQueue.concurrentPerform(iterations: 6) { wk in
            var i = wk
            while i < frames.count {
                if cancel.isCancelled { return }
                let f = frames[i]
                var rep = FrameReport(name: f.url.lastPathComponent, url: f.url, date: nil, exposure: 0, temperature: 0, metrics: nil,
                                      dark: nil, darkScale: nil, transform: nil, rotation: nil, registrationRMS: nil,
                                      photometricScale: nil, weight: nil, accepted: true, reason: nil)
                if let (rgb, h, _, dk, k, _) = try? st.prepare(f) {
                    rep.date = h.dateObs; rep.exposure = h.exposure ?? 0; rep.temperature = h.temperature ?? 0
                    rep.dark = dk?.url.lastPathComponent; rep.darkScale = k
                    let (stars, bg) = StarDetector.detect(rgb.luminance(), maxStars: 1500)
                    rep.metrics = StarDetector.metrics(stars: stars, background: bg)
                } else { rep.accepted = false; rep.reason = "Unreadable" }
                lock.lock(); done += 1; let fr = Double(done) / Double(frames.count); lock.unlock()
                progress(fr, rep)
                i += 6
            }
        }
    }
}
