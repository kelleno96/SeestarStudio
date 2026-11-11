import Foundation
import StudioCore

let args = CommandLine.arguments
func t() -> Double { Date().timeIntervalSince1970 }

if args.count > 1 && args[1] == "match" {
    let dir = URL(fileURLWithPath: args[2])
    let darks = DarkLibrary.scan(URL(fileURLWithPath: args[3]))
    let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        .filter { $0.pathExtension == "fit" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    var refStars: [(Double, Double)] = []
    for (k, f) in files.prefix(Int(args[4]) ?? 5).enumerated() {
        var t0 = t()
        let (raw, h) = try FITS.read(f)
        let tRead = t() - t0; t0 = t()
        let d = DarkLibrary.best(for: h.exposure ?? 10, temperature: h.temperature ?? 20, in: darks)!
        let md = try MasterDark(info: d, bias: 2065 / 65535)
        let (cal, k2) = Calibrator.calibrate(raw, lightTemperature: h.temperature ?? 20, dark: md, pattern: BayerPattern("GRBG"), options: .init())
        let tCal = t() - t0; t0 = t()
        let rgb = GPU.shared.debayer(cal, pattern: "GRBG")
        let lum = rgb.luminance()
        let tDb = t() - t0; t0 = t()
        let (stars, bg) = StarDetector.detect(lum)
        let m = StarDetector.metrics(stars: stars, background: bg)
        let tDet = t() - t0; t0 = t()
        let pts = stars.map { ($0.x, $0.y) }
        if k == 0 { refStars = pts; print("ref \(f.lastPathComponent) dark=\(d.url.lastPathComponent) k=\(k2)") }
        let r = StarMatcher.match(from: pts, to: refStars)
        let tM = t() - t0
        if let r, k > 0 {
            var e = [Double]()
            for (i, j) in r.pairs where i < 150 { let (x, y) = r.transform.apply(pts[i].0, pts[i].1); e.append(hypot(x - refStars[j].0, y - refStars[j].1)) }
            print(String(format: "   bright-star rms %.3f px over %d", sqrt(e.map { $0 * $0 }.reduce(0, +) / Double(max(1, e.count))), e.count))
        }
        print(String(format: "%@ stars=%d fwhm=%.2f ecc=%.2f bg=%.4f noise=%.5f | rot=%.3f° dx=%.1f dy=%.1f inl=%d rms=%.3f | read %.2f cal %.2f deb %.2f det %.2f match %.2f",
                     f.lastPathComponent, m.starCount, m.fwhm, m.eccentricity, m.background, m.noise,
                     r?.transform.rotationDegrees ?? .nan, r?.transform.c ?? .nan, r?.transform.f ?? .nan, r?.inliers ?? 0, r?.rms ?? .nan,
                     tRead, tCal, tDb, tDet, tM))
    }
}

if args.count > 1 && args[1] == "debayer" {
    let (raw, _) = try FITS.read(URL(fileURLWithPath: args[2]))
    let rgb = GPU.shared.debayer(raw, pattern: "GRBG")
    try FITS.write(rgb, to: URL(fileURLWithPath: args[3]))
    let (stars, bg) = StarDetector.detect(rgb.luminance())
    for s in stars.prefix(8) { print(String(format: "x=%.2f y=%.2f peak=%.4f fwhm=%.2f hfr=%.2f sat=%d noise=%.5f", s.x, s.y, s.peak, s.fwhm, s.hfr, s.saturated ? 1 : 0, bg.noise)) }
}

if args.count > 1 && args[1] == "stack" {
    let dir = URL(fileURLWithPath: args[2])
    let darks = DarkLibrary.scan(URL(fileURLWithPath: args[3]))
    let out = URL(fileURLWithPath: args[4])
    let limit = args.count > 5 ? Int(args[5]) ?? 10000 : 10000
    var settings = StackSettings()
    if args.count > 6 { settings.drizzle = Int(args[6]) ?? 1 }
    if ProcessInfo.processInfo.environment["DARKMODE"] == "nearest" { settings.calibration.darkMode = .nearest }
    if ProcessInfo.processInfo.environment["DARKOPT"] == "0" { settings.calibration.optimizeDarkScale = false }
    let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        .filter { $0.pathExtension == "fit" }.sorted { $0.lastPathComponent < $1.lastPathComponent }.prefix(limit)
    var lastPhase = ""
    let st = Stacker(settings: settings, cacheDir: out.deletingLastPathComponent().appendingPathComponent("cache"), cancel: CancelToken()) { p in
        if p.phase.rawValue != lastPhase { lastPhase = p.phase.rawValue; print("[\(p.phase.rawValue)] \(p.message)") }
    }
    let r = try st.run(files.map { StackFrame(url: $0, darks: darks) })
    for rep in r.reports where !rep.accepted { print("  rejected \(rep.name): \(rep.reason ?? "")") }
    print(String(format: "done in %.1fs: %d frames, ref %@, crop %@, size %dx%d", r.elapsed, r.reports.filter { $0.accepted }.count, r.referenceName, String(describing: r.crop), r.image.width, r.image.height))
    try FITS.write(r.image, header: r.header, to: out)
    let darks2 = Set(r.reports.compactMap { $0.dark }).count
    let ks = r.reports.compactMap { $0.darkScale }
    // Background noise of the result (luminance, sigma-clipped) — lower is better.
    let (_, sky) = Stats.clippedMedianSigma(Stats.sample(r.image.luminance()), kappa: 2.5)
    print(String(format: "result sky noise %.3f ADU · %d distinct darks · dark scale %.2f–%.2f", sky * 65535, darks2, ks.min() ?? 0, ks.max() ?? 0))
    let prev = Stretch.auto(r.image.downsampled(maxEdge: 1600), linked: false)
    try ImageExport.write(ImageExport.cgImage(prev)!, to: out.deletingPathExtension().appendingPathExtension("jpg"), type: .jpeg)
    let rej = r.rejectionMap.downsampled(maxEdge: 1600)
    var rv = rej; rv.mapInPlace { min(1, $0 * 8) }
    try ImageExport.write(ImageExport.cgImage(rv)!, to: out.deletingPathExtension().appendingPathExtension("rej.jpg"), type: .jpeg)
}

if args.count > 1 && args[1] == "solve" {
    let (img0, h) = try FITS.read(URL(fileURLWithPath: args[2]))
    var hint = h
    var img = img0
    if img.channels == 1, let p = h.bayerPattern { img = GPU.shared.debayer(img, pattern: p) }
    let t0 = Date()
    if let truth = WCS(header: h) {
        print("existing WCS center", truth.pixelToSky(Double(img.width)/2, Double(img.height)/2), "scale", truth.pixelScale, "rot", truth.rotation)
        for k in ["CRVAL1","CRVAL2","CD1_1","CTYPE1"] { hint.remove(k) }
    }
    do {
        let s = try PlateSolver.solve(img, hint: hint)
        print(String(format: "solved in %.2fs: %d stars rms %.2f\" scale %.3f rot %.2f", Date().timeIntervalSince(t0), s.matchedStars, s.rmsArcsec, s.pixelScale, s.rotation), s.center)
        if let truth = WCS(header: h) {
            var worst = 0.0
            for (x, y) in [(0.0, 0.0), (Double(img.width), 0), (0, Double(img.height)), (Double(img.width), Double(img.height)), (Double(img.width)/2, Double(img.height)/2)] {
                worst = max(worst, truth.pixelToSky(x, y).separation(s.wcs.pixelToSky(x, y)) * 3600)
            }
            print(String(format: "max disagreement with existing WCS: %.1f arcsec", worst))
        }
        let cc = ColorCalibration.calibrate(img, mode: .photometric, solution: s)
        print("color:", cc.method, cc.factors)
        let objs = Catalogs.shared.deepSky(near: s.center, radius: 1).map { $0.label }
        print("objects in field:", objs.prefix(12))
    } catch { print("solve failed:", error) }
}

if args.count > 1 && args[1] == "e2e" {
    let lib = try Library(root: URL(fileURLWithPath: args[3]))
    let scan = SeestarDevice.scan(root: URL(fileURLWithPath: args[2]), library: lib)
    print("scan:", scan.sessions.map { "\($0.target) \($0.night) \($0.exposure)s \($0.filter) n=\($0.newFiles.count)" }, "darks", scan.darks.count, "stacks", scan.seestarStacks.count)
    let want = Set(scan.sessions.filter { args.count < 5 || $0.target == args[4] }.map { $0.id })
    let t0 = Date()
    let n = try SeestarDevice.importScan(scan, sessions: want, library: lib, cancel: CancelToken()) { _ in }
    print("imported \(n) frames in \(Date().timeIntervalSince(t0))s")
    for t in lib.targets() { print("target", t.name, t.sessionCount, t.frameCount, Int(t.totalExposure), t.filters, t.stackCount) }
    let target = args.count > 4 ? args[4] : lib.targets().first!.name
    let sessions = lib.sessions(target: target)
    let mosaic = sessions.contains { $0.isMosaic }
    var lastPhase = ""
    let rec = try StackRunner.run(library: lib, target: target, sessions: sessions, settings: StackSettings(), mosaic: mosaic, title: "test", cancel: CancelToken()) { p in
        if p.phase.rawValue != lastPhase { lastPhase = p.phase.rawValue; print("  [\(p.phase.rawValue)] \(p.message)") }
    }
    print("stack:", rec.fits.path, rec.frameCount, rec.totalExposure, rec.fwhm ?? -1, rec.ra ?? -1, rec.dec ?? -1)
    let h = try FITS.readHeader(rec.fits)
    print("solved:", WCS.hasSolution(h), h["SOLVSTAR"] ?? "-", h["SOLVRMS"] ?? "-")
}

if args.count > 1 && args[1] == "combine" {
    func load(_ p: String) throws -> (Image, FITSHeader) {
        var (i, h) = try FITS.read(URL(fileURLWithPath: p))
        if i.channels == 1, let pat = h.bayerPattern { i = GPU.shared.debayer(i, pattern: pat) }
        return (i, h)
    }
    let t0 = Date()
    let c = try StackCombiner(base: try load(args[2]), overlay: try load(args[3]))
    print(c.alignment, String(format: "%.2fs", Date().timeIntervalSince(t0)))
    for m in CombineMode.allCases {
        var o = CombineOptions(); o.mode = m
        let img = c.combine(o)
        let out = URL(fileURLWithPath: args[4] + "_\(m == .haRGB ? "hargb" : m == .lpLuminance ? "lum" : "hoo").jpg")
        try ImageExport.write(ImageExport.cgImage(Stretch.auto(img.downsampled(maxEdge: 900), linked: true))!, to: out, type: .jpeg)
    }
    print("ok")
}

if args.count > 1 && args[1] == "register" {
    let lib = try Library(root: URL(fileURLWithPath: args[2]))
    try lib.registerSeestarStack(URL(fileURLWithPath: args[3]), target: args[4])
    print("registered")
}

if args.count > 1 && args[1] == "stackall" {
    let lib = try Library(root: URL(fileURLWithPath: args[2]))
    let sessions = lib.sessions(target: args[3])
    print("sessions:", sessions.map { "\($0.night) \($0.filter) \($0.frameCount)" })
    var last = ""
    let out = try StackRunner.runAll(library: lib, target: args[3], sessions: sessions, settings: StackSettings(), mosaic: false,
                                     title: "all nights", cancel: CancelToken()) { p in
        let key = "\(p.stepIndex)/\(p.stepCount) \(p.phase.rawValue)"
        if key != last { last = key; print("  [\(key)] \(p.message)") }
    }
    print("final:", out.final.title, out.final.frameCount, out.final.totalExposure, "note:", out.note ?? "-")
    for r in out.all { print("  made:", r.title, r.frameCount) }
}

if args.count > 1 && args[1] == "darkmodel" {
    let darks = DarkLibrary.scan(URL(fileURLWithPath: args[2]))
    let t0 = Date()
    let m = try DarkModel.fit(darks)
    print(m.summary, String(format: "(fit %.1fs)", Date().timeIntervalSince(t0)))
    for t in [false, true] {
        print(t ? "--- with thermal term" : "--- two-term model")
        let vs = try DarkModel.leaveOneOut(darks, thermalTerm: t)
        for v in vs { print(v) }
        let wins = vs.filter { $0.modelRMS < $0.nearestRMS }.count, hot = vs.filter { $0.modelHotRMS < $0.nearestHotRMS }.count
        print("model better: all-pixels \(wins)/\(vs.count), hot-pixels \(hot)/\(vs.count); mean all \(String(format: "%.1f vs %.1f", vs.map(\.modelRMS).reduce(0,+)/Double(vs.count), vs.map(\.nearestRMS).reduce(0,+)/Double(vs.count))) hot \(String(format: "%.1f vs %.1f", vs.map(\.modelHotRMS).reduce(0,+)/Double(vs.count), vs.map(\.nearestHotRMS).reduce(0,+)/Double(vs.count)))")
    }
}
