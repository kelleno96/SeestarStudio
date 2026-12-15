import Foundation
import StudioCore
import ImageIO
import CoreGraphics

let args = CommandLine.arguments
func t() -> Double { Date().timeIntervalSince1970 }

// `studio-cli live status|expose <tele|wide> <seconds> <gain> <out.fits>` — talk to a Seestar over Alpaca.
// Read-only apart from taking an exposure; never moves the arm.
if args.count > 2 && args[1] == "live" {
    let sem = DispatchSemaphore(value: 0)
    Task {
        defer { sem.signal() }
        do {
            guard let server = await AlpacaDiscovery.discover().first else { print("no Alpaca server found"); return }
            print("found \(server.host):\(server.port)")
            let rig = SeestarRig(server: server)
            try await rig.connect()
            print("connected: \(rig.name), filters \(rig.filterNames)")
            let s = await rig.status()
            print(s)
            if args[2] == "expose" {
                let cam: RigCamera = args[3] == "wide" ? .wide : .telephoto
                let t0 = Date()
                let e = try await rig.expose(cam, seconds: Double(args[4]) ?? 1, gain: Int(args[5]) ?? 80)
                let px = e.cfa.data
                print(String(format: "got %dx%d in %.1fs  min %.4f max %.4f mean %.4f", e.cfa.width, e.cfa.height,
                             Date().timeIntervalSince(t0), px.min() ?? 0, px.max() ?? 0, px.reduce(0, +) / Float(px.count)))
                if args.count > 6 { try FITS.write(e.cfa, header: e.header, to: URL(fileURLWithPath: args[6]), depth: .uint16); print("wrote \(args[6])") }
            }
            if args[2] == "darks" {   // live darks <sec> <gain> <n> <dir>
                print("filter before:", await rig.currentFilter() ?? -1)
                let t0 = Date()
                let d = try await DarkCapture.capture(rig: rig, exposure: Double(args[3]) ?? 2, gain: Int(args[4]) ?? 200,
                                                      frames: Int(args[5]) ?? 3, darksDir: URL(fileURLWithPath: args[6])) { p in print("dark \(p.done)/\(p.total)") }
                print(String(format: "saved %@ (%.1f °C, gain %d) in %.0fs", d.url.path, d.temperature, d.gain ?? -1, Date().timeIntervalSince(t0)))
                print("filter after:", await rig.currentFilter() ?? -1)
                let (img, h) = try FITS.read(d.url)
                let px = img.data
                print(String(format: "master mean %.1f ADU, max %.0f; IMAGETYP %@", Double(px.reduce(0, +) / Float(px.count)) * 65535, Double(px.max() ?? 0) * 65535, h.string("IMAGETYP") ?? "?"))
                print("parsed:", DarkInfo.from(d.url).map { "\($0.exposure)s \($0.temperature)C gain \($0.gain ?? -1)" } ?? "nil")
                exit(0)
            }
            if args[2] == "survey" {   // live survey <outdir>: the full horizon sweep
                let out = URL(fileURLWithPath: args[3])
                try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
                let mapURL = out.appendingPathComponent("horizon.json"); let t0 = Date()
                let seg = SkyModel.isInstalled ? try SkySegmenter(weightsURL: SkyModel.localURL) : nil
                let map = try await HorizonSurvey.run(rig: rig, previous: HorizonMap.load(mapURL), saveFramesTo: out, segmenter: seg) { p in
                    print(String(format: "%6.1fs [%d/%d] %@", Date().timeIntervalSince(t0), p.index, p.total, p.message))
                }
                try map.map.save(mapURL)
                let prof = map.map.horizonProfile()
                print(String(format: "coverage %.1f%%", map.map.coverage * 100))
                print("horizon every 15°:", stride(from: 0, to: 360, by: 15).map { "\($0)°:\(Int(prof[$0].rounded()))" }.joined(separator: " "))
            }
            await rig.disconnect()
        } catch { print("error: \(error.localizedDescription)") }
    }
    sem.wait()
    exit(0)
}

// `studio-cli autoplan <horizon.json> <lat> <lon> [deep|balanced|many] [hours-from-now]` — tonight's automatic picks.
if args.count > 4 && args[1] == "autoplan" {
    let map = HorizonMap.load(URL(fileURLWithPath: args[2]))
    let site = Site(latitude: Double(args[3])!, longitude: Double(args[4])!)
    let variety = args.count > 5 ? (AutoPlanner.Variety(rawValue: args[5]) ?? .balanced) : .balanced
    let now = Date().addingTimeInterval((args.count > 6 ? Double(args[6]) ?? 0 : 0) * 3600)
    let t0 = Date()
    let r = AutoPlanner.plan(site: site, horizon: map, now: now, variety: variety)
    let f = DateFormatter(); f.dateFormat = "HH:mm"
    print(String(format: "Moon %.0f%% lit", Astro.moonIllumination(r.plan.start) * 100))
    print(String(format: "%@ plan %@–%@ in %.2fs", variety.label, f.string(from: r.plan.start), f.string(from: r.plan.end), Date().timeIntervalSince(t0)))
    for p in r.picks { print(String(format: "  %-44@ q %.2f  %4.0f min  %@  [%@]", p.title as NSString, p.quality, p.minutes, p.kind, p.why)) }
    for b in r.plan.blocks { print("  \(f.string(from: b.start))–\(f.string(from: b.end))  \(b.target)") }
    exit(0)
}

// `studio-cli skymodel install <file>` — verify and install a local copy of the segmentation weights.
if args.count > 3 && args[1] == "skymodel" && args[2] == "install" {
    try SkyModel.install(from: URL(fileURLWithPath: args[3]))
    print("installed at \(SkyModel.localURL.path)")
    exit(0)
}

// `studio-cli graxpert install <file>` — verify and install a local copy of the AI denoise weights.
if args.count > 3 && args[1] == "graxpert" && args[2] == "install" {
    try GraXpertDenoiseModel.install(from: URL(fileURLWithPath: args[3]))
    print("installed at \(GraXpertDenoiseModel.localURL.path)")
    exit(0)
}

// `studio-cli skymap <survey folder> <out dir> [--eq]` — stitch a saved sweep, segment it, write horizon.json,
// pano.jpg and overlay.png. Weights: the installed model, or $SKY_WEIGHTS.
if args.count > 3 && args[1] == "skymap" {
    let t0 = Date()
    let pano = try SkyPanorama.build(fromSurveyFolder: URL(fileURLWithPath: args[2]), equatorial: args.contains("--eq"))
    print(String(format: "stitched %d frames in %.1fs", pano.frameCount, Date().timeIntervalSince(t0)))
    let weights = ProcessInfo.processInfo.environment["SKY_WEIGHTS"].map { URL(fileURLWithPath: $0) } ?? SkyModel.localURL
    let seg = try SkySegmenter(weightsURL: weights)
    let t1 = Date()
    let r = try pano.classify(segmenter: seg, site: nil, previous: nil)
    print(String(format: "segmented in %.1fs; coverage %.1f%%", Date().timeIntervalSince(t1), r.map.coverage * 100))
    let out = URL(fileURLWithPath: args[3])
    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    try r.map.save(out.appendingPathComponent("horizon.json"))
    if let img = pano.displayImage() { try SkyPanorama.writeJPEG(img, to: out.appendingPathComponent("pano.jpg")) }
    var ov = r.rgb
    for i in 0..<(SkyPanorama.width * SkyPanorama.height) where pano.isValid(i) && r.sky[i] > 0.5 {
        ov[i * 3] = UInt8(Float(ov[i * 3]) * 0.45); ov[i * 3 + 1] = UInt8(Float(ov[i * 3 + 1]) * 0.45 + 60); ov[i * 3 + 2] = UInt8(Float(ov[i * 3 + 2]) * 0.45 + 140)
    }
    if let img = SkyPanorama.cgImage(rgb: ov, width: SkyPanorama.width, height: SkyPanorama.height) {
        try SkyPanorama.writeJPEG(img, to: out.appendingPathComponent("overlay.jpg"))
    }
    let prof = r.map.horizonProfile()
    print("horizon every 15°:", stride(from: 0, to: 360, by: 15).map { "\($0)°:\(Int(prof[$0].rounded()))" }.joined(separator: " "))
    exit(0)
}

// `studio-cli segformer <weights.safetensors> <in.png> <out.f32>` — run the sky segmenter on an image; writes the
// 1/4-resolution logits (h·w·150 float32) for comparison against PyTorch.
if args.count > 4 && args[1] == "segformer" {
    import_png: do {
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: args[3]) as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else { print("can't read \(args[3])"); exit(1) }
        let W = cg.width, H = cg.height
        var rgba = [UInt8](repeating: 0, count: W * H * 4)
        let ctx = CGContext(data: &rgba, width: W, height: H, bitsPerComponent: 8, bytesPerRow: W * 4, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: W, height: H))
        var rgb = [UInt8](repeating: 0, count: W * H * 3)
        for i in 0..<(W * H) { rgb[i * 3] = rgba[i * 4]; rgb[i * 3 + 1] = rgba[i * 4 + 1]; rgb[i * 3 + 2] = rgba[i * 4 + 2] }
        let seg = try SkySegmenter(weightsURL: URL(fileURLWithPath: args[2]))
        for run in 0..<2 {
            let t0 = Date()
            let r = try seg.skyProbability(rgb: rgb, width: W, height: H)
            print(String(format: "run %d: %dx%d in %.2fs, logits %dx%d, mean P(sky) %.3f", run, W, H, Date().timeIntervalSince(t0), r.lw, r.lh,
                         r.sky.reduce(0, +) / Float(r.sky.count)))
            if run == 1 { try r.logits.withUnsafeBufferPointer { Data(buffer: $0) }.write(to: URL(fileURLWithPath: args[4])) }
        }
    }
    exit(0)
}

// `studio-cli horizon <out.json> <frame.fits>...` — build a horizon map from wide-camera frames with MNT-ALT/MNT-AZ.
if args.count > 3 && args[1] == "horizon" {
    var frames = [HorizonSurvey.Frame]()
    for path in args[3...] {
        let (img, h) = try FITS.read(URL(fileURLWithPath: path))
        guard let alt = h.double("MNT-ALT"), let az = h.double("MNT-AZ"), let exp = h.exposure, let t = h.dateObs else {
            print("skip \(path): needs MNT-ALT, MNT-AZ, EXPTIME, DATE-OBS"); continue
        }
        // Older frames lack MNT-ROLL / BIASLVL: HORIZON_EQ=1 derives the roll from the site (equatorial wedge),
        // and the pedestal defaults to 0 (fine at twilight, wrong at night).
        var roll = h.double("MNT-ROLL") ?? 0
        if h.double("MNT-ROLL") == nil, ProcessInfo.processInfo.environment["HORIZON_EQ"] == "1", let lat = h.double("SITELAT") {
            roll = -Astro.parallacticAngle(AltAz(alt: alt, az: az), latitude: lat)
        }
        frames.append(HorizonSurvey.Frame(cfa: img, pointing: AltAz(alt: alt, az: az), exposure: exp, time: t,
                                          gain: Int(h.double("GAIN") ?? 80), bias: Float(h.double("BIASLVL") ?? 0), roll: roll))
    }
    let night = HorizonSurvey.nightSky(frames)
    if let night { print(String(format: "night sky reference %.4f / s at gain 80", night)) }
    for (k, f) in frames.enumerated() {
        let floor = HorizonSurvey.skyFloor(for: f, among: frames)
        let m = HorizonSurvey.skyMask(f, floor: floor, nightSky: night)
        if let dir = ProcessInfo.processInfo.environment["HORIZON_MASKS"] {   // debug: canvas + mask as PGM
            let hi = max(1e-4, f.rowSky.max() ?? 1)
            var px = [UInt8](repeating: 0, count: f.width * f.height * 2)
            for i in 0..<(f.width * f.height) {
                let v = f.isValid(i) ? UInt8(max(0, min(255, 40 + 200 * f.lum[i] / hi))) : 0
                px[(i / f.width) * f.width * 2 + i % f.width] = v
                px[(i / f.width) * f.width * 2 + f.width + i % f.width] = !f.isValid(i) ? 0 : (m[i] ? 255 : 60)
            }
            var d = Data("P5\n\(f.width * 2) \(f.height)\n255\n".utf8); d.append(contentsOf: px)
            try d.write(to: URL(fileURLWithPath: dir).appendingPathComponent(String(format: "mask_%02d.pgm", k)))
        }
        print(String(format: "%2d alt %4.0f az %5.0f roll %4.0f  exp %.4f g%d  p97 %.3f floor %.3f  clear %3.0f%%", k, f.pointing.alt, f.pointing.az,
                     f.roll, f.exposure, f.gain, f.p97, floor, 100 * Double(m.filter { $0 }.count) / Double(m.count)))
    }
    let map = HorizonSurvey.buildMap(frames, site: nil, previous: nil)
    try map.save(URL(fileURLWithPath: args[2]))
    let prof = map.horizonProfile()
    print(String(format: "coverage %.1f%%", map.coverage * 100))
    print("horizon every 15°:", stride(from: 0, to: 360, by: 15).map { "\($0)°:\(Int(prof[$0].rounded()))" }.joined(separator: " "))
    exit(0)
}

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
    if ProcessInfo.processInfo.environment["CENTREREF"] == "0" { settings.centreReferenceOnRotation = false }
    settings.flattenVignetting = ProcessInfo.processInfo.environment["FLAT"] == "1"
    settings.maxFramesPerBatch = ProcessInfo.processInfo.environment["BATCH"].flatMap { Int($0) }
    if let e = ProcessInfo.processInfo.environment["MAXECC"], let v = Double(e) { settings.maxEccentricity = v; settings.hardMaxEccentricity = v }
    let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        .filter { $0.pathExtension == "fit" }.sorted { $0.lastPathComponent < $1.lastPathComponent }.prefix(limit)
    var lastPhase = ""
    let st = Stacker(settings: settings, cacheDir: out.deletingLastPathComponent().appendingPathComponent("cache"), cancel: CancelToken()) { p in
        if p.phase.rawValue != lastPhase { lastPhase = p.phase.rawValue; print("[\(p.phase.rawValue)] \(p.message)") }
    }
    let flats = ProcessInfo.processInfo.environment["FLATS"].map { FlatLibrary.scan(URL(fileURLWithPath: $0)) } ?? []
    let r = try st.run(files.map { StackFrame(url: $0, darks: darks, flats: flats) })
    if !flats.isEmpty { print("flats: " + Set(r.reports.compactMap(\.flat)).sorted().joined(separator: ", ")) }
    for rep in r.reports where !rep.accepted { print("  rejected \(rep.name): \(rep.reason ?? "")") }
    print(r.vignetting ?? "no vignetting correction")
    for rep in r.reports where (rep.streaks ?? 0) > 0 { print("  \(rep.streaks!) streak(s) masked in \(rep.name)") }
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

if args.count > 3 && args[1] == "livestack" {
    // livestack <dir of .fit> <out.jpg>: run the quick-look live stacker over saved frames
    let dir = URL(fileURLWithPath: args[2])
    let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        .filter { $0.pathExtension == "fit" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    let ls = LiveStacker(target: dir.lastPathComponent)
    for f in files {
        let (img, h) = try FITS.read(f)
        let t0 = Date()
        let r = ls.add(RigExposure(cfa: img, header: h))
        print(f.lastPathComponent, r, String(format: "%.2fs", Date().timeIntervalSince(t0)))
    }
    if let s = ls.snapshot() {
        try ImageExport.write(ImageExport.cgImage(s.image.downsampled(maxEdge: 1400))!, to: URL(fileURLWithPath: args[3]), type: .jpeg)
        print("frames \(s.frames) rejected \(s.rejected) seconds \(s.seconds)")
    }
    exit(0)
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
        let s = try PlateSolver.solve(img, hint: hint, searchRadius: Double(ProcessInfo.processInfo.environment["SOLVE_RADIUS"] ?? "") ?? 2.5)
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
        if let v = ProcessInfo.processInfo.environment["STRENGTH"].flatMap(Double.init) { o.strength = Float(v) }
        let img = c.combine(o)
        let out = URL(fileURLWithPath: args[4] + "_\(m == .haRGB ? "hargb" : m == .lpLuminance ? "lum" : m == .lpRed ? "lpred" : "hoo").jpg")
        try ImageExport.write(ImageExport.cgImage(Stretch.auto(img.downsampled(maxEdge: 900), linked: ProcessInfo.processInfo.environment["LINKED"] == "1"))!, to: out, type: .jpeg)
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

// deconvtest <fit> <out.png>: crops of the brightest stars, deconvolution off (top) vs on (bottom),
// and the depth of the dark ring RL leaves around them (min of deconv/orig luminance within 4×FWHM).
if args.count > 3 && args[1] == "deconvtest" {
    var (img, hdr) = try FITS.read(URL(fileURLWithPath: args[2]))
    if img.channels == 1, let pat = hdr.bayerPattern { img = GPU.shared.debayer(img, pattern: pat) }
    let p = StudioPipeline(source: img, header: hdr, solution: nil, scale: 1)
    var r = EditRecipe(); r.deconvEnabled = false
    if let it = ProcessInfo.processInfo.environment["ITER"], let v = Int(it) { r.sharpen.iterations = v }
    if let s = ProcessInfo.processInfo.environment["STRENGTH"], let v = Float(s) { r.sharpen.deconvStrength = v }
    let off = p.render(r)
    let linOff = p.renderLinear(r).luminance()
    p.clearCache(); r.deconvEnabled = true
    let on = p.render(r)
    let linOn = p.renderLinear(r).luminance()
    let (stars, bg) = StarDetector.detect(linOff, sigma: 8, maxStars: 300)
    let fwhm = StarDetector.metrics(stars: stars, background: bg).fwhm
    let pick = stars.sorted { $0.flux > $1.flux }.filter { $0.x > 40 && $0.y > 40 && $0.x < Double(img.width - 40) && $0.y < Double(img.height - 40) }
    // Bright (some saturated) and medium stars.
    let sel = Array(pick.prefix(4)) + Array(pick.dropFirst(20).prefix(2)) + Array(pick.dropFirst(80).prefix(2))
    let c = 24, z = 3, cell = 2 * c * z
    var sheet = Image(width: sel.count * cell, height: 2 * cell, channels: 3, fill: 0)
    print(String(format: "fwhm %.2f px, bg %.5f, noise %.5f", fwhm, bg.median, bg.noise))
    for (k, s) in sel.enumerated() {
        let cx = Int(s.x.rounded()), cy = Int(s.y.rounded())
        for (row, src) in [off, on].enumerated() {
            for yy in 0..<cell { for xx in 0..<cell {
                let px = cx - c + xx / z, py = cy - c + yy / z
                guard px >= 0, py >= 0, px < src.width, py < src.height else { continue }
                let ox = k * cell + xx, oy = row * cell + yy
                for ch in 0..<3 { sheet.data[ch * sheet.planeSize + oy * sheet.width + ox] = src.data[ch * src.planeSize + py * src.width + px] }
            }}
        }
        // Ring depth: radial min of on/off (background-subtracted) between 1 and 4 FWHM.
        var minRatio: Float = 10, minR = 0.0
        let rMax = Int(4 * max(fwhm, 2))
        for dy in -rMax...rMax { for dx in -rMax...rMax {
            let d = sqrt(Double(dx * dx + dy * dy)); guard d >= fwhm * 0.75, d <= Double(rMax) else { continue }
            let x = cx + dx, y = cy + dy; guard x >= 0, y >= 0, x < img.width, y < img.height else { continue }
            let a = linOff.data[y * img.width + x] - bg.median, b = linOn.data[y * img.width + x] - bg.median
            guard a > 5 * bg.noise else { continue }
            if b / a < minRatio { minRatio = b / a; minR = d }
        }}
        print(String(format: "star %d at (%d,%d) peak %.3f sat %@ fwhm %.2f: min on/off %.2f at r=%.1f", k, cx, cy, s.peak, s.saturated ? "Y" : "n", s.fwhm, minRatio, minR))
    }
    try ImageExport.write(ImageExport.cgImage(sheet)!, to: URL(fileURLWithPath: args[3]), type: .png)
    exit(0)
}

// satcheck <fit>: where highlights clip, stage by stage (source, colour, stretch).
// studio-cli streaks <folder of lights> [out folder]: which frames have satellite / aeroplane / meteor streaks,
// with a stretched preview of each flagged frame and its masks drawn in red.
if args.count > 2 && args[1] == "streaks" {
    let dir = URL(fileURLWithPath: args[2])
    let out = args.count > 3 ? URL(fileURLWithPath: args[3]) : nil
    if let out { try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true) }
    let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        .filter { ["fit", "fits"].contains($0.pathExtension.lowercased()) }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    var flagged = 0
    let t0 = Date()
    for f in files {
        var (img, hdr) = try FITS.read(f)
        if img.channels == 1 { img = GPU.shared.debayer(img, pattern: hdr.bayerPattern ?? "GRBG") }
        let found = StreakDetector.detect(img.luminance())
        guard !found.isEmpty else { continue }
        flagged += 1
        print(f.lastPathComponent, found.map { String(format: "(%.0f,%.0f)-(%.0f,%.0f) ±%.0f", $0.x0, $0.y0, $0.x1, $0.y1, $0.halfWidth) }.joined(separator: " "))
        if let out {
            var show = Stretch.auto(img.downsampled(maxEdge: 1600))
            let k = Double(img.width) / Double(show.width)
            let ps = show.planeSize
            for y in 0..<show.height { for x in 0..<show.width {
                let d = found.map { $0.distance(Double(x) * k, Double(y) * k) - $0.halfWidth }.min() ?? 9
                if abs(d) < k { show.data[y * show.width + x] = 1; show.data[ps + y * show.width + x] = 0; show.data[2 * ps + y * show.width + x] = 0 }
            } }
            if let cg = ImageExport.cgImage(show) {
                try ImageExport.write(cg, to: out.appendingPathComponent(f.deletingPathExtension().lastPathComponent + ".jpg"), type: .jpeg)
            }
        }
    }
    print("\(flagged) of \(files.count) frames have streaks (\(String(format: "%.1f", Date().timeIntervalSince(t0))) s)")
    exit(0)
}

// studio-cli bgcompare <stack.fits> <out dir>: the background models side by side — a stretched preview and an
// exaggerated sky map (±40 block-σ) of each, with the sky's spread printed — for judging gradient removal.
if args.count > 3 && args[1] == "bgcompare" {
    let (img, _) = try FITS.read(URL(fileURLWithPath: args[2]))
    let out = URL(fileURLWithPath: args[3])
    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    print("size", img.width, img.height, img.channels)
    // Sky map: per block, the clipped median of each channel (stars gone); shown as the deviation from the
    // frame's sky in units of the noise, ±6σ of the *stack* noise mapped to the full range, so any gradient
    // the eye might see after a hard stretch shows plainly. Also prints the sky's spread.
    func skyMap(_ im: Image) -> (Image, String) {
        let bs = max(8, max(im.width, im.height) / 96)
        let gw = im.width / bs, gh = im.height / bs
        var out = Image(width: gw, height: gh, channels: 3, fill: 0)
        var line = ""
        for c in 0..<min(3, im.channels) {
            var vals = [Float](repeating: 0, count: gw * gh)
            var noises = [Float]()
            DispatchQueue.concurrentPerform(iterations: gh) { by in
                for bx in 0..<gw {
                    var v = [Float](); v.reserveCapacity(bs * bs)
                    for y in (by * bs)..<((by + 1) * bs) { for x in (bx * bs)..<((bx + 1) * bs) { let s = im.data[c * im.planeSize + y * im.width + x]; if s.isFinite { v.append(s) } } }
                    vals[by * gw + bx] = v.count > 10 ? Stats.clippedMedianSigma(v, kappa: 2, iterations: 3).median : .nan
                }
            }
            let (_, sd) = Stats.clippedMedianSigma(Stats.sample(im, channel: c, maxSamples: 200_000), kappa: 2.5)
            noises.append(sd)
            let fin = vals.filter(\.isFinite).sorted()
            let med = fin[fin.count / 2]
            // per-block median noise is sd/bs: show ±(range) where range = 40 × that
            let range = 40 * sd / Float(bs)
            for i in 0..<(gw * gh) { out.data[c * gw * gh + i] = vals[i].isFinite ? max(0, min(1, 0.5 + 0.5 * (vals[i] - med) / range)) : 0 }
            let p5 = fin[fin.count / 20], p95 = fin[fin.count * 19 / 20]
            line += String(format: " %@ spread p5–p95 %.1f block-σ (%.4f)", ["R", "G", "B"][c], (p95 - p5) / (sd / Float(bs)), p95 - p5)
        }
        return (out, line)
    }
    func save(_ name: String, _ im: Image) throws {
        let small = im.downsampled(maxEdge: 1200)
        try ImageExport.write(ImageExport.cgImage(Stretch.auto(small, linked: false))!, to: out.appendingPathComponent(name + ".jpg"), type: .jpeg)
        let (m, line) = skyMap(im)
        try ImageExport.write(ImageExport.cgImage(m.resized(width: m.width * 4, height: m.height * 4))!, to: out.appendingPathComponent(name + "-map.png"), type: .png)
        print(name.padding(toLength: 12, withPad: " ", startingAt: 0), line)
    }
    try save("0-raw", img)
    var o = BackgroundOptions()
    let r2 = BackgroundExtraction.run(img, options: o)
    try save("1-poly2", r2.corrected)
    o.degree = 4; o.autoDegree = true
    let r4 = BackgroundExtraction.run(img, options: o)
    print("auto degree", r4.degree)
    try save("2-polyauto", r4.corrected)
    var os = BackgroundOptions(); os.smooth = true
    try save("3-smooth", BackgroundExtraction.run(img, options: os).corrected)
    os.subtract = false
    try save("4-smooth-divide", BackgroundExtraction.run(img, options: os).corrected)
    exit(0)
}

if args.count > 2 && args[1] == "satcheck" {
    var (img, hdr) = try FITS.read(URL(fileURLWithPath: args[2]))
    if img.channels == 1, let pat = hdr.bayerPattern { img = GPU.shared.debayer(img, pattern: pat) }
    print("header:", hdr.cards.filter { ["BITPIX", "BZERO", "BSCALE", "DATAMAX", "STACKCNT", "EXPTIME", "GAIN"].contains($0.key) }.map { "\($0.key)=\($0.value)" })
    func report(_ name: String, _ im: Image) {
        var line = name.padding(toLength: 10, withPad: " ", startingAt: 0)
        for c in 0..<im.channels {
            let p = Array(im.data[(c * im.planeSize)..<((c + 1) * im.planeSize)])
            let mx = p.max() ?? 0
            let s = p.sorted()
            let q = { (f: Double) in s[Int(Double(s.count - 1) * f)] }
            let atMax = p.filter { $0 >= mx * 0.999 }.count, over1 = p.filter { $0 >= 0.999 }.count
            line += String(format: " | c%d max %.4f p99.9 %.4f p99.99 %.4f  @max %d  >=1 %d", c, mx, q(0.999), q(0.9999), atMax, over1)
        }
        print(line)
    }
    report("source", img)
    let p = StudioPipeline(source: img, header: hdr, solution: nil, scale: 1)
    var r = EditRecipe(); r.deconvEnabled = false
    report("linear", p.renderLinear(r))
    report("render", p.render(r))
    r.stretch.linked = true; report("linked", p.render(r))
    r.toneMap.amount = 0; report("no tonemap", p.render(r))
    if args.count > 3 {   // crops of the brightest region: auto stretch vs arcsinh
        r.toneMap = ToneMapOptions()
        let a = p.render(r); r.stretch.mode = .arcsinh; let b = p.render(r)
        let lum = a.luminance(); var bi = 0
        let blur = GPU.shared.gaussianBlur(lum, sigma: 40)
        for i in 0..<blur.data.count where blur.data[i] > blur.data[bi] { bi = i }
        let cx = bi % a.width, cy = bi / a.width, half = 300
        let rect = PixelRect(x: max(0, cx - half), y: max(0, cy - half), width: 2 * half, height: 2 * half)
        let ca = a.cropped(rect), cb = b.cropped(rect)
        var sheet = Image(width: 2 * ca.width, height: ca.height, channels: 3, fill: 0)
        for (k, im) in [ca, cb].enumerated() { for c in 0..<3 { for y in 0..<im.height { for x in 0..<im.width {
            sheet.data[c * sheet.planeSize + y * sheet.width + k * im.width + x] = im.data[c * im.planeSize + y * im.width + x] } } } }
        try ImageExport.write(ImageExport.cgImage(sheet)!, to: URL(fileURLWithPath: args[3]), type: .png)
    }
    exit(0)
}
